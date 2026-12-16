#!/bin/bash
# mikrotik-rdp на Debian 13 VPS: host-network, nftables + fail2ban, данные в /srv/rdp
# запуск:  sudo ADMIN_IPS="203.0.113.5 198.51.100.0/24" bash debian-vps.sh
set -euo pipefail

IMAGE="${IMAGE:-ghcr.io/efkot-dev/mikrotik-rdp:latest}"
DATA="${DATA:-/srv/rdp}"
RDP_PORT="${RDP_PORT:-33489}"
RDP_USER="${RDP_USER:-admin}"
TZ_VALUE="${TZ:-Europe/Moscow}"
SWAP_SIZE="${SWAP_SIZE:-2G}"
SSH_PORT="${SSH_PORT:-$(awk '{print $4}' <<<"${SSH_CONNECTION:-}")}"
SSH_PORT="${SSH_PORT:-22}"
ADMIN_IPS="${ADMIN_IPS:-${SSH_CLIENT%% *}}"

[ "$(id -u)" = 0 ] || { echo "нужен root"; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "образ только linux/amd64"; exit 1; }
[ -n "$ADMIN_IPS" ] || { echo "задай ADMIN_IPS=\"IP/CIDR ...\" — иначе RDP будет закрыт всем"; exit 1; }
echo ">> ssh=$SSH_PORT rdp=$RDP_PORT admins=$ADMIN_IPS data=$DATA"

# 1. пакеты (docker-cli тянется рекомендацией docker.io — не урезать!)
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y docker.io nftables fail2ban ca-certificates

# 2. Docker без iptables: фильтрация целиком на хосте (nftables/fail2ban)
install -d /etc/docker
if [ -f /etc/docker/daemon.json ]; then
  cp -a /etc/docker/daemon.json "/etc/docker/daemon.json.bak.$(date +%s)"
fi
cat > /etc/docker/daemon.json <<'JSON'
{
  "iptables": false,
  "ip6tables": false
}
JSON
systemctl enable --now docker
systemctl restart docker

# 3. swap 2G + swappiness
if ! swapon --show=NAME --noheadings | grep -q .; then
  fallocate -l "$SWAP_SIZE" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/99-rdp.conf
sysctl -q -w vm.swappiness=10

# 4. данные
install -d -m 755 "$DATA" "$DATA/Soft" "$DATA/session.d"
if [ ! -f "$DATA/users.conf" ]; then
  PASS=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-16)
  printf '%s:%s\n' "$RDP_USER" "$PASS" > "$DATA/users.conf"
  echo ">> СОЗДАН $DATA/users.conf : $RDP_USER / $PASS  — сохрани пароль"
fi
chmod 600 "$DATA/users.conf"
touch "$DATA/entrypoint.log"   # без файла jail не стартует
if [ ! -f "$DATA/session.d/$RDP_USER.conf" ]; then
  cat > "$DATA/session.d/$RDP_USER.conf" <<EOF
START_FF=yes
START_TERMINAL=no
START_PANEL=yes
KB_LAYOUT="us,ru"
KB_OPTION="grp:alt_shift_toggle"
EOF
fi

# 5. nftables: своя таблица, chain input priority 100 policy drop
install -d /etc/nftables.d
ELEMS=$(printf '%s, ' $ADMIN_IPS); ELEMS=${ELEMS%, }
cat > /etc/nftables.d/rdp.nft <<EOF
#!/usr/sbin/nft -f
table inet rdp-vps {}
delete table inet rdp-vps

table inet rdp-vps {
  set rdp_admins {
    type ipv4_addr
    flags interval
    elements = { $ELEMS }
  }

  chain input {
    type filter hook input priority 100; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    meta l4proto icmp accept
    meta l4proto ipv6-icmp accept
    tcp dport $SSH_PORT accept
    tcp dport $RDP_PORT ip saddr @rdp_admins accept
  }
}
EOF
nft -f /etc/nftables.d/rdp.nft
if [ ! -f /etc/nftables.conf ]; then printf '#!/usr/sbin/nft -f\n' > /etc/nftables.conf; fi
grep -q 'nftables.d' /etc/nftables.conf || echo 'include "/etc/nftables.d/*.nft"' >> /etc/nftables.conf
systemctl enable nftables

# 6. fail2ban: AUTHFAIL из xrdp 0.10 (sesexec пишет в sesman.log -> entrypoint.log)
cat > /etc/fail2ban/filter.d/xrdp.conf <<'EOF'
[Definition]
# xrdp >= 0.10: [INFO ] AUTHFAIL: user=<login> ip=<ip> time=<ms>
failregex = ^.*AUTHFAIL: user=\S* ip=(?:::ffff:)?<HOST>(?::\d+)? time=\d+
ignoreregex = AUTHFAIL: user=\S* ip=unknown
datepattern = ^\[%%Y%%m%%d-%%H:%%M:%%S\]
EOF
cat > /etc/fail2ban/jail.d/xrdp.local <<EOF
[xrdp]
enabled   = true
port      = $RDP_PORT
protocol  = tcp
filter    = xrdp
logpath   = $DATA/entrypoint.log
backend   = polling
maxretry  = 5
findtime  = 10m
bantime   = 1h
ignoreip  = 127.0.0.1/8 ::1 $ADMIN_IPS
banaction = nftables-multiport[blocktype=drop]
EOF
systemctl enable --now fail2ban
systemctl restart fail2ban

# 7. образ и запуск
docker pull "$IMAGE"
docker rm -f rdp-desktop >/dev/null 2>&1 || true
docker run -d --name rdp-desktop \
  --restart unless-stopped \
  --network host \
  --shm-size=512m \
  -e TZ="$TZ_VALUE" \
  -e RDP_PORT="$RDP_PORT" \
  -v "$DATA":/opt/rdp \
  "$IMAGE"

# 8. проверки
sleep 8
docker ps --filter name=rdp-desktop --format '{{.Names}}  {{.Status}}'
docker logs --tail 5 rdp-desktop
docker exec rdp-desktop sh -c '[ -S /var/run/xrdp/sesman.socket ] && echo "sesman socket OK"'
ss -lntp | grep ":$RDP_PORT" || true
fail2ban-client status xrdp || true
nft list table inet rdp-vps
echo ">> RDP: <белый IP>:$RDP_PORT ; лог: $DATA/entrypoint.log"
