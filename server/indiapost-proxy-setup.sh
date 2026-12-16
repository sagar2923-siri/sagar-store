#!/bin/bash
# Sagar Garments: small proxy so India Post sees our fixed IP. Safe to run again.
set -e
export DEBIAN_FRONTEND=noninteractive
echo "== Installing (1-2 min)..."
apt-get update -qq
apt-get install -y -qq tinyproxy ufw curl openssl >/dev/null
PW_FILE=/root/.sgproxy_pw
[ -s "$PW_FILE" ] || openssl rand -hex 16 > "$PW_FILE"
chmod 600 "$PW_FILE"
PW=$(cat "$PW_FILE")
cat > /etc/tinyproxy/filter <<'F'
(^|\.)cept\.gov\.in$
(^|\.)indiapost\.gov\.in$
(^|\.)ipify\.org$
F
cat > /etc/tinyproxy/tinyproxy.conf <<C
User tinyproxy
Group tinyproxy
Port 8899
Timeout 120
DefaultErrorFile "/usr/share/tinyproxy/default.html"
LogFile "/var/log/tinyproxy/tinyproxy.log"
LogLevel Warning
PidFile "/run/tinyproxy/tinyproxy.pid"
MaxClients 50
BasicAuth sgproxy $PW
Filter "/etc/tinyproxy/filter"
FilterType ere
FilterDefaultDeny Yes
ConnectPort 443
DisableViaHeader Yes
C
systemctl enable tinyproxy >/dev/null 2>&1 || true
systemctl restart tinyproxy
ufw allow 22/tcp >/dev/null
ufw allow 8899/tcp >/dev/null
ufw --force enable >/dev/null
sleep 2
IP=$(curl -s -x "http://sgproxy:$PW@127.0.0.1:8899" https://api.ipify.org || true)
if [ -n "$IP" ]; then
  echo ""
  echo "SETUP-OK  (server IP $IP)"
  echo "Copy the next line ONLY into admin India Post Setup. Never send it in chat:"
  echo "PROXY=http://sgproxy:$PW@$IP:8899"
else
  echo "SETUP-FAILED: send a screenshot of this screen."
  systemctl status tinyproxy --no-pager | tail -5
fi
