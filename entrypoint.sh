#!/bin/sh
set -e
USERS_CONF=/opt/rdp/users.conf
VERSION_FILE=/etc/rdp-version

VER=unknown
if [ -f "$VERSION_FILE" ]; then VER=$(cat "$VERSION_FILE"); fi
echo "rdp-desktop version: $VER"
if [ ! -f "$USERS_CONF" ]; then echo "FATAL: $USERS_CONF not found - check mount/volume" >&2; exit 1; fi

# лог в файл на mount, ротация при старте, stdout тихий
# 600: в логе web-токены, чужим юзерам контейнера читать нельзя
LOGD=/opt/rdp
EP_LOG="$LOGD/entrypoint.log"
mkdir -p "$LOGD" 2>/dev/null || true
if [ -f "$EP_LOG" ]; then
  tail -n 5000 "$EP_LOG" > "$EP_LOG.tmp" 2>/dev/null && mv "$EP_LOG.tmp" "$EP_LOG"
fi
touch "$EP_LOG"
chmod 600 "$EP_LOG"
exec >>"$EP_LOG" 2>&1

# TZ файлом: env может не дойти до сессии xrdp, а /etc/localtime видят все
TZ="${TZ:-UTC}"
if [ -f "/usr/share/zoneinfo/$TZ" ]; then
  rm -f /etc/localtime
  cp "/usr/share/zoneinfo/$TZ" /etc/localtime
  echo "$TZ" > /etc/timezone
fi
echo "=== start $(date '+%F %T %Z') version $VER ==="

# порты и web-доступ
RDP_PORT="${RDP_PORT:-3389}"
case "$RDP_PORT" in ''|*[!0-9]*) echo "WARN: bad RDP_PORT, fallback 3389"; RDP_PORT=3389 ;; esac
NOVNC_PORT="${NOVNC_PORT:-6080}"
case "$NOVNC_PORT" in ''|*[!0-9]*) echo "WARN: bad NOVNC_PORT, fallback 6080"; NOVNC_PORT=6080 ;; esac
WEB_ENABLE="${WEB_ENABLE:-yes}"
case "$WEB_ENABLE" in yes|no) ;; *) WEB_ENABLE=yes ;; esac
if [ "$WEB_ENABLE" = yes ] && [ "$NOVNC_PORT" = "$RDP_PORT" ]; then
  echo "WARN: NOVNC_PORT == RDP_PORT, web disabled"
  WEB_ENABLE=no
fi

sed -i '1s/^\xEF\xBB\xBF//; s/\r$//' "$USERS_CONF"
chmod 600 "$USERS_CONF"

mkdir -p /opt/rdp/profiles /opt/rdp/wine /opt/rdp/logs
chmod 755 /opt/rdp          # mount-корень должен быть проходимым
chmod 711 /opt/rdp/profiles # 711 = проход без листинга имён

# web: токен->порт статические, привязка к юзеру по индексу строки (не к дисплею!)
# x11vnc слушает 127.0.0.1:5900+IDX, websockify маршрутизирует по токену
TOKFILE=/etc/websockify/tokens
if [ "$WEB_ENABLE" = yes ]; then
  mkdir -p /etc/rdp-web /etc/websockify
  chmod 755 /etc/rdp-web
  chmod 700 /etc/websockify
  : > "$TOKFILE"
  chmod 600 "$TOKFILE"
  rm -f /etc/rdp-web/*.port
fi

CREATED=0
IDX=0
NEWCONF="$USERS_CONF.new"
: > "$NEWCONF"
chmod 600 "$NEWCONF"
while IFS= read -r line || [ -n "$line" ]; do
  login=${line%%:*}
  case "$login" in ''|\#*|*[!A-Za-z0-9_-]*) printf '%s\n' "$line" >> "$NEWCONF"; continue ;; esac
  rest=${line#*:}
  pass=${rest%%:*}
  if [ -z "$pass" ]; then
    echo "WARN: empty pass for $login" >&2
    printf '%s\n' "$line" >> "$NEWCONF"
    continue
  fi
  token=${rest#*:}
  [ "$token" = "$rest" ] && token=""
  token=${token%%:*}

  if [ "$WEB_ENABLE" = yes ]; then
    case "$token" in
      *[!A-Za-z0-9_-]*) echo "WARN: bad token for $login, regenerated"; token="" ;;
    esac
    if [ -n "$token" ] && [ "${#token}" -lt 16 ]; then
      echo "WARN: short token for $login, regenerated"; token=""
    fi
    if [ -n "$token" ] && grep -q "^$token:" "$TOKFILE"; then
      echo "WARN: duplicate token for $login, regenerated"; token=""
    fi
    [ -n "$token" ] || token=$(openssl rand -hex 24)
    VPORT=$((5900+IDX))
    # формат TokenFile: "token: host:port" (пробел после двоеточия обязателен)
    printf '%s: 127.0.0.1:%s\n' "$token" "$VPORT" >> "$TOKFILE"
    printf '%s\n' "$VPORT" > "/etc/rdp-web/$login.port"
    printf '%s:%s:%s\n' "$login" "$pass" "$token" >> "$NEWCONF"
  else
    printf '%s\n' "$line" >> "$NEWCONF"
  fi

  id "$login" >/dev/null 2>&1 || adduser -D -h "/home/$login" -s /bin/sh "$login"
  echo "$login:$pass" | chpasswd

  # home: гарантируем владельца и права
  mkdir -p "/home/$login"
  chown "$login:$login" "/home/$login"
  chmod 700 "/home/$login"

  # профиль на mount: владелец + права
  mkdir -p "/opt/rdp/profiles/$login"
  chown "$login:$login" "/opt/rdp/profiles/$login"
  chmod 700 "/opt/rdp/profiles/$login"

  # symlink .ffprof -> mount (форсим, чистим только реальный каталог)
  if [ -d "/home/$login/.ffprof" ] && [ ! -L "/home/$login/.ffprof" ]; then
    rm -rf "/home/$login/.ffprof"
  fi
  ln -sfn "/opt/rdp/profiles/$login" "/home/$login/.ffprof"

  # wine: каталог префикса на mount; содержимое засеет сессия из tar
  mkdir -p "/opt/rdp/wine/$login"
  chown "$login:$login" "/opt/rdp/wine/$login"
  chmod 700 "/opt/rdp/wine/$login"

  # лог сессии (x11vnc) на mount, владелец юзер
  mkdir -p "/opt/rdp/logs/$login"
  chown "$login:$login" "/opt/rdp/logs/$login"
  chmod 700 "/opt/rdp/logs/$login"

  CREATED=$((CREATED+1))
  IDX=$((IDX+1))
done < "$USERS_CONF"

if [ "$CREATED" -eq 0 ]; then
  echo "FATAL: no valid users in $USERS_CONF" >&2
  rm -f "$NEWCONF"
  exit 1
fi
# дописанные токены сохраняются в users.conf (ссылка стабильна между repull)
if [ "$WEB_ENABLE" = yes ]; then mv "$NEWCONF" "$USERS_CONF"; else rm -f "$NEWCONF"; fi

mkdir -p /run/dbus /var/run/xrdp /tmp/.X11-unix /etc/xrdp
chmod 1777 /tmp/.X11-unix
rm -f /run/dbus/dbus.pid /var/run/xrdp-sesman.pid /var/run/xrdp.pid /var/run/xrdp/*.pid /tmp/.X*-lock
rm -f /tmp/.X11-unix/X*
pkill -9 xrdp-sesman 2>/dev/null || true
pkill -9 xrdp 2>/dev/null || true
pkill -9 x11vnc 2>/dev/null || true
pkill -9 -f websockify 2>/dev/null || true

# порт: ТОЛЬКО секция [Globals]; port=-1 в [Xorg]/[Xvnc] трогать нельзя
sed -i "/^\[Globals\]/,/^\[/ s/^port=.*/port=$RDP_PORT/" /etc/xrdp/xrdp.ini
echo "xrdp listen port: $RDP_PORT"

# xrdp.ini: оптимизация + TLS
sed -i 's/^max_bpp=.*/max_bpp=16/' /etc/xrdp/xrdp.ini
grep -q '^tcp_nodelay' /etc/xrdp/xrdp.ini || echo 'tcp_nodelay=true' >> /etc/xrdp/xrdp.ini

# TLS на mount: переживает repull, один серт для xrdp и websockify
mkdir -p /opt/rdp/tls
if [ ! -f /opt/rdp/tls/cert.pem ] || [ ! -f /opt/rdp/tls/key.pem ]; then
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout /opt/rdp/tls/key.pem -out /opt/rdp/tls/cert.pem \
    -days 3650 -subj "/CN=mikrotik-rdp" 2>/dev/null
fi
chmod 644 /opt/rdp/tls/cert.pem
chmod 600 /opt/rdp/tls/key.pem
sed -i 's/^security_layer=.*/security_layer=tls/' /etc/xrdp/xrdp.ini
sed -i 's/^certificate=.*/certificate=\/opt\/rdp\/tls\/cert.pem/' /etc/xrdp/xrdp.ini
sed -i 's/^key_file=.*/key_file=\/opt\/rdp\/tls\/key.pem/' /etc/xrdp/xrdp.ini
grep -q '^ssl_protocols' /etc/xrdp/xrdp.ini || echo 'ssl_protocols=TLSv1.2,TLSv1.3' >> /etc/xrdp/xrdp.ini

# каналы: в 0.10 управляет секция [Channels], ключа AllowChannels нет.
# drdynvc оставляем true — иначе ломается dynamic resize/GFX.
sed -i \
  -e '/^\[Channels\]/,/^\[/ s/^rdpdr=.*/rdpdr=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^rail=.*/rail=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^xrdpvr=.*/xrdpvr=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^rdpsnd=.*/rdpsnd=true/' \
  -e '/^\[Channels\]/,/^\[/ s/^cliprdr=.*/cliprdr=true/' \
  /etc/xrdp/xrdp.ini

# AUTHFAIL для fail2ban пишется на INFO — не даём понизить уровень
sed -i '/^\[Logging\]/,/^\[/ s/^LogLevel=.*/LogLevel=INFO/' /etc/xrdp/sesman.ini

cat > /usr/local/bin/myff <<'FFEOF'
#!/bin/sh
H=$(awk -F: -v u="$(id -un)" '$1==u{print $6}' /etc/passwd)
if pgrep -u "$(id -un)" -x firefox-esr >/dev/null; then
  if [ $# -gt 0 ]; then
    firefox-esr -profile "$H/.ffprof" -new-tab "$@" >/dev/null 2>&1 &
  fi
  exit 0
fi
firefox-esr -profile "$H/.ffprof" "$@" &
FFEOF
chmod +x /usr/local/bin/myff

cat > /usr/local/bin/mywb <<'WBEOF'
#!/bin/sh
WP="${WINEPREFIX:-/opt/rdp/wine/$(id -un)}"
exec wine "$WP/drive_c/ProgramData/winbox.exe" "$@"
WBEOF
chmod +x /usr/local/bin/mywb

cat > /usr/local/bin/mymr <<'MREOF'
#!/bin/sh
WP="${WINEPREFIX:-/opt/rdp/wine/$(id -un)}"
exec wine "$WP/drive_c/ProgramData/MikroREMOTE/MikroREMOTE.exe" "$@"
MREOF
chmod +x /usr/local/bin/mymr

cat > /usr/local/bin/mydude <<'dudeEOF'
#!/bin/sh
WP="${WINEPREFIX:-/opt/rdp/wine/$(id -un)}"
exec wine "$WP/drive_c/ProgramData/Dude/dude.exe" "$@"
dudeEOF
chmod +x /usr/local/bin/mydude

cat > /usr/local/bin/myHeidi <<'HeidiEOF'
#!/bin/sh
WP="${WINEPREFIX:-/opt/rdp/wine/$(id -un)}"
exec wine "$WP/drive_c/ProgramData/HeidiSQL/heidisql.exe" "$@"
HeidiEOF
chmod +x /usr/local/bin/myHeidi

cat > /etc/xdg/openbox/menu.xml <<'MENUEOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
<menu id="root-menu" label="Menu">
  <item label="Firefox"><action name="Execute"><command>myff</command></action></item>
  <item label="Terminal"><action name="Execute"><command>lxterminal</command></action></item>
  <item label="MikroREMOTE"><action name="Execute"><command>mymr</command></action></item>
  <item label="Dude"><action name="Execute"><command>mydude</command></action></item>
  <item label="Geany (Блокнот)"><action name="Execute"><command>geany</command></action></item>
  <item label="WinBox"><action name="Execute"><command>mywb</command></action></item>
  <item label="HeidiSQL"><action name="Execute"><command>myHeidi</command></action></item>
  <item label="Files"><action name="Execute"><command>pcmanfm</command></action></item>
  <item label="Midnight Commander"><action name="Execute"><command>lxterminal -e mc</command></action></item>
  <item label="Завершить сессию"><action name="Exit"/></item>
</menu>
</openbox_menu>
MENUEOF

cat > /etc/xdg/mimeapps.list <<'MIMEEOF'
[Default Applications]
x-scheme-handler/http=firefox-esr.desktop
x-scheme-handler/https=firefox-esr.desktop
inode/directory=pcmanfm.desktop
text/plain=geany.desktop
text/x-log=geany.desktop
text/x-ini=geany.desktop
application/x-ini=geany.desktop
text/x-conf=geany.desktop
application/x-conf=geany.desktop
text/x-config=geany.desktop
application/x-config=geany.desktop
application/x-desktop=geany.desktop
application/zip=xarchiver.desktop
application/x-7z-compressed=xarchiver.desktop
application/x-rar=xarchiver.desktop
application/vnd.rar=xarchiver.desktop
application/x-tar=xarchiver.desktop
application/gzip=xarchiver.desktop
application/x-bzip2=xarchiver.desktop
application/x-xz=xarchiver.desktop

[Added Associations]
application/octet-stream=geany.desktop;
text/plain=geany.desktop;
text/x-log=geany.desktop;
text/x-ini=geany.desktop;
application/x-ini=geany.desktop;
application/zip=xarchiver.desktop;
application/x-7z-compressed=xarchiver.desktop;
MIMEEOF

cat > /opt/rdp/wine-seed.sh <<'RDP_SEED_EOF'
#!/bin/sh
# засев wine-префикса: дефолт wineboot --init + дельта .NET 4.7.2
# маркер успеха: $WINEPREFIX/.rdp-dotnet472

wine_seed() {
  U="$(id -un)"
  WINEPREFIX="/opt/rdp/wine/$U"
  export WINEPREFIX

  MARK="$WINEPREFIX/.rdp-dotnet472"
  FAIL="$WINEPREFIX/.rdp-dotnet472.fail"
  DIFF="/opt/rdp/wine-dotnet472-diff.tar.gz"
  LOG="$WINEPREFIX/wine-seed-$U.log"

  [ -f "$MARK" ] && return 0
  rm -f "$FAIL"

  (
    echo "$(date '+%F %T') seed start user=$U"

    wineserver -k >/dev/null 2>&1 || true
    timeout 60 wineserver -w >/dev/null 2>&1 || true

    if [ -f "$DIFF" ]; then
      echo "$(date '+%F %T') wineboot --init"
      env WINEDEBUG=-all \
          WINEDLLOVERRIDES="mscoree=d,mshtml=d,winemenubuilder.exe=d" \
          wineboot --init || exit 1

      echo "$(date '+%F %T') wineserver -w"
      timeout 300 wineserver -w || exit 1

      [ -f "$WINEPREFIX/system.reg" ] || exit 1

      echo "$(date '+%F %T') unpack diff"
      tar -xzf "$DIFF" -C "$WINEPREFIX" || exit 1

    else
      echo "$(date '+%F %T') no seed archive"
      exit 1
    fi

    touch "$MARK" || exit 1
    echo "$(date '+%F %T') seed ok"
  ) >>"$LOG" 2>&1

  rc=$?
  if [ "$rc" -ne 0 ]; then
    touch "$FAIL" 2>/dev/null || true
    echo "$(date '+%F %T') seed failed rc=$rc" >>"$LOG" 2>&1 || true
    return "$rc"
  fi
  return 0
}
RDP_SEED_EOF
chmod 755 /opt/rdp/wine-seed.sh

cat > /etc/xrdp/startwm.sh <<'WMEOF'
#!/bin/sh
U=$(id -un)
. /opt/rdp/wine-seed.sh
wine_seed
export WINEPREFIX="/opt/rdp/wine/$U"

export XDG_RUNTIME_DIR=/tmp/runtime-$U
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
rm -f "$XDG_RUNTIME_DIR/bus"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
dbus-daemon --session --address="$DBUS_SESSION_BUS_ADDRESS" --nofork >/dev/null 2>&1 &
export MOZ_DISABLE_CONTENT_SANDBOX=1
export BROWSER=myff

START_FF=yes; START_TERMINAL=yes; START_PANEL=yes
KB_LAYOUT="us,ru"; KB_OPTION="grp:alt_shift_toggle"
[ -f "/opt/rdp/session.d/$U.conf" ] && . "/opt/rdp/session.d/$U.conf"

PROF="$HOME/.ffprof"
mkdir -p "$PROF"
cat > "$PROF/user.js" <<'EOF'
user_pref("dom.ipc.processCount", 1);
user_pref("browser.sessionstore.interval", 60000);
user_pref("browser.sessionstore.max_tabs_undo", 0);
user_pref("browser.newtab.preload", false);
user_pref("browser.tabs.unloadOnMemoryLow", true);
user_pref("extensions.pocket.enabled", false);
user_pref("toolkit.telemetry.enabled", false);
user_pref("browser.cache.disk.enable", true);
user_pref("browser.cache.disk.capacity", 262144);
user_pref("browser.cache.memory.capacity", 32768);
user_pref("browser.shell.checkDefaultBrowser", false);
EOF

if [ ! -f "$HOME/.xbindkeysrc" ]; then cat > "$HOME/.xbindkeysrc" <<'KBEOF'
"myff"
  control+alt + f
"lxterminal"
  control+alt + t
KBEOF
fi

openbox-session &
WMPID=$!
if [ "$START_PANEL" = yes ]; then tint2 & fi
if [ "$START_TERMINAL" = yes ]; then lxterminal --geometry=100x30 & fi
xbindkeys &
setxkbmap -layout "$KB_LAYOUT" -option "$KB_OPTION"

# noVNC: зеркало этой же сессии. Порт фиксирован за юзером (не за дисплеем),
# только localhost, без RFB-пароля — аутентификация токеном на websockify.
# Умирает вместе с X-сессией. Второй дисплей того же юзера — порт занят, skip.
if [ -f "/etc/rdp-web/$U.port" ]; then
  VPORT=$(cat "/etc/rdp-web/$U.port")
  if netstat -ltn 2>/dev/null | grep -q ":$VPORT "; then
    echo "x11vnc: port $VPORT busy, web mirror skipped" >&2
  else
    x11vnc -display "$DISPLAY" -localhost -nopw -rfbport "$VPORT" \
      -forever -shared -noxdamage -xkb -quiet \
      -o "/opt/rdp/logs/$U/x11vnc.log" &
  fi
fi

sleep 1
if [ "$START_FF" = yes ]; then myff; fi
wait $WMPID
WMEOF
chmod +x /etc/xrdp/startwm.sh

cleanup() {
  pkill -TERM xrdp-sesman 2>/dev/null || true
  pkill -TERM -f websockify 2>/dev/null || true
  pkill -TERM x11vnc 2>/dev/null || true
  pkill -TERM dbus-daemon 2>/dev/null || true
  wait
}
trap cleanup TERM INT

dbus-daemon --system --fork || true
/usr/sbin/xrdp-sesman --nodaemon >/var/log/sesman.log 2>&1 &

for i in $(seq 1 30); do
  [ -S /var/run/xrdp/sesman.socket ] && break
  sleep 0.5
done

if [ ! -S /var/run/xrdp/sesman.socket ]; then
  echo "sesman failed to start:" >&2
  cat /var/log/sesman.log >&2
  exit 1
fi

if [ "$WEB_ENABLE" = yes ]; then
  # один websockify от root: TLS + noVNC static + маршрутизация по токенам
  PYTHONUNBUFFERED=1 websockify \
    --web /usr/share/novnc \
    --cert /opt/rdp/tls/cert.pem --key /opt/rdp/tls/key.pem \
    --token-plugin TokenFile --token-source "$TOKFILE" \
    --heartbeat 30 \
    "$NOVNC_PORT" &
  echo "noVNC listen port: $NOVNC_PORT (TLS, token auth)"

  # ссылки для root: HOST заменить на внешний IP/DDNS (или задать WEB_HOST)
  WHOST="${WEB_HOST:-HOST}"
  while IFS=':' read -r login pass token rest; do
    case "$login" in ''|\#*|*[!A-Za-z0-9_-]*) continue ;; esac
    [ -n "$pass" ] || continue
    [ -n "$token" ] || continue
    echo "WEB login=$login url=https://$WHOST:$NOVNC_PORT/vnc.html?path=websockify?token=$token"
  done < "$USERS_CONF"

  # автостарт сессии без RDP: sesrun создаёт сессию через sesman,
  # последующий RDP-вход reconnect'ится в тот же дисплей (Policy=Default, bpp=16)
  if command -v xrdp-sesrun >/dev/null 2>&1; then
    while IFS=':' read -r login pass token rest; do
      case "$login" in ''|\#*|*[!A-Za-z0-9_-]*) continue ;; esac
      [ -n "$pass" ] || continue
      grep -qs '^[[:space:]]*WEB_AUTOSTART=yes' "/opt/rdp/session.d/$login.conf" || continue
      echo "WEB autostart session: $login"
      printf '%s\n' "$pass" | xrdp-sesrun -F 0 -g 1280x800 -b 16 -t Xorg "$login" \
        || echo "WARN: sesrun failed for $login"
    done < "$USERS_CONF"
  fi
fi

tail -n 0 -F /var/log/xrdp.log /var/log/xrdp-sesman.log /var/log/sesman.log 2>/dev/null &

exec /usr/sbin/xrdp --nodaemon
