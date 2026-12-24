#!/bin/sh
set -e
USERS_CONF=/opt/rdp/users.conf
VERSION_FILE=/etc/rdp-version

VER=unknown
if [ -f "$VERSION_FILE" ]; then VER=$(cat "$VERSION_FILE"); fi
echo "rdp-desktop version: $VER"
if [ ! -f "$USERS_CONF" ]; then echo "FATAL: $USERS_CONF not found - check mount/volume" >&2; exit 1; fi

# лог в файл на mount, ротация при старте, stdout тихий
# 600: в логе веб-токены, юзерам контейнера читать нельзя
LOGD=/opt/rdp
EP_LOG="$LOGD/entrypoint.log"
mkdir -p "$LOGD" 2>/dev/null || true
if [ -f "$EP_LOG" ]; then
  tail -n 5000 "$EP_LOG" > "$EP_LOG.tmp" 2>/dev/null && mv "$EP_LOG.tmp" "$EP_LOG"
fi
touch "$EP_LOG"
chmod 600 "$EP_LOG"
exec >>"$EP_LOG" 2>&1
#ts() { echo "[$(date '+%F %T')] $*"; }

# TZ файлом: переменная окружения может не дойти до сессии, /etc/localtime видят все
TZ="${TZ:-UTC}"
if [ -f "/usr/share/zoneinfo/$TZ" ]; then
  rm -f /etc/localtime
  cp "/usr/share/zoneinfo/$TZ" /etc/localtime
  echo "$TZ" > /etc/timezone
fi
echo "=== start $(date '+%F %T %Z') version $VER ==="

export LANG="${LANG:-ru_RU.UTF-8}"
export LC_ALL="${LC_ALL:-ru_RU.UTF-8}"

# ---- порты и веб-доступ ----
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

mkdir -p /opt/rdp/profiles /opt/rdp/wine
chmod 755 /opt/rdp          # mount-корень должен быть проходимым
chmod 711 /opt/rdp/profiles # проход без листинга имён

# ---- разбор строки: логин/пароль/токен/флаги ----
# флаги — остаток строки после третьего двоеточия (внутри значений двоеточия допустимы)
parse_user_line() {
  g_login=""; g_pass=""; g_token=""; g_flags=""
  pline="$1"
  g_login=${pline%%:*}
  pret=${pline#*:}
  g_pass=${pret%%:*}
  pret2=${pret#*:}
  if [ "$pret2" != "$pret" ]; then
    g_token=${pret2%%:*}
    pret3=${pret2#*:}
    if [ "$pret3" != "$pret2" ]; then g_flags="$pret3"; fi
  fi
  parse_flags "$g_flags"
}

# белый список флагов; неизвестные/битые — в WARN и мимо
parse_flags() {
  f_START_FF=""; f_START_TERMINAL=""; f_START_PANEL=""; f_WEB_AUTOSTART=""; f_WINE_SEED=""
  f_KB_LAYOUT=""; f_KB_OPTION=""; f_WEB_GEOMETRY=""
  for kv in $1; do
    k=${kv%%=*}
    v=${kv#*=}
    case "$k" in
      START_FF|START_TERMINAL|START_PANEL|WEB_AUTOSTART|WINE_SEED)
        case "$v" in yes|no) eval "f_$k=\$v" ;; *) echo "WARN: bad $k=$v (need yes/no)" ;; esac ;;
      KB_LAYOUT)
        case "$v" in *[!a-zA-Z0-9,_-]*) echo "WARN: bad KB_LAYOUT=$v" ;; *) f_KB_LAYOUT="$v" ;; esac ;;
      KB_OPTION)
        case "$v" in *[!a-zA-Z0-9:_,-]*) echo "WARN: bad KB_OPTION=$v" ;; *) f_KB_OPTION="$v" ;; esac ;;
      WEB_GEOMETRY)
        case "$v" in [0-9]*x[0-9]*) f_WEB_GEOMETRY="$v" ;; *) echo "WARN: bad WEB_GEOMETRY=$v" ;; esac ;;
      *) echo "WARN: unknown flag $k" ;;
    esac
  done
}

TOKFILE=/etc/websockify/tokens
mkdir -p /etc/rdp-conf
chmod 755 /etc/rdp-conf
if [ "$WEB_ENABLE" = yes ]; then
  mkdir -p /etc/websockify
  chmod 700 /etc/websockify
  : > "$TOKFILE"; chmod 600 "$TOKFILE"
fi

CREATED=0
IDX=0
NEWCONF="$USERS_CONF.new"
: > "$NEWCONF"; chmod 600 "$NEWCONF"
while IFS= read -r line || [ -n "$line" ]; do
  parse_user_line "$line"
  case "$g_login" in ''|\#*|*[!A-Za-z0-9_-]*) printf '%s\n' "$line" >> "$NEWCONF"; continue ;; esac
  if [ -z "$g_pass" ]; then
    echo "WARN: empty pass for $g_login" >&2
    printf '%s\n' "$line" >> "$NEWCONF"
    continue
  fi

  if [ "$WEB_ENABLE" = yes ]; then
    tok="$g_token"
    case "$tok" in
      *[!A-Za-z0-9_-]*) echo "WARN: bad token for $g_login, regenerated"; tok="" ;;
    esac
    if [ -n "$tok" ] && [ "${#tok}" -lt 16 ]; then echo "WARN: short token for $g_login, regenerated"; tok=""; fi
    if [ -n "$tok" ] && grep -q "^$tok:" "$TOKFILE"; then echo "WARN: duplicate token for $g_login, regenerated"; tok=""; fi
    [ -n "$tok" ] || tok=$(openssl rand -hex 24)
    VPORT=$((5900+IDX))
    printf '%s: 127.0.0.1:%s\n' "$tok" "$VPORT" >> "$TOKFILE"
    printf '%s\n' "$VPORT" > "/etc/rdp-conf/$g_login.port"
    chmod 644 "/etc/rdp-conf/$g_login.port"
    printf '%s:%s:%s' "$g_login" "$g_pass" "$tok" >> "$NEWCONF"
    [ -n "$g_flags" ] && printf ':%s' "$g_flags" >> "$NEWCONF"
    printf '\n' >> "$NEWCONF"
  else
    printf '%s\n' "$line" >> "$NEWCONF"
  fi

  # производный env сессии (вместо session.d/); читает startwm
  ENVF="/etc/rdp-conf/$g_login.env"
  {
    [ -n "$f_START_FF" ] && echo "START_FF=$f_START_FF"
    [ -n "$f_START_TERMINAL" ] && echo "START_TERMINAL=$f_START_TERMINAL"
    [ -n "$f_START_PANEL" ] && echo "START_PANEL=$f_START_PANEL"
    [ -n "$f_KB_LAYOUT" ] && echo "KB_LAYOUT=$f_KB_LAYOUT"
    [ -n "$f_KB_OPTION" ] && echo "KB_OPTION=$f_KB_OPTION"
    [ -n "$f_WINE_SEED" ] && echo "WINE_SEED=$f_WINE_SEED"
    true
  } > "$ENVF"
  chmod 644 "$ENVF"

  id "$g_login" >/dev/null 2>&1 || adduser -D -h "/home/$g_login" -s /bin/sh "$g_login"
  echo "$g_login:$g_pass" | chpasswd

  mkdir -p "/home/$g_login"
  chown "$g_login:$g_login" "/home/$g_login"
  chmod 700 "/home/$g_login"

  mkdir -p "/opt/rdp/profiles/$g_login"
  chown "$g_login:$g_login" "/opt/rdp/profiles/$g_login"
  chmod 700 "/opt/rdp/profiles/$g_login"

  if [ -d "/home/$g_login/.ffprof" ] && [ ! -L "/home/$g_login/.ffprof" ]; then
    rm -rf "/home/$g_login/.ffprof"
  fi
  ln -sfn "/opt/rdp/profiles/$g_login" "/home/$g_login/.ffprof"

  mkdir -p "/opt/rdp/wine/$g_login"
  chown "$g_login:$g_login" "/opt/rdp/wine/$g_login"
  chmod 700 "/opt/rdp/wine/$g_login"

  CREATED=$((CREATED+1))
  IDX=$((IDX+1))
done < "$USERS_CONF"

if [ "$CREATED" -eq 0 ]; then
  echo "FATAL: no valid users in $USERS_CONF" >&2
  rm -f "$NEWCONF"
  exit 1
fi

if [ "$WEB_ENABLE" = yes ]; then mv "$NEWCONF" "$USERS_CONF"; else rm -f "$NEWCONF"; fi

mkdir -p /run/dbus /var/run/xrdp /tmp/.X11-unix /etc/xrdp
chmod 1777 /tmp/.X11-unix
rm -f /run/dbus/dbus.pid /var/run/xrdp-sesman.pid /var/run/xrdp.pid /var/run/xrdp/*.pid /tmp/.X*-lock
rm -f /tmp/.X11-unix/X*
pkill -9 xrdp-sesman 2>/dev/null || true
pkill -9 xrdp 2>/dev/null || true
pkill -9 x11vnc 2>/dev/null || true
pkill -9 -f websockify 2>/dev/null || true

# порт: ТОЛЬКО секция [Globals]; порт в [Xorg]/[Xvnc] трогать нельзя
sed -i "/^\[Globals\]/,/^\[/ s/^port=.*/port=$RDP_PORT/" /etc/xrdp/xrdp.ini
echo "xrdp listen port: $RDP_PORT"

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

# каналы: в 0.10 управляет секция [Channels]
sed -i \
  -e '/^\[Channels\]/,/^\[/ s/^rdpdr=.*/rdpdr=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^rail=.*/rail=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^xrdpvr=.*/xrdpvr=false/' \
  -e '/^\[Channels\]/,/^\[/ s/^rdpsnd=.*/rdpsnd=true/' \
  -e '/^\[Channels\]/,/^\[/ s/^cliprdr=.*/cliprdr=true/' \
  /etc/xrdp/xrdp.ini

# AUTHFAIL для fail2ban пишется на INFO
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

cat > /usr/local/bin/mykp <<'KPEOF'
#!/bin/sh
# KeePassXC: init (БД/мастер/конфиг) + запуск разблокированным.
# Каталог создаётся здесь => опт-ин: пока его нет, автостарта нет.
KP_DIR="$HOME/.ffprof/keepass"
DB="$KP_DIR/vault.kdbx"
MASTER="$KP_DIR/.master"
CFG="$KP_DIR/config/keepassxc.ini"

mkdir -p "$KP_DIR/config" "$HOME/.config"
chmod 700 "$KP_DIR"
ln -sfn "$KP_DIR/config" "$HOME/.config/keepassxc"

if [ ! -f "$DB" ]; then
  [ -f "$MASTER" ] || ( umask 077; openssl rand -hex 32 > "$MASTER" )
  printf '%s\n%s\n' "$(cat "$MASTER")" "$(cat "$MASTER")" \
    | keepassxc-cli db-create --set-password "$DB" >/dev/null 2>&1 || true
fi

# конфиг: гарантируем нужные ключи перед каждым запуском
[ -f "$CFG" ] || ( umask 077; : > "$CFG" )
kp_set() {
  awk -v sec="[$1]" -v key="$2" -v val="$3" '
    BEGIN { insec=0; done=0; hassec=0 }
    {
      if ($0 ~ /^\[/) {
        if (insec && !done) { print key "=" val; done=1 }
        insec = ($0 == sec); if (insec) hassec=1
        print; next
      }
      if (insec && $0 ~ "^" key "=") { print key "=" val; done=1; next }
      print
    }
    END {
      if (!hassec) { print ""; print sec; print key "=" val }
      else if (!done) { print key "=" val }
    }
  ' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
}
kp_set GUI Language ru
kp_set GUI ShowTrayIcon true
kp_set GUI MinimizeToTray true
kp_set GUI MinimizeOnStartup true
kp_set Browser Enabled true
chmod 600 "$CFG"

if [ -f "$DB" ] && [ -f "$MASTER" ]; then
  exec keepassxc --pw-stdin "$DB" < "$MASTER"
fi
exec keepassxc "$DB"
KPEOF
chmod +x /usr/local/bin/mykp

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
  <item label="KeePassXC"><action name="Execute"><command>mykp</command></action></item>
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

# corefonts: отдельный асинхронный шаг, свой маркер winetricks
# (drive_c/windows/Fonts/corefonts.installed). Не блокирует вход;
# flock от параллельных; не доделал -> повтор на следующей сессии.
wine_corefonts() {
  U="$(id -un)"
  WINEPREFIX="/opt/rdp/wine/$U"
  export WINEPREFIX
  [ -d "$WINEPREFIX/drive_c" ] || return 0
  CFMARK="$WINEPREFIX/drive_c/windows/Fonts/corefonts.installed"
  [ -f "$CFMARK" ] && return 0
  LOG="$WINEPREFIX/wine-corefonts-$U.log"
  (
    exec 9>"$WINEPREFIX/.rdp-corefonts.lock"
    flock -n 9 || exit 0
    [ -f "$CFMARK" ] && exit 0
    echo "$(date '+%F %T') corefonts start user=$U"
    timeout 900 env WINEDEBUG=-all winetricks -q corefonts
    echo "$(date '+%F %T') corefonts rc=$?"
  ) >>"$LOG" 2>&1 &
}
RDP_SEED_EOF
chmod 755 /opt/rdp/wine-seed.sh

cat > /etc/xrdp/startwm.sh <<'WMEOF'
#!/bin/sh
U=$(id -un)
export WINEPREFIX="/opt/rdp/wine/$U"

START_FF=yes; START_TERMINAL=yes; START_PANEL=yes
KB_LAYOUT="us,ru"; KB_OPTION="grp:alt_shift_toggle"
WINE_SEED=yes
[ -f "/etc/rdp-conf/$U.env" ] && . "/etc/rdp-conf/$U.env"

# засев .NET можно выключить на юзера флагом
if [ "$WINE_SEED" != "no" ]; then
  . /opt/rdp/wine-seed.sh
  wine_seed
  wine_corefonts
fi
export LANG="${LANG:-ru_RU.UTF-8}"
export LC_ALL="${LC_ALL:-ru_RU.UTF-8}"
export XDG_RUNTIME_DIR=/tmp/runtime-$U
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
unset DBUS_SESSION_BUS_ADDRESS
export MOZ_DISABLE_CONTENT_SANDBOX=1
export BROWSER=myff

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

openbox-session &
WMPID=$!
if [ "$START_PANEL" = yes ]; then tint2 & fi
if [ "$START_TERMINAL" = yes ]; then lxterminal --geometry=200x60 & fi

setxkbmap -layout "$KB_LAYOUT" -option "$KB_OPTION"
# xrdp при первом подключении срезает раскладку до одногрупповой; возвращаем,
# но только пока срезана (не сбиваем ручной выбор группы). ~30с на время входа.
(
  i=0
  while [ "$i" -lt 30 ]; do
    cur=$(setxkbmap -query 2>/dev/null | awk '/^layout:/{print $2}')
    if [ -n "$cur" ] && [ "$cur" != "$KB_LAYOUT" ]; then
      setxkbmap -layout "$KB_LAYOUT" -option "$KB_OPTION" 2>/dev/null
    fi
    sleep 1; i=$((i+1))
  done
) &
# xxkb (tray): ждём строку "systray started" от tint2; при новом systray
# (рестарт tint2 на RDP-resize) перестартуем. Основание — готовность трея.
if [ "$START_PANEL" = yes ]; then
(
  command -v xxkb >/dev/null 2>&1 || exit 0
  LOG=/var/log/sesman.log
  seen=0
  while :; do
    xprop -root >/dev/null 2>&1 || exit 0   # сессия закрыта -> выход
    n=$(grep -c 'systray started' "$LOG" 2>/dev/null || echo 0)
    if [ "$n" -gt "$seen" ]; then
      seen=$n
      pkill -x xxkb 2>/dev/null || true
      sleep 1
      xxkb >/dev/null 2>&1 &
    fi
    sleep 2
  done
) &
fi

# noVNC: зеркало этой же сессии. Порт фиксирован за юзером, только
# localhost, без RFB-пароля — аутентификация токеном на уровне
# websockify. Без -o и -quiet: вывод идёт в общий поток сессии,
# который уходит в entrypoint.log. -xrandr — следить за сменой
# размера при RDP-реконнекте.
if [ -f "/etc/rdp-conf/$U.port" ]; then
  VPORT=$(cat "/etc/rdp-conf/$U.port")
  # убить свой устаревший x11vnc: прошлая сессия могла умереть, оставив порт занятым
  PIDF="$XDG_RUNTIME_DIR/x11vnc.pid"
  if [ -f "$PIDF" ]; then kill -9 "$(cat "$PIDF")" 2>/dev/null || true; fi
  pkill -9 -u "$(id -u)" -x x11vnc 2>/dev/null || true
  i=0
  while netstat -ltn 2>/dev/null | grep -q ":$VPORT " && [ "$i" -lt 20 ]; do
    sleep 0.1; i=$((i+1))
  done
  if netstat -ltn 2>/dev/null | grep -q ":$VPORT "; then
    echo "x11vnc: port $VPORT still busy, web mirror skipped" >&2
  else
    ulimit -n 4096 2>/dev/null || true
    x11vnc -display "$DISPLAY" -localhost -noipv6 -nopw -rfbport "$VPORT" \
      -forever -shared -xkb -xrandr \
      -nowf -noscr -noxrecord -repeat\
      -wait 30 -defer 30 &
    echo $! > "$PIDF"
  fi
fi

sleep 1
if [ "$START_FF" = yes ]; then myff; fi
# KeePassXC: опт-ин по наличию каталога (создаётся кликом по меню KeePassXC).
if [ -d "$HOME/.ffprof/keepass" ]; then
  command -v mykp >/dev/null 2>&1 && mykp &
fi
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
  PYTHONUNBUFFERED=1 websockify \
    --web /usr/share/novnc \
    --cert /opt/rdp/tls/cert.pem --key /opt/rdp/tls/key.pem \
    --token-plugin TokenFile --token-source "$TOKFILE" \
    --heartbeat 30 \
    "$NOVNC_PORT" &
  echo "noVNC listen port: $NOVNC_PORT (TLS, token auth)"

  WHOST="${WEB_HOST:-HOST}"
  while IFS= read -r line || [ -n "$line" ]; do
    parse_user_line "$line"
    case "$g_login" in ''|\#*|*[!A-Za-z0-9_-]*) continue ;; esac
    [ -n "$g_pass" ] || continue
    [ -n "$g_token" ] || continue
    echo "WEB login=$g_login url=https://$WHOST:$NOVNC_PORT/vnc.html?path=websockify?token=$g_token"
  done < "$USERS_CONF"

  # автостарт сессии через sesrun для юзеров с флагом
  if command -v xrdp-sesrun >/dev/null 2>&1; then
    while IFS= read -r line || [ -n "$line" ]; do
      parse_user_line "$line"
      case "$g_login" in ''|\#*|*[!A-Za-z0-9_-]*) continue ;; esac
      [ -n "$g_pass" ] || continue
      [ "$f_WEB_AUTOSTART" = yes ] || continue
      WGEOM=1280x800
      case "$f_WEB_GEOMETRY" in [0-9]*x[0-9]*) WGEOM="$f_WEB_GEOMETRY" ;; esac
      echo "WEB autostart session: $g_login geometry=$WGEOM"
      printf '%s\n' "$g_pass" | xrdp-sesrun -F 0 -g "$WGEOM" -b 16 -t Xorg "$g_login" \
        || echo "WARN: sesrun failed for $g_login"
    done < "$USERS_CONF"
  fi
fi

tail -n 0 -F /var/log/xrdp.log /var/log/xrdp-sesman.log /var/log/sesman.log 2>/dev/null &

exec /usr/sbin/xrdp --nodaemon
