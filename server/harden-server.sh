#!/bin/bash
# Sagar Garments – make the VPS (109.122.43.198) safer. Safe to run more than once.
# Run as root in Termius:
#   curl -fsSL https://raw.githubusercontent.com/sagar2923-siri/sagar-store/main/server/harden-server.sh | bash
# What it does:
#   1) fail2ban: blocks an internet address for 1 day after 5 wrong SSH passwords.
#   2) Automatic security updates for Ubuntu every day.
#   3) SSH allows only 3 password tries per connection.
# It does NOT turn off password login, so your Termius login keeps working.
set -e
export DEBIAN_FRONTEND=noninteractive
echo "1/4 Installing fail2ban and automatic updates…"
apt-get update -qq >/dev/null
apt-get install -y -qq fail2ban unattended-upgrades >/dev/null

echo "2/4 Blocking password guessing (fail2ban)…"
cat > /etc/fail2ban/jail.d/sagar-sshd.local <<'J'
[sshd]
enabled = true
port = ssh
maxretry = 5
findtime = 10m
bantime = 1d
J
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban

echo "3/4 Turning on daily security updates…"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'U'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
U
systemctl enable unattended-upgrades >/dev/null 2>&1 || true
systemctl restart unattended-upgrades >/dev/null 2>&1 || true

echo "4/4 Limiting SSH password tries…"
mkdir -p /etc/ssh/sshd_config.d
echo "MaxAuthTries 3" > /etc/ssh/sshd_config.d/60-sagar.conf
if sshd -t 2>/dev/null; then
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
else
  rm -f /etc/ssh/sshd_config.d/60-sagar.conf
  echo "(SSH setting skipped – your SSH config did not accept it; nothing changed there)"
fi

echo
echo "fail2ban: $(systemctl is-active fail2ban)   updates: $(systemctl is-active unattended-upgrades)   proxy: $(systemctl is-active tinyproxy 2>/dev/null || echo '?')"
echo "✅ SERVER SAFETY DONE"
