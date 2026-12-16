#!/bin/bash
# Sagar Garments: check the road from this server to India Post (test site). Also prefers IPv4.
H=test.cept.gov.in
grep -q '^precedence ::ffff:0:0/96' /etc/gai.conf 2>/dev/null || echo 'precedence ::ffff:0:0/96  100' >> /etc/gai.conf
systemctl restart tinyproxy
echo "== Addresses of $H:"; getent ahosts $H | awk '{print $1}' | sort -u
echo "== Server IPv6: $(ip -6 addr show scope global | grep -c inet6) address(es)"
v4=$(curl -4 -s -o /dev/null -w "%{http_code}" -m 20 -X POST -H 'Content-Type: application/json' -d '{}' https://$H/beextcustomer/v1/access/login)
echo "== IPv4 test: $v4  (400/401 = door open, 000 = door closed)"
if [ "$v4" = "000" ]; then curl -4 -sv -m 20 https://$H/ -o /dev/null 2>&1 | grep -iE "connected|ssl|tls|reset|closed|error" | head -5; fi
echo "== Server clock (UTC): $(date -u '+%Y-%m-%d %H:%M')"
t12=$(curl -4 -k -s -o /dev/null -w "%{http_code}" -m 20 --tlsv1.2 --tls-max 1.2 -X POST -H 'Content-Type: application/json' -d '{}' https://$H/beextcustomer/v1/access/login)
echo "== TLS 1.2 only test: $t12"
echo | timeout 20 openssl s_client -connect $H:443 -servername $H -tls1_2 -brief 2>&1 | grep -iE "protocol|cipher|errno|reset|verif" | head -3
echo "CHECK-DONE"
