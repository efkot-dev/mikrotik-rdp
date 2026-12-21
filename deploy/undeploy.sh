#!/bin/bash
# Откат развёртывания mikrotik-rdp на Debian 13.
# Запуск под root. Игнорирует ошибки, идемпотентен.
set -u
DATA="${DATA:-/srv/rdp}"
[ "$(id -u)" = 0 ] || { echo "нужен root"; exit 1; }

# 1. контейнер и образ
if docker ps -a --format '{{.Names}}' | grep -qx rdp-desktop; then
  docker stop rdp-desktop >/dev/null 2>&1 || true
  docker rm -f rdp-desktop >/dev/null 2>&1 || true
fi
IMAGE="${IMAGE:-ghcr.io/efkot-dev/mikrotik-rdp:latest}"
docker rmi "$IMAGE" >/dev/null 2>&1 || true
docker system prune -f >/dev/null 2>&1 || true
echo ">> контейнер/образ удалены"

# 2. данные
if [ -d "$DATA" ]; then
  rm -rf "$DATA"
  echo ">> $DATA удалён"
fi

# 3. firewall (rate-limit rdp+novnc — одна таблица)
if [ -f /etc/nftables.d/rdp.nft ]; then
  nft delete table inet rdp-vps >/dev/null 2>&1 || true
  rm -f /etc/nftables.d/rdp.nft
fi
if [ -f /etc/nftables.conf ] && grep -q 'nftables.d' /etc/nftables.conf; then
  sed -i '\|include "/etc/nftables.d/\*\.nft"|d' /etc/nftables.conf
fi
# перечитать, если сервис активен
systemctl is-active --quiet nftables && nft -f /etc/nftables.conf 2>/dev/null || true
echo ">> rate-limit и include убраны"

# 4. fail2ban jail/filter (xrdp + novnc)
CHANGED=0
for f in /etc/fail2ban/filter.d/xrdp.conf /etc/fail2ban/jail.d/xrdp.local \
         /etc/fail2ban/filter.d/novnc.conf /etc/fail2ban/jail.d/novnc.local; do
  if [ -f "$f" ]; then rm -f "$f"; CHANGED=1; fi
done
if [ "$CHANGED" = 1 ] && systemctl is-active --quiet fail2ban; then
  fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban >/dev/null 2>&1 || true
fi
echo ">> filter/jail xrdp и novnc убраны"

# 5. финал
echo
echo "Системные пакеты/docker/nftables/fail2ban, swap и daemon.json НЕ удалены."
echo "Для полной зачистки: apt purge docker.io nftables fail2ban && apt autoremove"
echo "Повторный запуск: bash deploy/debian-vps.sh"
