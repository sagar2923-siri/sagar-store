#!/usr/bin/env bash
# Sagar Garments WhatsApp bot - installs n8n + HTTPS on this Ubuntu server.
# Safe to run again (updates workflows, never deletes your keys or data).
# Usage (as root):  curl -fsSL https://raw.githubusercontent.com/sagar2923-siri/sagar-store/main/whatsapp-bot/server/install.sh | bash
# The whole script is one function so that "curl | bash" reads it completely before running
# (otherwise 'docker compose exec' would swallow the rest of the script from stdin).
set -euo pipefail
main() {
DOMAIN="${N8N_DOMAIN:-n8n.sagargarments.in}"
REPO_RAW="https://raw.githubusercontent.com/sagar2923-siri/sagar-store/main/whatsapp-bot"
DIR=/opt/sg-n8n
say() { echo -e "\n\033[1;32m==> $*\033[0m"; }
die() { echo -e "\n\033[1;31mERROR: $*\033[0m"; exit 1; }

[ "$(id -u)" = 0 ] || die "Run as root (type: sudo -i  then run again)"
grep -qi ubuntu /etc/os-release || die "This script is for Ubuntu"

say "1/7 Swap memory (so n8n does not run out of RAM)"
if [ "$(swapon --noheadings | wc -l)" = 0 ]; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "2 GB swap added"
else echo "swap already present"; fi

say "2/7 Docker"
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-v2 curl dnsutils >/dev/null
fi
systemctl enable --now docker >/dev/null

say "3/7 Files in $DIR"
mkdir -p "$DIR/import"
cd "$DIR"
for f in docker-compose.yml Caddyfile; do curl -fsSL "$REPO_RAW/server/$f" -o "$f"; done
for f in 1-customer-messages.json 2-telegram-buttons.json 3-daily-weekly-reports.json credentials-empty.json; do
  curl -fsSL "$REPO_RAW/n8n/$f" -o "import/$f"
done
if [ ! -f .env ]; then
  echo "N8N_DOMAIN=$DOMAIN" > .env
  echo "N8N_ENCRYPTION_KEY=$(openssl rand -hex 32)" >> .env
  chmod 600 .env
fi

say "4/7 Firewall (open 80 + 443 for HTTPS; India Post proxy and SSH untouched)"
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
  ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; echo "ufw: 80, 443 allowed"
else echo "ufw not active - nothing to change"; fi

say "5/7 DNS check for $DOMAIN"
MYIP=$(curl -fsS4 https://api.ipify.org || true)
DNSIP=$(dig +short A "$DOMAIN" @1.1.1.1 | tail -1 || true)
echo "server IP: $MYIP   $DOMAIN -> ${DNSIP:-not set}"
[ -n "$DNSIP" ] && [ "$DNSIP" = "$MYIP" ] || echo -e "\033[1;33mWARNING: GoDaddy A record '${DOMAIN%%.*}' -> $MYIP is missing. HTTPS will start working a few minutes after you add it.\033[0m"

say "6/7 Start n8n"
docker compose pull -q
docker compose up -d
for i in $(seq 1 60); do docker compose exec -T n8n wget -qO- http://127.0.0.1:5678/healthz >/dev/null 2>&1 && break; sleep 3; done
docker compose exec -T n8n wget -qO- http://127.0.0.1:5678/healthz >/dev/null 2>&1 || die "n8n did not start. Send a screenshot of: docker compose -f $DIR/docker-compose.yml logs --tail 50"

say "7/7 Import bot workflows"
if [ ! -f .creds_imported ]; then
  docker compose exec -T n8n n8n import:credentials --input=/import/credentials-empty.json 2>&1 | grep -i "import" || true
  touch .creds_imported
else echo "credentials already exist - kept as they are"; fi
for f in 1-customer-messages 2-telegram-buttons 3-daily-weekly-reports; do
  docker compose exec -T n8n n8n import:workflow --input=/import/$f.json 2>&1 | grep -i "import" || true
done
for id in sgWaFlowInbound1 sgWaFlowReports1; do
  docker compose exec -T n8n n8n publish:workflow --id=$id >/dev/null 2>&1 || true
done
docker compose restart n8n >/dev/null

echo -e "\n\033[1;32m✅ DONE\033[0m  Open https://$DOMAIN on your phone and create the n8n owner account."
echo "YCloud webhook URL: https://$DOMAIN/webhook/sg-whatsapp-in"
}
main "$@" </dev/null
