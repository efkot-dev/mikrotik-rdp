#!/bin/sh
set -e
USERS_CONF=/opt/rdp/users.conf
VERSION_FILE=/etc/rdp-version

VER=unknown
if [ -f "$VERSION_FILE" ]; then VER=$(cat "$VERSION_FILE"); fi
echo "rdp-desktop version: $VER"
if [ ! -f "$USERS_CONF" ]; then echo "FATAL: $USERS_CONF not found - check mount/volume" >&2; exit 1; fi

# лог в файл на mount, ротация при старте, stdout тихий
LOGD=/opt/rdp
EP_LOG="$LOGD/entrypoint.log"
mkdir -p "$LOGD" 2>/dev/null || true
if [ -f "$EP_LOG" ]; then
  tail -n 5000 "$EP_LOG" > "$EP_LOG.tmp" 2>/dev/null && mv "$EP_LOG.tmp" "$EP_LOG"
fi
exec >>"$EP_LOG" 2>&1
echo "=== start $(date '+%F %T') version $VER ==="

sed -i '1s/^\xEF\xBB\xBF//; s/\r$//' "$USERS_CONF"
chmod 600 "$USERS_CONF"

mkdir -p /opt/rdp/profiles
chmod 755 /opt/rdp          # mount-корень должен быть проходимым
chmod 711 /opt/rdp/profiles # 711 = проход без листинга имён

mkdir -p /opt/rdp/wine
CREATED=0
while IFS=':' read -r login pass rest; do
  case "$login" in ''|\#*|*[!A-Za-z0-9_-]*) continue ;; esac
  [ -z "$pass" ] && { echo "WARN: empty pass for $login" >&2; continue; }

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

  CREATED=$((CREATED+1))
done < "$USERS_CONF"

if [ "$CREATED" -eq 0 ]; then
  echo "FATAL: no valid users in $USERS_CONF" >&2
  exit 1
fi

mkdir -p /run/dbus /var/run/xrdp /tmp/.X11-unix /etc/xrdp
chmod 1777 /tmp/.X11-unix
rm -f /run/dbus/dbus.pid /var/run/xrdp-sesman.pid /var/run/xrdp.pid /var/run/xrdp/*.pid /tmp/.X*-lock
rm -f /tmp/.X11-unix/X*
pkill -9 xrdp-sesman 2>/dev/null || true
pkill -9 xrdp 2>/dev/null || true

# порт: ТОЛЬКО секция [Globals]; port=-1 в [Xorg]/[Xvnc] трогать нельзя
RDP_PORT="${RDP_PORT:-3389}"
case "$RDP_PORT" in ''|*[!0-9]*) echo "WARN: bad RDP_PORT, fallback 3389"; RDP_PORT=3389 ;; esac
sed -i "/^\[Globals\]/,/^\[/ s/^port=.*/port=$RDP_PORT/" /etc/xrdp/xrdp.ini
echo "xrdp listen port: $RDP_PORT"

# xrdp.ini: оптимизация + TLS
sed -i 's/^max_bpp=.*/max_bpp=16/' /etc/xrdp/xrdp.ini
grep -q '^tcp_nodelay' /etc/xrdp/xrdp.ini || echo 'tcp_nodelay=true' >> /etc/xrdp/xrdp.ini

if [ ! -f /etc/xrdp/cert.pem ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -keyout /etc/xrdp/key.pem -out /etc/xrdp/cert.pem -days 3650 -subj "/CN=mikrotik-rdp" 2>/dev/null
fi
sed -i 's/^security_layer=.*/security_layer=tls/' /etc/xrdp/xrdp.ini
sed -i 's/^certificate=.*/certificate=\/etc\/xrdp\/cert.pem/' /etc/xrdp/xrdp.ini
sed -i 's/^key_file=.*/key_file=\/etc\/xrdp\/key.pem/' /etc/xrdp/xrdp.ini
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

cat > /etc/xdg/openbox/menu.xml <<'MENUEOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu xmlns="http://openbox.org/3.4/menu">
<menu id="root-menu" label="Menu">
  <item label="Firefox"><action name="Execute"><command>myff</command></action></item>
  <item label="Terminal"><action name="Execute"><command>lxterminal</command></action></item>
  <item label="MikroREMOTE"><action name="Execute"><command>wine /opt/rdp/Soft/MikroREMOTE/MikroREMOTE.exe</command></action></item>
  <item label="Dude"><action name="Execute"><command>wine /opt/rdp/Soft/Dude/dude.exe</command></action></item>
  <item label="Geany (Блокнот)"><action name="Execute"><command>geany</command></action></item>
  <item label="WinBox"><action name="Execute"><command>mywb</command></action></item>
  <item label="HeidiSQL"><action name="Execute"><command>wine /opt/rdp/Soft/HeidiSQL/heidisql.exe</command></action></item>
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
sleep 1
if [ "$START_FF" = yes ]; then myff; fi
wait $WMPID
WMEOF
chmod +x /etc/xrdp/startwm.sh

cleanup() {
  pkill -TERM xrdp-sesman 2>/dev/null || true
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

tail -n 0 -F /var/log/xrdp.log /var/log/sesman.log 2>/dev/null &

exec /usr/sbin/xrdp --nodaemon
