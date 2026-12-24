#!/usr/bin/env bash
# VayDNS / Phoenix VPN server manager - run on the VPS as root: bash vaydns-menu.sh
set -uo pipefail

BIN=/usr/local/bin/vaydns-server
DIR=/etc/vaydns
CONF=$DIR/config.env
UNIT=/etc/systemd/system/vaydns-server.service
FW_UNIT=/etc/systemd/system/vaydns-firewall.service
PORT=5300
SOCKS_PORT=8000
BIN_URL=https://raw.githubusercontent.com/phoenixdnsvpn/phoenix-vpn/main/scripts/vaydns-server
BIN_SHA256=4d32f36fb50e387c57bba3bb8d9ffd2fe8140d9c770f9c668ea8ade5f11d1d25
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

say()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

installed()  { [[ -f $CONF && -x $BIN ]]; }
need_installed() { installed || die "غير مثبت. اختر 1 أولاً / Not installed"; }

detect_os() {
  if command -v apt-get >/dev/null; then
    FAMILY=deb; DANTE=danted; DANTE_CONF=/etc/danted.conf
  elif command -v dnf >/dev/null; then
    FAMILY=rhel; DANTE=sockd; DANTE_CONF=/etc/sockd.conf
  else
    die "Unsupported OS (Ubuntu 22.04+, Debian 12+, Rocky/Alma 9+)"
  fi
}

load_config() {
  DOMAIN=$(sed -n 's/^DOMAIN=//p' "$CONF")
  RTYPE=$(sed -n 's/^RTYPE=//p' "$CONF")
  COMPAT=$(sed -n 's/^COMPAT=//p' "$CONF")
}

ask_config() {
  local d r c
  local re='^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(,([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,})*$'
  read -rp "دومين النفق / Tunnel domain (مثال t.example.com) [${DOMAIN:-}]: " d
  DOMAIN=${d:-${DOMAIN:-}}
  [[ $DOMAIN =~ $re ]] || die "دومين غير صحيح / Invalid domain"
  read -rp "وضع DNSTT المتوافق؟ (y/N) [${COMPAT:-n}]: " c
  c=${c:-${COMPAT:-n}}
  if [[ $c == [yY] ]]; then
    COMPAT=y; RTYPE=txt
  else
    COMPAT=n
    read -rp "نوع السجل / Record type (caa,txt,null) [${RTYPE:-caa}]: " r
    RTYPE=${r:-${RTYPE:-caa}}
    [[ $RTYPE =~ ^(caa|txt|null)$ ]] || die "نوع غير صحيح / Invalid type"
  fi
}

timers() {
  if [[ $COMPAT == y ]]; then IDLE=2m; KEEP=10s; FLAG="-dnstt-compat"
  else IDLE=10s; KEEP=2s; FLAG=""; fi
}

write_service() {
  timers
  cat > "$UNIT" <<UNITEOF
[Unit]
Description=VayDNS Tunnel Server
After=network-online.target $DANTE.service
Wants=network-online.target

[Service]
User=vaydns
Group=vaydns
ExecStart=$BIN -udp :$PORT -privkey-file $DIR/server.key -mtu 1232 -record-type $RTYPE $FLAG -idle-timeout $IDLE -keepalive $KEEP -domain $DOMAIN -upstream 127.0.0.1:$SOCKS_PORT
Restart=always
RestartSec=5
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNITEOF
  printf 'DOMAIN=%s\nRTYPE=%s\nCOMPAT=%s\n' "$DOMAIN" "$RTYPE" "$COMPAT" > "$CONF"
  systemctl daemon-reload
}

get_binary() {
  local tmp; tmp=$(mktemp)
  if [[ -f $SCRIPT_DIR/vaydns-server ]]; then
    cp "$SCRIPT_DIR/vaydns-server" "$tmp"
  else
    say "Downloading vaydns-server..."
    curl -fL --retry 3 -o "$tmp" "$BIN_URL" || die "فشل التنزيل. ارفع ملف vaydns-server بجانب السكريبت"
  fi
  echo "$BIN_SHA256  $tmp" | sha256sum -c --status || die "بصمة الملف لا تطابق النسخة المفحوصة / Checksum mismatch"
  install -m 755 "$tmp" "$BIN"; rm -f "$tmp"
  "$BIN" -v >/dev/null 2>&1 || "$BIN" -help >/dev/null 2>&1 || die "البرنامج لا يعمل على هذا النظام (يحتاج glibc 2.34+)"
}

# Only adds rules for this service. It never flushes your firewall or touches SSH.
open_firewall() {
  if systemctl is-active --quiet firewalld; then
    firewall-cmd -q --permanent --add-forward-port=port=53:proto=udp:toport=$PORT
    firewall-cmd -q --permanent --add-masquerade
    firewall-cmd -q --reload
    return
  fi
  if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw allow $PORT/udp >/dev/null
  fi
  local ipt; ipt=$(command -v iptables) || die "iptables not found"
  local nat="PREROUTING -p udp --dport 53 -m addrtype --dst-type LOCAL -j REDIRECT --to-ports $PORT"
  local inp="INPUT -p udp --dport $PORT -j ACCEPT"
  cat > "$FW_UNIT" <<FWEOF
[Unit]
Description=VayDNS port 53 redirect
After=network.target ufw.service netfilter-persistent.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '$ipt -t nat -C $nat 2>/dev/null || $ipt -t nat -I $nat'
ExecStart=/bin/sh -c '$ipt -C $inp 2>/dev/null || $ipt -I $inp'
ExecStop=-$ipt -t nat -D $nat
ExecStop=-$ipt -D $inp

[Install]
WantedBy=multi-user.target
FWEOF
  systemctl daemon-reload
  systemctl enable -q vaydns-firewall
  systemctl restart vaydns-firewall
}

setup_dante() {
  local iface
  iface=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n $iface ]] || die "No default network interface"
  [[ -f $DANTE_CONF && ! -f $DANTE_CONF.before-vaydns ]] && cp "$DANTE_CONF" "$DANTE_CONF.before-vaydns"
  cat > "$DANTE_CONF" <<DEOF
logoutput: syslog
internal: 127.0.0.1 port = $SOCKS_PORT
external: $iface
socksmethod: none
clientmethod: none
user.privileged: root
user.unprivileged: nobody

client pass { from: 127.0.0.1/32 to: 0.0.0.0/0 }
# tunnel users must not reach services on the server itself
socks block { from: 0.0.0.0/0 to: 127.0.0.0/8 }
socks pass  { from: 127.0.0.1/32 to: 0.0.0.0/0 protocol: tcp udp }
DEOF
  systemctl enable -q "$DANTE"
  systemctl restart "$DANTE" || die "Dante failed: journalctl -u $DANTE"
}

do_install() {
  [[ $(uname -m) == x86_64 ]] || die "البرنامج المرفق يعمل على x86_64 فقط (ليس ARM)"
  detect_os
  DOMAIN= RTYPE= COMPAT=
  installed && load_config
  ask_config
  say "Installing packages..."
  if [[ $FAMILY == deb ]]; then
    apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q dante-server curl iptables iproute2 ca-certificates || die "apt failed"
  else
    dnf install -y epel-release && dnf install -y dante-server curl iptables iproute policycoreutils || die "dnf failed"
  fi
  systemctl stop vaydns-server 2>/dev/null
  if ss -lun | grep -qE ":$PORT\b"; then die "المنفذ $PORT/udp مستخدم / port busy"; fi
  get_binary
  command -v restorecon >/dev/null && restorecon "$BIN"
  id vaydns >/dev/null 2>&1 || useradd -r -M -s "$(command -v nologin)" vaydns || die "useradd failed"
  mkdir -p "$DIR"
  if [[ ! -f $DIR/server.key ]]; then
    "$BIN" -gen-key -privkey-file "$DIR/server.key" -pubkey-file "$DIR/server.pub" || die "keygen failed"
  fi
  chown vaydns:vaydns "$DIR/server.key"; chmod 600 "$DIR/server.key"
  setup_dante
  write_service
  open_firewall
  systemctl enable -q vaydns-server
  systemctl restart vaydns-server
  sleep 2
  systemctl is-active --quiet vaydns-server || die "الخدمة لم تعمل، اختر 4 لرؤية السجل"
  say "تم التثبيت / Installed"
  do_link
}

do_link() {
  need_installed; load_config; timers
  local pub d extra=""
  pub=$(tr -d '[:space:]' < "$DIR/server.pub")
  [[ $COMPAT == y ]] && extra="&dnstt-compat=true"
  echo; echo "انسخ الرابط ثم في التطبيق: القائمة > Import"
  for d in ${DOMAIN//,/ }; do
    echo
    echo "dnst://$d/vaydns/socks5?pubkey=$pub&record-type=$RTYPE&clientid-size=2&keepalive=$KEEP&idle-timeout=$IDLE$extra#MyServer"
  done
}

do_change() {
  need_installed; detect_os; load_config
  ask_config; write_service
  systemctl restart vaydns-server || die "restart failed"
  say "تم التعديل / Updated"
  do_link
}

do_status() {
  need_installed; detect_os; load_config
  local s
  for s in vaydns-server "$DANTE"; do echo "$s: $(systemctl is-active "$s")"; done
  echo "Domain: $DOMAIN | Type: $RTYPE | Compat: $COMPAT"
  ss -lunp | grep ":$PORT" || warn "لا يوجد استماع على $PORT"
  journalctl -u vaydns-server -n 20 --no-pager
}

do_restart() {
  need_installed; detect_os
  systemctl restart "$DANTE" vaydns-server || die "restart failed"
  [[ -f $FW_UNIT ]] && systemctl restart vaydns-firewall
  say "تمت إعادة التشغيل / Restarted"
}

do_uninstall() {
  detect_os
  local a
  read -rp "متأكد من الحذف؟ ستضيع المفاتيح (y/N): " a
  [[ $a == [yY] ]] || return 0
  systemctl disable --now vaydns-server vaydns-firewall 2>/dev/null
  if systemctl is-active --quiet firewalld; then
    # masquerade is left as is: other services may depend on it
    firewall-cmd -q --permanent --remove-forward-port=port=53:proto=udp:toport=$PORT
    firewall-cmd -q --reload
  fi
  command -v ufw >/dev/null && ufw delete allow $PORT/udp >/dev/null 2>&1
  if [[ -f $DANTE_CONF.before-vaydns ]]; then
    mv "$DANTE_CONF.before-vaydns" "$DANTE_CONF"
  fi
  systemctl disable --now "$DANTE" 2>/dev/null
  rm -rf "$DIR" "$BIN" "$UNIT" "$FW_UNIT"
  userdel vaydns 2>/dev/null
  systemctl daemon-reload
  say "تم الحذف / Removed"
}

[[ $EUID -eq 0 ]] || die "شغّل السكريبت بصلاحية root:  sudo bash $0"

while true; do
  cat <<'MENU'

========= VayDNS Server =========
 1) Install        | تثبيت السيرفر
 2) Show link      | عرض رابط الاتصال
 3) Change config  | تعديل الإعدادات
 4) Status & logs  | الحالة والسجل
 5) Restart        | إعادة التشغيل
 6) Uninstall      | حذف السيرفر
 0) Exit           | خروج
=================================
MENU
  read -rp "اختر / Choose: " choice || exit 0
  case $choice in
    1) (do_install) ;;
    2) (do_link) ;;
    3) (do_change) ;;
    4) (do_status) ;;
    5) (do_restart) ;;
    6) (do_uninstall) ;;
    0) exit 0 ;;
    *) warn "خيار غير صحيح / Invalid" ;;
  esac
done
