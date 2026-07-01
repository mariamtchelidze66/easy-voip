#!/usr/bin/env bash
#
# EasyVoIP - one-command internal VoIP server (Asterisk 20 / PJSIP)
#
#   Install:  wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/install.sh | bash
#
# Builds a working internal SIP calling server between users on THIS machine
# (extensions call each other - no real phone number / external trunk needed).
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

ask DOMAIN  "Domain for encrypted SIP + SSL (leave blank to skip)" ""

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
if [ "$TLS_ENABLED" -eq 1 ]; then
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

# ---------- auto-renew SSL (reload asterisk on renewal) ----------
if [ "$TLS_ENABLED" -eq 1 ]; then
  cat > /etc/letsencrypt/renewal-hooks/deploy/easyvoip.sh <<HOOK
#!/usr/bin/env bash
cp /etc/letsencrypt/live/$DOMAIN/fullchain.pem /etc/asterisk/keys/fullchain.pem
cp /etc/letsencrypt/live/$DOMAIN/privkey.pem   /etc/asterisk/keys/privkey.pem
chown -R asterisk:asterisk /etc/asterisk/keys
systemctl restart asterisk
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

SRV="${DOMAIN:-$PUBIP}"
echo
c '1;32' "=================================================="
c '1;32' "  EasyVoIP is ready"
c '1;32' "=================================================="
echo "Point a SIP softphone (Zoiper, Linphone, Groundwire...) at:"
echo "   Server / Domain : $SRV"
if [ "$TLS_ENABLED" -eq 1 ]; then
  echo "   Transport       : TLS  port 5061   (encrypted)"
  echo "   WebRTC (WSS)    : wss://$DOMAIN:8089/ws"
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
