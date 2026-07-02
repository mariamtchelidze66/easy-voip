#!/usr/bin/env bash
#
# EasyVoIP - one-command internal VoIP server (Asterisk 20 / PJSIP)
#
#   Install (softphone apps): wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/install.sh | bash
#   Install (browser panel):  wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/install.sh | bash -s -- --panel
#
# Builds a working internal SIP calling server between users on THIS machine
# (extensions call each other - no real phone number / external trunk needed).
#
# --panel additionally puts up a browser calling page (WebRTC) served over
# HTTPS by nginx, so users can call from a web page with no app installed.
# The panel needs a domain + SSL (browsers require https for microphone access).
#
# Every problem hit during the original hand-install is fixed here up front:
#   - chown asterisk on all .conf  (else endpoints never load / calls fail)
#   - full `systemctl restart` (pjsip reload does NOT pick up new objects)
#   - SIP + RTP ports opened in ufw/firewalld (else NO / one-way AUDIO)
#   - NAT rewrite + external IP set (else audio never reaches phones behind NAT)
#
# You choose the SIP port and every extension password at install time.
# Optional: give a domain - if its DNS already points here, we grab a free
# Let's Encrypt certificate and turn on encrypted SIP (TLS 5061 + WSS 8089).
#
set -euo pipefail

# ---------- pretty output ----------
c(){ printf '\033[%sm%s\033[0m\n' "$1" "$2"; }
info(){ c '1;36' "> $1"; }
ok(){ c '1;32' "OK  $1"; }
warn(){ c '1;33' "!!  $1"; }
err(){ c '1;31' "XX  $1"; }
ask(){ # ask <var> <prompt> <default>
  local __p="$2" __d="${3:-}" __in
  if [ -n "$__d" ]; then read -rp "$__p [$__d]: " __in </dev/tty || true; __in="${__in:-$__d}"
  else read -rp "$__p: " __in </dev/tty || true; fi
  printf -v "$1" '%s' "$__in"
}
askpw(){ # askpw <var> <prompt>   (hidden, non-empty, confirmed)
  local __p="$2" __a __b
  while :; do
    read -rsp "$__p: " __a </dev/tty; echo
    [ -z "$__a" ] && { warn "empty - try again"; continue; }
    read -rsp "  confirm: " __b </dev/tty; echo
    [ "$__a" = "$__b" ] && { printf -v "$1" '%s' "$__a"; break; }
    warn "did not match - try again"
  done
}

# ---------- flags ----------
WANT_PANEL=0
for a in "$@"; do
  case "$a" in
    --panel) WANT_PANEL=1 ;;
  esac
done

[ "$(id -u)" -eq 0 ] || { err "run as root (use sudo)"; exit 1; }
command -v apt-get >/dev/null 2>&1 || { err "this installer targets Debian/Ubuntu (apt)."; exit 1; }

clear || true
c '1;35' "======================================"
c '1;35' "   EasyVoIP  -  internal SIP server"
c '1;35' "======================================"
echo

# ---------- gather choices ----------
DEF_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
ask PUBIP   "Public/LAN IP phones will reach this server on" "$DEF_IP"
ask SIPPORT "SIP signalling port (UDP)" "5060"
ask RTPMIN  "RTP media start port (UDP)" "10000"
ask RTPMAX  "RTP media end port (UDP)"   "20000"

if [ "$WANT_PANEL" -eq 1 ]; then
  c '1;35' "Web panel mode: a browser calling page will be installed."
  warn "The panel needs a domain with SSL (browsers require https for the microphone)."
  while :; do
    ask DOMAIN "Domain that points to this server (required for the panel)" ""
    [ -n "$DOMAIN" ] && break
    warn "a domain is required in --panel mode (or re-run without --panel for softphone-only)"
  done
else
  ask DOMAIN  "Domain for encrypted SIP + SSL (leave blank to skip)" ""
fi

while :; do
  ask NEXT "Number of extensions to create (e.g. 2)" "2"
  [[ "$NEXT" =~ ^[0-9]+$ ]] && [ "$NEXT" -ge 1 ] && break
  warn "enter a whole number >= 1"
done

declare -a EXT_NUM EXT_PW
info "Now set each extension. Users pick their own password."
start=101
for ((i=0;i<NEXT;i++)); do
  ask   num "  Extension #$((i+1)) number" "$((start+i))"
  askpw pw  "  Extension #$((i+1)) ($num) password"
  EXT_NUM+=("$num"); EXT_PW+=("$pw")
done

echo
c '1;36' "Summary:"
echo "  Server IP : $PUBIP"
echo "  SIP port  : $SIPPORT/udp"
echo "  RTP ports : $RTPMIN-$RTPMAX/udp"
echo "  Domain    : ${DOMAIN:-<none>}"
echo "  Web panel : $([ "$WANT_PANEL" -eq 1 ] && echo 'yes (browser calling)' || echo 'no (softphone apps)')"
echo "  Extensions: ${EXT_NUM[*]}"
ask CONFIRM "Proceed with install? (yes/no)" "yes"
[ "$CONFIRM" = "yes" ] || { warn "aborted"; exit 0; }

# ---------- install asterisk ----------
info "Installing Asterisk (this can take a minute)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq asterisk dnsutils >/dev/null
ok "Asterisk installed: $(asterisk -V 2>/dev/null || echo present)"

# ---------- domain check + SSL ----------
TLS_ENABLED=0
CERT_DIR=""
if [ -n "$DOMAIN" ]; then
  info "Checking DNS for $DOMAIN ..."
  RESOLVED="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | head -1)"
  [ -z "$RESOLVED" ] && RESOLVED="$(dig +short A "$DOMAIN" 2>/dev/null | tail -1)"
  if [ "$RESOLVED" = "$PUBIP" ]; then
    ok "DNS OK: $DOMAIN -> $RESOLVED"
    info "Getting Let's Encrypt certificate (certbot standalone on :80)..."
    apt-get install -y -qq certbot >/dev/null || true
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
      ufw allow 80/tcp >/dev/null 2>&1 || true; ufw allow 5061/tcp >/dev/null 2>&1 || true; ufw allow 8089/tcp >/dev/null 2>&1 || true
    fi
    if certbot certonly --standalone --non-interactive --agree-tos \
         --register-unsafely-without-email -d "$DOMAIN" >/dev/null 2>&1; then
      CERT_DIR="/etc/letsencrypt/live/$DOMAIN"
      if [ -f "$CERT_DIR/fullchain.pem" ]; then
        # let asterisk read the certs
        mkdir -p /etc/asterisk/keys
        cp "$CERT_DIR/fullchain.pem" /etc/asterisk/keys/fullchain.pem
        cp "$CERT_DIR/privkey.pem"   /etc/asterisk/keys/privkey.pem
        chown -R asterisk:asterisk /etc/asterisk/keys
        TLS_ENABLED=1
        ok "SSL certificate installed - encrypted SIP will be enabled"
      fi
    else
      warn "certbot failed (port 80 busy or rate limit). Continuing WITHOUT SSL."
    fi
  else
    warn "DNS not pointing here yet ($DOMAIN -> ${RESOLVED:-nothing}, expected $PUBIP)."
    warn "Skipping SSL. Point the domain's A record to $PUBIP and re-run to enable it."
  fi
fi

# Panel is impossible without working SSL - stop early with a clear message.
if [ "$WANT_PANEL" -eq 1 ] && [ "$TLS_ENABLED" -ne 1 ]; then
  err "The web panel needs working SSL, but no certificate was obtained for $DOMAIN."
  err "Point ${DOMAIN}'s A record to $PUBIP, make sure port 80 is free, then re-run with --panel."
  exit 1
fi

CONFD=/etc/asterisk
TS="$(date +%Y%m%d-%H%M%S)"
for f in pjsip.conf extensions.conf rtp.conf http.conf; do
  [ -f "$CONFD/$f" ] && cp -a "$CONFD/$f" "$CONFD/$f.bak-$TS"
done
ok "Existing configs backed up (*.bak-$TS)"

# ---------- pjsip.conf ----------
info "Writing pjsip.conf ..."
{
cat <<EOF
; EasyVoIP - generated $TS
[transport-udp]
type=transport
protocol=udp
bind=0.0.0.0:$SIPPORT
external_media_address=$PUBIP
external_signaling_address=$PUBIP
EOF
if [ "$TLS_ENABLED" -eq 1 ]; then
cat <<EOF

[transport-tls]
type=transport
protocol=tls
bind=0.0.0.0:5061
cert_file=/etc/asterisk/keys/fullchain.pem
priv_key_file=/etc/asterisk/keys/privkey.pem
method=tlsv1_2
external_media_address=$DOMAIN
external_signaling_address=$DOMAIN
EOF
fi
if [ "$WANT_PANEL" -eq 1 ]; then
# Browser panel: nginx terminates TLS on :8443 and proxies to this plain ws
# transport on the local Asterisk http server (see http.conf below).
cat <<EOF

[transport-ws]
type=transport
protocol=ws
bind=127.0.0.1
EOF
elif [ "$TLS_ENABLED" -eq 1 ]; then
cat <<EOF

[transport-wss]
type=transport
protocol=wss
bind=0.0.0.0:8089
EOF
fi
for idx in "${!EXT_NUM[@]}"; do
  n="${EXT_NUM[$idx]}"; p="${EXT_PW[$idx]}"
cat <<EOF

[$n]
type=endpoint
context=internal
disallow=all
allow=opus
allow=ulaw
allow=alaw
auth=auth$n
aors=aor$n
rtp_symmetric=yes
force_rport=yes
rewrite_contact=yes
direct_media=no
EOF
[ "$TLS_ENABLED" -eq 1 ] && echo "webrtc=yes"
cat <<EOF

[auth$n]
type=auth
auth_type=userpass
username=$n
password=$p

[aor$n]
type=aor
max_contacts=1
remove_existing=yes
EOF
done
} > "$CONFD/pjsip.conf"
ok "pjsip.conf written (${#EXT_NUM[@]} extensions)"

# ---------- extensions.conf ----------
info "Writing dialplan ..."
{
cat <<'EOF'
; EasyVoIP dialplan
[general]
static=yes
writeprotect=no

[internal]
; 600 = echo test (talk, hear yourself back)
exten => 600,1,Answer()
 same => n,Playback(demo-echotest)
 same => n,Echo()
 same => n,Hangup()

; ring any extension by dialing its number
EOF
for n in "${EXT_NUM[@]}"; do
  echo "exten => $n,1,Dial(PJSIP/$n,30)"
  echo " same => n,Hangup()"
done
} > "$CONFD/extensions.conf"
ok "extensions.conf written"

# ---------- rtp.conf ----------
info "Writing rtp.conf ..."
cat > "$CONFD/rtp.conf" <<EOF
[general]
rtpstart=$RTPMIN
rtpend=$RTPMAX
EOF
ok "rtp.conf written"

# ---------- http.conf (needed for WSS/WebRTC when TLS on) ----------
if [ "$WANT_PANEL" -eq 1 ]; then
info "Writing http.conf (local ws for the browser panel)..."
# nginx terminates TLS on :8443 and proxies /ws to this local, non-TLS http server.
cat > "$CONFD/http.conf" <<EOF
[general]
enabled=yes
bindaddr=127.0.0.1
bindport=8088
EOF
ok "http.conf written (127.0.0.1:8088)"
elif [ "$TLS_ENABLED" -eq 1 ]; then
info "Writing http.conf (WebRTC/WSS)..."
cat > "$CONFD/http.conf" <<EOF
[general]
enabled=yes
bindaddr=0.0.0.0
bindport=8088
tlsenable=yes
tlsbindaddr=0.0.0.0:8089
tlscertfile=/etc/asterisk/keys/fullchain.pem
tlsprivatekey=/etc/asterisk/keys/privkey.pem
EOF
ok "http.conf written"
fi

# ---------- THE fix that broke it last time: ownership ----------
info "Fixing config ownership (asterisk user)..."
chown -R asterisk:asterisk "$CONFD"
# lock down files that hold plaintext passwords (Debian default is 0640)
chmod 640 "$CONFD"/pjsip.conf 2>/dev/null || true
[ -d "$CONFD/keys" ] && { chmod 750 "$CONFD/keys"; chmod 640 "$CONFD/keys"/* 2>/dev/null || true; }
ok "chown asterisk + chmod 640 on secrets done"

# ---------- firewall: open SIP + RTP (else no / one-way audio) ----------
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  info "Opening ports in ufw ..."
  ufw allow "$SIPPORT"/udp >/dev/null 2>&1 || true
  ufw allow "$RTPMIN":"$RTPMAX"/udp >/dev/null 2>&1 || true
  ok "ufw: $SIPPORT/udp and $RTPMIN-$RTPMAX/udp opened"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  info "Opening ports in firewalld ..."
  firewall-cmd --add-port="$SIPPORT"/udp --permanent >/dev/null 2>&1 || true
  firewall-cmd --add-port="$RTPMIN"-"$RTPMAX"/udp --permanent >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  ok "firewalld ports opened"
else
  warn "no active ufw/firewalld - ensure $SIPPORT/udp and $RTPMIN-$RTPMAX/udp are open in your cloud firewall."
fi

# ---------- web panel (nginx serves a WebRTC calling page over HTTPS) ----------
if [ "$WANT_PANEL" -eq 1 ]; then
  info "Installing web panel (nginx + browser calling page)..."
  apt-get install -y -qq nginx >/dev/null
  mkdir -p /var/www/easyvoip

  # The calling page. Pure static, reads its server/port from the URL itself,
  # so nothing needs to be templated in. JsSIP is loaded from a CDN.
  cat > /var/www/easyvoip/index.html <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>EasyVoIP - Web Phone</title>
<style>
  :root{color-scheme:dark}
  *{box-sizing:border-box}
  body{margin:0;font-family:system-ui,Segoe UI,Roboto,sans-serif;background:#0f172a;color:#e2e8f0;
       display:flex;min-height:100vh;align-items:center;justify-content:center;padding:16px}
  .card{width:100%;max-width:380px;background:#1e293b;border:1px solid #334155;border-radius:16px;padding:22px}
  h1{font-size:20px;margin:0 0 4px}
  .sub{color:#94a3b8;font-size:13px;margin:0 0 18px}
  label{display:block;font-size:12px;color:#94a3b8;margin:12px 0 4px}
  input{width:100%;padding:11px 12px;border-radius:10px;border:1px solid #334155;background:#0f172a;color:#e2e8f0;font-size:15px}
  button{width:100%;padding:12px;margin-top:14px;border:0;border-radius:10px;font-size:15px;font-weight:600;cursor:pointer}
  .primary{background:#2563eb;color:#fff}
  .call{background:#16a34a;color:#fff}
  .hang{background:#dc2626;color:#fff}
  button:disabled{opacity:.5;cursor:not-allowed}
  .row{display:flex;gap:10px}
  .row button{margin-top:0}
  .status{margin-top:16px;font-size:13px;text-align:center;color:#94a3b8;min-height:18px}
  .hidden{display:none}
  .dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:#64748b;margin-right:6px;vertical-align:middle}
  .dot.on{background:#22c55e}
</style>
</head>
<body>
  <div class="card">
    <h1>EasyVoIP Web Phone</h1>
    <p class="sub"><span id="dot" class="dot"></span><span id="server"></span></p>

    <div id="loginBox">
      <label>Extension</label>
      <input id="ext" inputmode="numeric" placeholder="e.g. 101" autocomplete="username">
      <label>Password</label>
      <input id="pw" type="password" placeholder="your extension password" autocomplete="current-password">
      <button id="connectBtn" class="primary">Connect</button>
    </div>

    <div id="dialBox" class="hidden">
      <label>Call extension (or 600 for echo test)</label>
      <input id="target" inputmode="numeric" placeholder="e.g. 102">
      <div class="row">
        <button id="callBtn" class="call">Call</button>
        <button id="hangBtn" class="hang" disabled>Hang up</button>
      </div>
      <button id="logoutBtn" class="primary" style="background:#475569">Disconnect</button>
    </div>

    <div id="status" class="status">Enter your extension and password.</div>
  </div>

  <audio id="remoteAudio" autoplay></audio>
  <script src="https://cdn.jsdelivr.net/npm/jssip@3.10.1/dist/jssip.min.js"></script>
  <script>
  (function(){
    var HOST = location.hostname;                 // domain
    var WSS  = 'wss://' + location.host + '/ws';   // nginx proxies /ws to asterisk
    document.getElementById('server').textContent = HOST;

    var ua = null, session = null;
    var $ = function(id){ return document.getElementById(id); };
    function setStatus(t){ $('status').textContent = t; }
    function online(on){ $('dot').className = 'dot' + (on ? ' on' : ''); }

    if (typeof JsSIP === 'undefined'){
      setStatus('Could not load the calling library (JsSIP). Check the network.');
      return;
    }

    function connect(){
      var ext = $('ext').value.trim(), pw = $('pw').value;
      if (!ext || !pw){ setStatus('Extension and password are required.'); return; }
      var socket = new JsSIP.WebSocketInterface(WSS);
      ua = new JsSIP.UA({
        sockets: [socket],
        uri: 'sip:' + ext + '@' + HOST,
        password: pw,
        session_timers: false,
        register: true
      });

      ua.on('registered',   function(){ online(true);  showDial(); setStatus('Registered as ' + ext + '. Ready to call.'); });
      ua.on('unregistered', function(){ online(false); setStatus('Not registered.'); });
      ua.on('registrationFailed', function(e){ online(false); setStatus('Registration failed: ' + (e.cause || 'check password')); });
      ua.on('disconnected', function(){ online(false); setStatus('Disconnected from server.'); });

      ua.on('newRTCSession', function(data){
        session = data.session;
        wireSession();
        if (session.direction === 'incoming'){
          setStatus('Incoming call - answering...');
          session.answer({ mediaConstraints:{ audio:true, video:false } });
        }
      });

      ua.start();
      setStatus('Connecting...');
    }

    function wireSession(){
      $('callBtn').disabled = true; $('hangBtn').disabled = false;
      session.on('ended',    endCall);
      session.on('failed',   function(e){ setStatus('Call failed: ' + (e.cause||'')); endCall(); });
      session.on('confirmed',function(){ setStatus('In call.'); });
      session.connection && attachRemote(session.connection);
      session.on('peerconnection', function(e){ attachRemote(e.peerconnection); });
    }

    function attachRemote(pc){
      pc.ontrack = function(ev){ $('remoteAudio').srcObject = ev.streams[0]; };
    }

    function call(){
      var t = $('target').value.trim();
      if (!t){ setStatus('Enter an extension to call.'); return; }
      if (!ua || !ua.isRegistered()){ setStatus('Not connected yet.'); return; }
      setStatus('Calling ' + t + '...');
      ua.call('sip:' + t + '@' + HOST, {
        mediaConstraints:{ audio:true, video:false },
        pcConfig:{ iceServers: [] }
      });
    }

    function hang(){ if (session){ session.terminate(); } }
    function endCall(){ session = null; $('callBtn').disabled = false; $('hangBtn').disabled = true; }

    function showDial(){ $('loginBox').classList.add('hidden'); $('dialBox').classList.remove('hidden'); }
    function showLogin(){ $('dialBox').classList.add('hidden'); $('loginBox').classList.remove('hidden'); }

    function logout(){ if (session) session.terminate(); if (ua) ua.stop(); online(false); showLogin(); setStatus('Disconnected.'); }

    $('connectBtn').onclick = connect;
    $('callBtn').onclick = call;
    $('hangBtn').onclick = hang;
    $('logoutBtn').onclick = logout;
  })();
  </script>
</body>
</html>
HTML
  ok "panel page written to /var/www/easyvoip/index.html"

  # nginx: HTTPS on :8443 serves the page and proxies the SIP WebSocket.
  cat > /etc/nginx/sites-available/easyvoip <<EOF
server {
    listen 8443 ssl;
    listen [::]:8443 ssl;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    root /var/www/easyvoip;
    index index.html;

    location = /ws {
        proxy_pass http://127.0.0.1:8088/ws;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 3600s;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  ln -sf /etc/nginx/sites-available/easyvoip /etc/nginx/sites-enabled/easyvoip
  if nginx -t >/dev/null 2>&1; then
    systemctl enable nginx >/dev/null 2>&1 || true
    systemctl restart nginx
    ok "nginx panel site enabled on :8443"
  else
    err "nginx config test failed - run 'nginx -t' to see why"; nginx -t || true
  fi

  # open the panel port
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 8443/tcp >/dev/null 2>&1 || true; ok "ufw: 8443/tcp opened"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --add-port=8443/tcp --permanent >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true; ok "firewalld: 8443/tcp opened"
  else
    warn "no active ufw/firewalld - ensure 8443/tcp is open in your cloud firewall."
  fi
fi

# ---------- auto-renew SSL (reload asterisk on renewal) ----------
if [ "$TLS_ENABLED" -eq 1 ]; then
  cat > /etc/letsencrypt/renewal-hooks/deploy/easyvoip.sh <<HOOK
#!/usr/bin/env bash
cp /etc/letsencrypt/live/$DOMAIN/fullchain.pem /etc/asterisk/keys/fullchain.pem
cp /etc/letsencrypt/live/$DOMAIN/privkey.pem   /etc/asterisk/keys/privkey.pem
chown -R asterisk:asterisk /etc/asterisk/keys
systemctl restart asterisk
systemctl reload nginx 2>/dev/null || true
HOOK
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/easyvoip.sh 2>/dev/null || true
  ok "SSL auto-renewal hook installed"
fi

# ---------- restart (NOT reload - reload misses new objects) ----------
info "Restarting Asterisk ..."
systemctl enable asterisk >/dev/null 2>&1 || true
systemctl restart asterisk
sleep 3

# ---------- verify ----------
echo
if systemctl is-active --quiet asterisk; then
  ok "Asterisk service is active"
else
  err "Asterisk did not start - check: journalctl -u asterisk -n50"; exit 1
fi

info "Loaded endpoints:"
asterisk -rx "pjsip show endpoints" 2>/dev/null | grep -E "Endpoint:" || \
  warn "could not query endpoints yet (try: asterisk -rx 'pjsip show endpoints')"

if [ "$WANT_PANEL" -eq 1 ]; then
  code="$(curl -ksS -o /dev/null -w '%{http_code}' https://127.0.0.1:8443/ 2>/dev/null || echo 000)"
  if systemctl is-active --quiet nginx && [ "$code" = "200" ]; then
    ok "Web panel is serving on :8443 (HTTP $code)"
  else
    warn "panel check inconclusive (nginx active? HTTP $code) - open https://$DOMAIN:8443 to test"
  fi
fi

SRV="${DOMAIN:-$PUBIP}"
echo
c '1;32' "=================================================="
c '1;32' "  EasyVoIP is ready"
c '1;32' "=================================================="
if [ "$WANT_PANEL" -eq 1 ]; then
  c '1;36' "Web panel (call from a browser, no app):"
  echo "   Open:  https://$DOMAIN:8443"
  echo "   Log in with an extension number + its password, then dial another extension."
  echo
fi
echo "Or point a SIP softphone (Zoiper, Linphone, Groundwire...) at:"
echo "   Server / Domain : $SRV"
if [ "$TLS_ENABLED" -eq 1 ]; then
  echo "   Transport       : TLS  port 5061   (encrypted)"
else
  echo "   Transport       : UDP  port $SIPPORT"
fi
for idx in "${!EXT_NUM[@]}"; do
  echo "   User ${EXT_NUM[$idx]}  ->  password: (the one you set)"
done
echo
echo "Test audio:  register one extension, then dial 600 (echo test)."
echo "Two-way call: register two phones, dial one extension from the other."
echo
echo "Manage:  systemctl restart asterisk   |   asterisk -rvvv"
