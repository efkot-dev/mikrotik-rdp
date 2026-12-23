#!/bin/bash
# mikrotik-rdp на Debian 13 VPS: host-network, nftables + fail2ban, данные в /srv/rdp
# RDP + noVNC (веб-доступ по токену). Запуск из консоли VPS под root
# (НЕ через "curl ... | bash" — нужен терминал):
#   curl -fsSLO https://raw.githubusercontent.com/efkot-dev/mikrotik-rdp/main/deploy/debian-vps.sh
#   bash debian-vps.sh
set -euo pipefail

IMAGE="${IMAGE:-ghcr.io/efkot-dev/mikrotik-rdp:latest}"
DATA="${DATA:-/srv/rdp}"
RDP_PORT="${RDP_PORT:-33489}"
NOVNC_PORT="${NOVNC_PORT:-6080}"
TZ_VALUE="${TZ:-Europe/Moscow}"
SWAP_SIZE="${SWAP_SIZE:-2G}"
# внешний адрес для ссылки noVNC; по умолчанию — исходящий IP машины (на VPS обычно публичный)
WEB_HOST="${WEB_HOST:-$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)}"

[ "$(id -u)" = 0 ] || { echo "нужен root"; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "образ только linux/amd64"; exit 1; }
case "$NOVNC_PORT" in ''|*[!0-9]*) echo "NOVNC_PORT должен быть числом"; exit 1 ;; esac
[ "$NOVNC_PORT" != "$RDP_PORT" ] || { echo "NOVNC_PORT не должен совпадать с RDP_PORT"; exit 1; }
echo ">> rdp=$RDP_PORT novnc=$NOVNC_PORT data=$DATA image=$IMAGE"

# 1. пакеты (docker-cli тянется рекомендацией docker.io — не урезать!)
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y docker.io nftables fail2ban ca-certificates

# 1.5 убрать контейнер ДО рестарта демона: иначе restart-policy воскресит
# его на время systemctl restart docker (бут A -> автостарт -> засев),
# а последующий rm -f убьёт wineboot на середине -> оборванный префикс.
if command -v docker >/dev/null 2>&1; then
  docker rm -f rdp-desktop >/dev/null 2>&1 || true
fi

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

# 4. данные и один пользователь (остальных владелец добавляет руками по README)
#    формат строки: login:password[:token][:FLAG=val FLAG=val ...]
#    токен сгенерит entrypoint при первом старте и допишет в строку;
#    session.d больше не используется — все флаги в строке users.conf
install -d -m 755 "$DATA"
NEW_LOGIN=""; NEW_PASS=""
if [ -f "$DATA/users.conf" ]; then
  echo ">> $DATA/users.conf уже есть — не трогаем. Правь вручную, затем: docker restart rdp-desktop"
else
  if [ ! -t 0 ]; then
    echo "!! Нужен интерактивный терминал (консоль VPS)."
    echo "   Скачай файл и запусти:  curl -fsSLO <raw-url>/debian-vps.sh && bash debian-vps.sh"
    echo "   Не запускай через 'curl ... | bash' — stdin занят пайпом."
    exit 1
  fi
  while :; do
    read -r -p "Логин RDP [A-Za-z0-9_-]: " NEW_LOGIN
    case "$NEW_LOGIN" in
      ''|*[!A-Za-z0-9_-]*) echo "  только латиница, цифры, _ и -"; continue ;;
      root) echo "  root нельзя"; continue ;;
    esac
    if getent passwd "$NEW_LOGIN" >/dev/null 2>&1; then
      echo "  имя занято в системе хоста — выбери другое"; continue
    fi
    break
  done
  read -r -s -p "Пароль (Enter = сгенерировать 16 символов): " NEW_PASS; echo
  if [ -z "$NEW_PASS" ]; then
    NEW_PASS=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-16)
    echo ">> сгенерирован пароль: $NEW_PASS"
  else
    case "$NEW_PASS" in *:*) echo "пароль не должен содержать ':'"; exit 1 ;; esac
    if [ "${#NEW_PASS}" -lt 12 ]; then
      echo "пароль короче 12 символов: порт открыт всему интернету, задай длиннее"; exit 1
    fi
    read -r -s -p "Повтори пароль: " PASS2; echo
    [ "$NEW_PASS" = "$PASS2" ] || { echo "пароли не совпали"; exit 1; }
  fi
  # лёгкая сессия для 2G RAM + автостарт без RDP-входа; Firefox — вручную из меню
  printf '%s:%s::START_FF=no START_TERMINAL=no WEB_AUTOSTART=yes\n' "$NEW_LOGIN" "$NEW_PASS" > "$DATA/users.conf"
  echo ">> создан $DATA/users.conf"
fi
chmod 600 "$DATA/users.conf"
touch "$DATA/entrypoint.log"   # без файла jail не стартует
if [ -d "$DATA/session.d" ]; then
  echo ">> NOTE: $DATA/session.d больше не читается — перенеси флаги в строки users.conf"
fi

# 4.5. wine-dotnet472-diff.tar.gz: локально или GitHub Releases (прямая ссылка).
#      Качаем на хосте; entrypoint лишь потребляет готовый файл и мягко
#      пропускает засев, если файла нет (ROS — как раньше, кладём руками).
WINE_DIFF="$DATA/wine-dotnet472-diff.tar.gz"
WINE_DIFF_URL="${WINE_DIFF_URL:-https://github.com/efkot-dev/mikrotik-rdp/releases/download/wine-diff/wine-dotnet472-diff.tar.gz}"
if [ -f "$WINE_DIFF" ]; then
  echo ">> wine-dotnet472-diff.tar.gz уже есть — не трогаем"
else
  echo ">> скачиваю $WINE_DIFF_URL"
  curl -fL --connect-timeout 15 --speed-time 30 --speed-limit 1024 \
       -o "$WINE_DIFF.part" "$WINE_DIFF_URL" \
    || { echo "!! скачивание оборвалось"; rm -f "$WINE_DIFF.part"; }
  if [ -f "$WINE_DIFF.part" ] && tar -tzf "$WINE_DIFF.part" >/dev/null 2>&1; then
    mv "$WINE_DIFF.part" "$WINE_DIFF"
    chmod 644 "$WINE_DIFF"
    echo ">> wine-dotnet472-diff.tar.gz готов ($(du -h "$WINE_DIFF" | cut -f1))"
  else
    echo "!! файла нет или он не валидный tar.gz — удаляю, засев будет пропущен"
    rm -f "$WINE_DIFF.part"
  fi
fi

# 5. nftables: rate-limit новых соединений к RDP и noVNC.
#    Своя таблица, policy accept — чужие правила и SSH не затрагиваются.
install -d /etc/nftables.d
cat > /etc/nftables.d/rdp.nft <<EOF
#!/usr/sbin/nft -f
# лимит новых подключений: 60/мин с одного IP (burst 20). Менять здесь.
table inet rdp-vps {}
delete table inet rdp-vps

table inet rdp-vps {
  chain input {
    type filter hook input priority 50; policy accept;
    tcp dport $RDP_PORT ct state new meter rdp_new { ip saddr limit rate over 60/minute burst 20 packets } counter drop
    tcp dport $RDP_PORT ct state new meter rdp_new6 { ip6 saddr limit rate over 60/minute burst 20 packets } counter drop
    tcp dport $NOVNC_PORT ct state new meter novnc_new { ip saddr limit rate over 60/minute burst 20 packets } counter drop
    tcp dport $NOVNC_PORT ct state new meter novnc_new6 { ip6 saddr limit rate over 60/minute burst 20 packets } counter drop
  }
}
EOF
nft -f /etc/nftables.d/rdp.nft
if [ -f /etc/nftables.conf ] && ! grep -q 'nftables.d' /etc/nftables.conf; then
  echo 'include "/etc/nftables.d/*.nft"' >> /etc/nftables.conf
fi
if systemctl is-enabled nftables >/dev/null 2>&1; then
  echo ">> nftables.service включён — rate-limit переживёт перезагрузку"
else
  echo "!! nftables.service не включён: rate-limit действует до перезагрузки."
  echo "   Проверь свой /etc/nftables.conf (обычно начинается с flush ruleset) и включи сервис сам."
fi

# 5.5. TZ хоста = TZ контейнера (иначе даты в логах уедут для fail2ban)
if command -v timedatectl >/dev/null 2>&1; then
  timedatectl set-timezone "$TZ_VALUE" || true
  echo ">> TZ хоста: $(cat /etc/timezone 2>/dev/null || readlink /etc/localtime 2>/dev/null)"
fi

# 6. fail2ban: AUTHFAIL из xrdp 0.10 (пишется в xrdp-sesman.log -> entrypoint.log)
cat > /etc/fail2ban/filter.d/xrdp.conf <<'EOF'
[Definition]
# xrdp >= 0.10: [2026-12-16T21:12:46.753+0300] [INFO ] AUTHFAIL: user=<login> ip=<ip> time=<ms>
failregex = ^.*AUTHFAIL: user=\S* ip=(?:::ffff:)?<HOST>(?::\d+)? time=\d+
ignoreregex = AUTHFAIL: user=\S* ip=unknown
datepattern = ^\[%%Y-%%m-%%dT%%H:%%M:%%S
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
ignoreip  = 127.0.0.1/8 ::1
banaction = nftables-multiport[blocktype=drop]
EOF

# 6.1. noVNC: неверный/отсутствующий токен. websockify пишет строки вида
#      <ip> - - [21/Dec/2026 12:00:00] Token '<tok>' not found
#      после первой попытки с неверным токеном проверь: fail2ban-regex <лог> <фильтр>
cat > /etc/fail2ban/filter.d/novnc.conf <<'EOF'
[Definition]
failregex = ^<HOST> - - \[.*\] Token '.*' not found.*$
            ^<HOST> - - \[.*\] Token not present.*$
ignoreregex =
EOF
cat > /etc/fail2ban/jail.d/novnc.local <<EOF
[novnc]
enabled   = true
port      = $NOVNC_PORT
protocol  = tcp
filter    = novnc
logpath   = $DATA/entrypoint.log
backend   = polling
maxretry  = 5
findtime  = 10m
bantime   = 1h
ignoreip  = 127.0.0.1/8 ::1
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
  -e NOVNC_PORT="$NOVNC_PORT" \
  -e WEB_HOST="$WEB_HOST" \
  -v "$DATA":/opt/rdp \
  "$IMAGE"

# 8. проверки
sleep 8
docker ps --filter name=rdp-desktop --format '{{.Names}}  {{.Status}}'
docker logs --tail 5 rdp-desktop
docker exec rdp-desktop sh -c '[ -S /var/run/xrdp/sesman.socket ] && echo "sesman socket OK"' || true
ss -lntp | grep ":$RDP_PORT" || true
ss -lntp | grep ":$NOVNC_PORT" || true
fail2ban-client status || true
fail2ban-client status xrdp || true
fail2ban-client status novnc || true
nft list table inet rdp-vps || true

echo
echo "=================== ИТОГО ==================="
echo "RDP:     <белый IP>:$RDP_PORT   (host-network, TLS self-signed)"
echo "Web:     https://${WEB_HOST:-<белый IP>}:$NOVNC_PORT/vnc.html?path=websockify?token=<токен>"
echo "Токен:   grep '^WEB ' $DATA/entrypoint.log   (или 3-е поле строки в users.conf)"
echo "Браузер: Scaling Mode = Local Scaling — впишет картинку в окно без полос"
if [ -n "$NEW_LOGIN" ]; then
  echo "Логин:   $NEW_LOGIN"
  echo "Пароль:  $NEW_PASS"
else
  echo "Учётки:  $DATA/users.conf (без изменений)"
fi
echo "Данные:  $DATA"
echo "Лог:     $DATA/entrypoint.log"
echo "Rate:    /etc/nftables.d/rdp.nft — 60/minute burst 20 (rdp+novnc), применить: nft -f <файл>"
echo "Баны:    fail2ban-client status xrdp / novnc"
echo "Разбан:  fail2ban-client set <xrdp|novnc> unbanip <IP>"
echo "Формат:  login:password[:token][:FLAG=val ...]"
echo "  флаги: START_FF START_TERMINAL START_PANEL WEB_AUTOSTART WINE_SEED (yes/no),"
echo "         KB_LAYOUT KB_OPTION WEB_GEOMETRY (WxH)"
echo "Ещё пользователи: строки в $DATA/users.conf, затем docker restart rdp-desktop"
echo "============================================="
