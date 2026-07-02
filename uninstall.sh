#!/usr/bin/env bash
#
# EasyVoIP - uninstaller
#
#   wget -qO- https://raw.githubusercontent.com/mariamtchelidze66/easy-voip/main/uninstall.sh | bash
#
# Cleanly removes what install.sh set up: the asterisk service + package,
# the generated configs and TLS keys, the firewall rules we opened, and the
# SSL auto-renew hook. Always asks before deleting, and backs configs up first.
#
set -euo pipefail

c(){ printf '\033[%sm%s\033[0m\n' "$1" "$2"; }
info(){ c '1;36' "> $1"; }
ok(){ c '1;32' "OK  $1"; }
warn(){ c '1;33' "!!  $1"; }
err(){ c '1;31' "XX  $1"; }
ask(){ local __p="$2" __d="${3:-}" __in
  if [ -n "$__d" ]; then read -rp "$__p [$__d]: " __in </dev/tty || true; __in="${__in:-$__d}"
  else read -rp "$__p: " __in </dev/tty || true; fi
  printf -v "$1" '%s' "$__in"; }

[ "$(id -u)" -eq 0 ] || { err "run as root (use sudo)"; exit 1; }

clear || true
c '1;35' "======================================"
c '1;35' "   EasyVoIP  -  uninstaller"
c '1;35' "======================================"
echo
warn "This will STOP and REMOVE the Asterisk VoIP server on this machine."
ask CONFIRM "Are you sure? (yes/no)" "no"
[ "$CONFIRM" = "yes" ] || { warn "aborted - nothing changed"; exit 0; }

CONFD=/etc/asterisk
TS="$(date +%Y%m%d-%H%M%S)"

# ---------- stop service ----------
info "Stopping Asterisk ..."
systemctl stop asterisk >/dev/null 2>&1 || true
systemctl disable asterisk >/dev/null 2>&1 || true
ok "service stopped and disabled"

# ---------- backup configs before deleting ----------
if [ -d "$CONFD" ]; then
  BK="/root/easyvoip-backup-$TS"
  mkdir -p "$BK"; chmod 700 "$BK"
  cp -a "$CONFD"/*.conf "$BK"/ 2>/dev/null || true
  [ -d "$CONFD/keys" ] && cp -a "$CONFD/keys" "$BK"/ 2>/dev/null || true
  ok "configs backed up to $BK"
fi

# ---------- close firewall ports we opened ----------
ask CLOSEFW "Close the SIP/RTP firewall ports we opened? (yes/no)" "yes"
if [ "$CLOSEFW" = "yes" ]; then
  ask SIPPORT "  SIP port to close" "5060"
  ask RTPMIN  "  RTP start port" "10000"
  ask RTPMAX  "  RTP end port"   "20000"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "$SIPPORT"/udp >/dev/null 2>&1 || true
    ufw delete allow "$RTPMIN":"$RTPMAX"/udp >/dev/null 2>&1 || true
    ufw delete allow 5061/tcp >/dev/null 2>&1 || true
    ufw delete allow 8089/tcp >/dev/null 2>&1 || true
    ok "ufw rules removed"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --remove-port="$SIPPORT"/udp --permanent >/dev/null 2>&1 || true
    firewall-cmd --remove-port="$RTPMIN"-"$RTPMAX"/udp --permanent >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    ok "firewalld rules removed"
  else
    warn "no active ufw/firewalld detected - skipped"
  fi
fi

# ---------- remove web panel (nginx site + page) if present ----------
if [ -e /etc/nginx/sites-enabled/easyvoip ] || [ -d /var/www/easyvoip ]; then
  info "Removing web panel ..."
  rm -f /etc/nginx/sites-enabled/easyvoip /etc/nginx/sites-available/easyvoip
  rm -rf /var/www/easyvoip
  systemctl reload nginx >/dev/null 2>&1 || true
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow 8443/tcp >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --remove-port=8443/tcp --permanent >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  ok "web panel removed (nginx package left installed)"
fi

# ---------- remove SSL renew hook ----------
if [ -f /etc/letsencrypt/renewal-hooks/deploy/easyvoip.sh ]; then
  rm -f /etc/letsencrypt/renewal-hooks/deploy/easyvoip.sh
  ok "SSL auto-renew hook removed (Let's Encrypt certs left in place)"
fi

# ---------- remove the asterisk package ----------
ask PURGE "Remove the Asterisk package itself too? (yes/no)" "yes"
if [ "$PURGE" = "yes" ]; then
  info "Purging asterisk ..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get purge -y -qq asterisk 'asterisk-*' >/dev/null 2>&1 || apt-get purge -y -qq asterisk >/dev/null 2>&1 || true
  apt-get autoremove -y -qq >/dev/null 2>&1 || true
  rm -rf "$CONFD"
  ok "asterisk removed and $CONFD deleted"
else
  warn "package kept. Configs remain in $CONFD (backup at /root/easyvoip-backup-$TS)."
fi

echo
c '1;32' "=================================================="
c '1;32' "  EasyVoIP uninstalled"
c '1;32' "=================================================="
echo "A backup of your configs is at: /root/easyvoip-backup-$TS"
