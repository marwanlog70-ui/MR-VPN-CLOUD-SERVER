#!/usr/bin/env bash
# UDP Custom installer adapted for Google Cloud Shell (user-space only).
set -Eeuo pipefail

REPO="https://raw.githubusercontent.com/noobconner21/UDP-Custom-Script/main"
BASE="${HOME}/.local/share/udp-custom"
BIN="${HOME}/.local/bin"
APP="${BASE}/system"
LOG="${BASE}/udp-custom.log"
PID="${BASE}/udp-custom.pid"

say(){ printf '\n[UDP-CUSTOM] %s\n' "$*"; }
fail(){ printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "$(uname -m)" == "x86_64" ]] || fail "البرنامج الأصلي متوفر لمعمارية x86_64 فقط."
command -v wget >/dev/null || fail "wget غير موجود."
command -v unzip >/dev/null || fail "unzip غير موجود. لا يمكن تثبيت الحزمة دون توفره."

mkdir -p "$BASE" "$BIN"
say "تنزيل برنامج UDP Custom..."
wget -q --show-progress "$REPO/udp-custom-linux-amd64" -O "$BASE/udp-custom"
chmod 700 "$BASE/udp-custom"

say "تنزيل الإعدادات..."
wget -q "$REPO/config.json" -O "$BASE/config.json"
chmod 600 "$BASE/config.json"

say "تنزيل ملفات لوحة الإدارة..."
wget -q --show-progress "$REPO/system.zip" -O "$BASE/system.zip"
rm -rf "$APP"
mkdir -p "$APP"
unzip -oq "$BASE/system.zip" -d "$APP"

# Rewrite the original VPS-only paths to user-writable Cloud Shell paths.
if grep -RIlE '/etc/Sslablk|/usr/local/bin|/root/udp' "$APP" >/dev/null 2>&1; then
  while IFS= read -r -d '' f; do
    sed -i \
      -e "s|/etc/Sslablk|$APP|g" \
      -e "s|/usr/local/bin|$BIN|g" \
      -e "s|/root/udp|$BASE|g" "$f"
  done < <(grep -RIlZ -E '/etc/Sslablk|/usr/local/bin|/root/udp' "$APP" || true)
fi

# Install menu launcher in the user's PATH.
if [[ -f "$APP/menu" ]]; then
  chmod +x "$APP"/*.sh "$APP/menu" 2>/dev/null || true
  ln -sf "$APP/menu" "$BIN/menu"
else
  say "لم أجد الملف menu داخل system.zip؛ تم تنزيل الملفات فقط."
fi

# User-space service controls; no systemd, reboot, /etc or root access.
cat > "$BIN/udp-custom-start" <<'EOF'
#!/usr/bin/env bash
set -e
BASE="${HOME}/.local/share/udp-custom"
PID="$BASE/udp-custom.pid"
LOG="$BASE/udp-custom.log"
mkdir -p "$BASE"
if [[ -s "$PID" ]] && kill -0 "$(cat "$PID")" 2>/dev/null; then
  echo "UDP Custom يعمل بالفعل (PID $(cat "$PID"))."
  exit 0
fi
cd "$BASE"
nohup "$BASE/udp-custom" server "$@" >>"$LOG" 2>&1 </dev/null &
echo $! > "$PID"
sleep 1
if kill -0 "$(cat "$PID")" 2>/dev/null; then
  echo "تم تشغيل العملية. السجل: $LOG"
else
  rm -f "$PID"
  echo "فشل التشغيل. آخر السجل:"
  tail -n 40 "$LOG" 2>/dev/null || true
  exit 1
fi
EOF

cat > "$BIN/udp-custom-stop" <<'EOF'
#!/usr/bin/env bash
BASE="${HOME}/.local/share/udp-custom"
PID="$BASE/udp-custom.pid"
if [[ -s "$PID" ]] && kill -0 "$(cat "$PID")" 2>/dev/null; then
  kill "$(cat "$PID")" && rm -f "$PID"
  echo "تم إيقاف UDP Custom."
else
  rm -f "$PID"
  echo "UDP Custom غير مشغل."
fi
EOF

cat > "$BIN/udp-custom-status" <<'EOF'
#!/usr/bin/env bash
BASE="${HOME}/.local/share/udp-custom"
PID="$BASE/udp-custom.pid"
if [[ -s "$PID" ]] && kill -0 "$(cat "$PID")" 2>/dev/null; then
  echo "UDP Custom يعمل (PID $(cat "$PID"))."
else
  echo "UDP Custom متوقف."
fi
EOF

chmod 700 "$BIN/udp-custom-start" "$BIN/udp-custom-stop" "$BIN/udp-custom-status"
say "اكتمل تنزيل الملفات وتجهيز مشغلات المستخدم."
say "أضف هذا المسار إلى PATH إذا لم يكن موجوداً:"
echo 'export PATH="$HOME/.local/bin:$PATH"'
say "الأوامر المتاحة: udp-custom-start [منافذ مستثناة] | udp-custom-status | udp-custom-stop"
say "لوحة الإدارة (إن كانت ملفاتها متوافقة): menu"
say "ملف الإعداد: $BASE/config.json"
say "السجل: $LOG"
echo
echo "تنبيه: Google Cloud Shell ليس VPS دائماً؛ قد يمنع استقبال UDP من الإنترنت،"
echo "وقد تتطلب إدارة حسابات النظام/المنافذ صلاحيات root غير متاحة."
echo "هذا التعديل لا يفعّل systemd ولا يعيد تشغيل بيئة Cloud Shell."
