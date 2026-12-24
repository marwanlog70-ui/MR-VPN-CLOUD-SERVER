#!/usr/bin/env bash
# ينشر VLESS + WebSocket على Cloud Run. شغّله داخل Cloud Shell:
#   bash deploy.sh PROJECT_ID
set -euo pipefail

PROJECT="${1:?الاستخدام: bash deploy.sh PROJECT_ID}"
REGION="us-central1"
SERVICE="my-vless"
UUID="$(cat /proc/sys/kernel/random/uuid)"
WSPATH="/$(openssl rand -hex 8)"

mkdir -p "$HOME/vless-run"
cd "$HOME/vless-run"

cat > config.json <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "port": 8080,
    "protocol": "vless",
    "settings": {"clients": [{"id": "$UUID"}], "decryption": "none"},
    "streamSettings": {"network": "ws", "wsSettings": {"path": "$WSPATH"}}
  }],
  "outbounds": [{"protocol": "freedom"}]
}
EOF

cat > Dockerfile <<'EOF'
FROM ghcr.io/xtls/xray-core:26.7.28
COPY config.json /usr/local/etc/xray/config.json
ENTRYPOINT ["/usr/local/bin/xray"]
CMD ["run", "-c", "/usr/local/etc/xray/config.json"]
EOF

gcloud config set project "$PROJECT"
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com
gcloud run deploy "$SERVICE" --source . --region "$REGION" --port 8080 \
  --allow-unauthenticated --timeout 3600 --max-instances 1

HOST="$(gcloud run services describe "$SERVICE" --region "$REGION" --format 'value(status.url)')"
HOST="${HOST#https://}"

echo
echo "رابطك (لا تنشره):"
echo "vless://$UUID@$HOST:443?type=ws&security=tls&sni=$HOST&host=$HOST&path=%2F${WSPATH#/}#MyVLESS"
echo
echo "رابط بعنوان IP الثابت في الإعداد:"
echo "vless://$UUID@216.239.38.126:443?type=ws&security=tls&sni=$HOST&host=$HOST&path=%2F${WSPATH#/}#MyVLESS-IP"
