#!/usr/bin/env bash
# MR VPN TUNNEL - GitHub Codespaces / Debian / Ubuntu
# Xray VLESS + WebSocket + Cloudflare Quick Tunnel + optional SSH
# NOTE: Codespaces is an ephemeral development environment, not a 24/7 VPS.
set -Eeuo pipefail

R='\033[1;31m'; G='\033[1;32m'; Y='\033[1;33m'; B='\033[1;34m'; C='\033[1;36m'; W='\033[1;37m'; D='\033[0;90m'; N='\033[0m'
ok(){ echo -e "${G}[ OK ]${N} $*"; }
err(){ echo -e "${R}[FAIL]${N} $*" >&2; }
inf(){ echo -e "${C}[INFO]${N} $*"; }
warn(){ echo -e "${Y}[WARN]${N} $*"; }
pause(){ read -r -p 'Press Enter to continue... ' _ || true; }

if [[ -n "${TERMUX_VERSION:-}" || -d /data/data/com.termux ]]; then
  ENV=termux; SUDO=''
else
  ENV=linux; SUDO='sudo'
fi
if [[ "$ENV" == linux ]] && [[ ! -f /etc/os-release ]]; then err 'This script requires Debian/Ubuntu Linux.'; exit 1; fi
if [[ "$ENV" == linux ]] && [[ -n "${CODESPACES:-}" ]]; then PLATFORM='GitHub Codespaces'; else PLATFORM="$ENV"; fi

BASE="$HOME/.minivps"; XRAY="$BASE/xray"; CONF="$BASE/config.json"
TLOG="$BASE/tunnel.log"; XLOG="$BASE/xray.log"; PORT=8080; APIPORT=10085
API="127.0.0.1:$APIPORT"; WSPATH='/ws'
mkdir -p "$BASE"

banner(){ clear 2>/dev/null || true; echo -e "${C}MR VPN TUNNEL - CLOUD EDITION${N}"; echo -e "${D}Xray + VLESS/WS + Cloudflare Tunnel | $PLATFORM${N}"; echo; }
xray_ok(){ [[ -x "$XRAY" ]] && "$XRAY" version >/dev/null 2>&1; }
xray_run(){ pgrep -f "${XRAY//\//\\/} run -c ${CONF//\//\\/}" >/dev/null 2>&1 || pgrep -f "$XRAY run" >/dev/null 2>&1; }
tunnel_run(){ pgrep -f 'cloudflared tunnel --protocol' >/dev/null 2>&1; }
get_host(){ grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$TLOG" 2>/dev/null | tail -1 | sed 's#https://##' || true; }

ensure_config(){
  [[ -f "$CONF" ]] && return
  cat > "$CONF" <<JSON
{
  "log": {"loglevel": "warning"},
  "stats": {},
  "api": {"tag": "api", "services": ["StatsService"]},
  "policy": {"levels": {"0": {"statsUserUplink": true, "statsUserDownlink": true, "statsUserOnline": true}}},
  "inbounds": [
    {"listen": "127.0.0.1", "port": $PORT, "protocol": "vless", "settings": {"clients": [], "decryption": "none"}, "streamSettings": {"network": "ws", "wsSettings": {"path": "$WSPATH"}}},
    {"tag": "api", "listen": "127.0.0.1", "port": $APIPORT, "protocol": "dokodemo-door", "settings": {"address": "127.0.0.1"}}
  ],
  "outbounds": [{"protocol": "freedom"}],
  "routing": {"rules": [{"type": "field", "inboundTag": ["api"], "outboundTag": "api"}]}
}
JSON
}

install_packages(){
  inf 'Installing required packages...'
  if [[ "$ENV" == termux ]]; then
    pkg update -y && pkg install -y curl unzip jq openssh cloudflared
  else
    $SUDO apt-get update
    $SUDO apt-get install -y curl unzip jq ca-certificates openssh-server
    if ! command -v cloudflared >/dev/null 2>&1; then
      local arch; arch=$(dpkg --print-architecture)
      case "$arch" in amd64|arm64) ;; *) err "Unsupported Debian package architecture: $arch"; return 1;; esac
      curl -fL --retry 3 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}.deb" -o "$BASE/cloudflared.deb"
      $SUDO dpkg -i "$BASE/cloudflared.deb"
    fi
  fi
  ok 'Packages installed.'
}

install_xray(){
  local arch os url
  case "$(uname -m)" in
    x86_64|amd64) arch='64' ;;
    aarch64|arm64) arch='arm64-v8a' ;;
    armv7l|armv8l) arch='arm32-v7a' ;;
    *) err "Unsupported CPU architecture: $(uname -m)"; return 1;;
  esac
  if [[ "$ENV" == termux ]]; then
    [[ "$arch" == 'arm64-v8a' ]] || { err 'Termux requires ARM64.'; return 1; }
    os='android'
  else os='linux'; fi
  url="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-${os}-${arch}.zip"
  inf "Downloading Xray ($os-$arch)..."
  curl -fL --retry 4 "$url" -o "$BASE/xray.zip" || { err 'Xray download failed.'; return 1; }
  unzip -o "$BASE/xray.zip" xray -d "$BASE" >/dev/null
  chmod 755 "$XRAY"
  xray_ok || { err 'Downloaded Xray binary cannot run on this machine.'; return 1; }
  ensure_config
  ok "Xray installed: $($XRAY version | head -1)"
}
install_all(){ install_packages && install_xray; }

start_xray(){
  xray_ok || { err 'Xray is not installed. Choose option 1.'; return 1; }
  ensure_config
  if xray_run; then pkill -f "$XRAY run" 2>/dev/null || true; sleep 1; fi
  nohup "$XRAY" run -c "$CONF" >"$XLOG" 2>&1 < /dev/null &
  sleep 2
  if xray_run; then ok "Xray is running on 127.0.0.1:$PORT"; else err 'Xray failed to start:'; tail -n 20 "$XLOG"; return 1; fi
}
stop_xray(){ pkill -f "$XRAY run" 2>/dev/null || true; ok 'Xray stop requested.'; }

start_tunnel(){
  command -v cloudflared >/dev/null 2>&1 || { err 'cloudflared missing. Choose option 1.'; return 1; }
  xray_run || { err 'Start Xray first (option 3).'; return 1; }
  pkill -f 'cloudflared tunnel --protocol' 2>/dev/null || true
  : > "$TLOG"
  nohup cloudflared tunnel --no-autoupdate --protocol http2 --url "http://127.0.0.1:$PORT" >"$TLOG" 2>&1 < /dev/null &
  inf 'Waiting for a temporary trycloudflare.com hostname...'
  local host=''; for _ in $(seq 1 45); do sleep 1; host=$(get_host); [[ -n "$host" ]] && break; done
  if [[ -n "$host" ]]; then ok "Tunnel hostname: $host"; warn 'Quick Tunnel hostname is temporary and changes after restart.'; else err 'No tunnel hostname received. Recent log:'; tail -n 25 "$TLOG"; return 1; fi
}
stop_tunnel(){ pkill -f 'cloudflared tunnel --protocol' 2>/dev/null || true; ok 'Tunnel stop requested.'; }

print_link(){
  local uuid="$1" name="$2" host; host=$(get_host)
  [[ -n "$host" ]] || { warn 'Start Cloudflare Tunnel first (option 5).'; return; }
  printf 'vless://%s@%s:443?encryption=none&security=tls&type=ws&host=%s&sni=%s&path=%%2Fws#MRVPN-%s\n' "$uuid" "$host" "$host" "$host" "$name"
}
add_user(){
  ensure_config; command -v jq >/dev/null || { err 'jq is missing.'; return 1; }
  read -r -p 'Username (letters/numbers/_/-): ' name
  [[ "$name" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || { err 'Invalid username.'; return 1; }
  if jq -e --arg n "$name" '.inbounds[0].settings.clients[]? | select(.email==$n)' "$CONF" >/dev/null; then err 'Username already exists.'; return 1; fi
  local uuid; uuid=$(cat /proc/sys/kernel/random/uuid)
  jq --arg id "$uuid" --arg e "$name" '.inbounds[0].settings.clients += [{"id":$id,"email":$e}]' "$CONF" > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
  ok "Added VLESS user: $name"
  if xray_run; then start_xray; fi
  print_link "$uuid" "$name"
}
del_user(){
  list_users; read -r -p 'Username to delete: ' name; [[ -n "$name" ]] || return
  jq --arg e "$name" '.inbounds[0].settings.clients |= map(select(.email != $e))' "$CONF" > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
  ok "Removed user if it existed: $name"; xray_run && start_xray || true
}
list_users(){
  [[ -f "$CONF" ]] || { warn 'No config yet.'; return; }
  echo '--- VLESS users ---'; jq -r '.inbounds[0].settings.clients[]? | "\(.email)  \(.id)"' "$CONF"
}
show_links(){
  [[ -f "$CONF" ]] || { warn 'No config yet.'; return; }
  while IFS=' ' read -r name uuid; do [[ -n "$uuid" ]] && { echo "$name"; print_link "$uuid" "$name"; }; done < <(jq -r '.inbounds[0].settings.clients[]? | "\(.email) \(.id)"' "$CONF")
}

stats_raw(){ "$XRAY" api statsquery --server="$API" -pattern 'user>>>'; }
connected_users(){
  xray_run || { err 'Xray is not running.'; return 1; }
  local raw; raw=$(stats_raw 2>/dev/null || true)
  [[ -n "$raw" ]] || { err 'Stats API unavailable. Restart Xray after installation.'; return 1; }
  echo "$raw" | jq -r '.stat[]? | [.name,.value] | @tsv' || true
  warn 'Values above are cumulative Xray stats; online-user reporting depends on Xray API support.'
}

ssh_start(){
  if [[ "$ENV" == termux ]]; then
    command -v sshd >/dev/null || { err 'Install packages first.'; return 1; }
    mkdir -p "$PREFIX/var/run"; sshd; ok "Termux SSH daemon started on port 8022 for $(whoami)."; inf 'Set password with: passwd'
  else
    $SUDO mkdir -p /run/sshd
    $SUDO ssh-keygen -A
    if pgrep -x sshd >/dev/null 2>&1; then ok 'sshd is already running.'; else $SUDO /usr/sbin/sshd; fi
    ok 'sshd started (port 22). In Codespaces, use port forwarding if you need to reach it.'
  fi
}
ssh_add_user(){
  if [[ "$ENV" == termux ]]; then warn 'Termux uses its single current user; run passwd.'; passwd; return; fi
  read -r -p 'SSH username: ' user
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { err 'Invalid username.'; return 1; }
  id "$user" >/dev/null 2>&1 && { err 'User already exists.'; return 1; }
  read -r -s -p 'SSH password: ' pass; echo
  $SUDO useradd -m -s /bin/bash "$user" && printf '%s:%s\n' "$user" "$pass" | $SUDO chpasswd && ok "Created SSH user: $user"
  unset pass
}

status(){
  xray_ok && echo -e " Xray binary : ${G}OK${N}" || echo -e " Xray binary : ${R}MISSING${N}"
  xray_run && echo -e " Xray        : ${G}RUNNING${N}" || echo -e " Xray        : ${R}STOPPED${N}"
  local host; host=$(get_host)
  tunnel_run && echo -e " Tunnel      : ${G}RUNNING${N} ${D}${host}${N}" || echo -e " Tunnel      : ${R}STOPPED${N}"
  pgrep -x sshd >/dev/null 2>&1 && echo -e " SSH         : ${G}RUNNING${N}" || echo -e " SSH         : ${R}STOPPED${N}"
}
quick_start(){ start_xray && start_tunnel && echo && show_links; }

while true; do
  banner; status; echo
  echo -e "${B}=============== MENU ===============${N}"
  echo ' 1) Install packages + Xray'
  echo ' 2) Quick start (Xray + Cloudflare Tunnel + links)'
  echo ' 3) Start / Restart Xray'
  echo ' 4) Stop Xray'
  echo ' 5) Start Cloudflare Tunnel'
  echo ' 6) Stop Cloudflare Tunnel'
  echo ' 7) Add VLESS user'
  echo ' 8) Delete VLESS user'
  echo ' 9) Show VLESS links'
  echo '10) Start SSH'
  echo '11) Add SSH user'
  echo '12) Show Xray user stats'
  echo ' 0) Exit'
  echo -e "${B}====================================${N}"
  read -r -p 'Choose: ' choice || exit 0
  case "$choice" in
    1) install_all; pause;; 2) quick_start; pause;; 3) start_xray; pause;;
    4) stop_xray; pause;; 5) start_tunnel; pause;; 6) stop_tunnel; pause;;
    7) add_user; pause;; 8) del_user; pause;; 9) show_links; pause;;
    10) ssh_start; pause;; 11) ssh_add_user; pause;; 12) connected_users; pause;;
    0) echo 'Bye - MR VPN TUNNEL'; exit 0;; *) err 'Invalid option'; sleep 1;;
  esac
done
