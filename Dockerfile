FROM alpine:3.21

# edge-репозитории: wine 11.x и winetricks
RUN echo "@edge-community https://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories && \
    echo "@edge-testing https://dl-cdn.alpinelinux.org/alpine/edge/testing" >> /etc/apk/repositories

# Пакеты:
#   xrdp xorgxrdp xorg-server xf86-video-dummy xf86-input-libinput - RDP-сервер + X-бэкенд
#   openbox tint2 pcmanfm - WM, панель задач, файловый менеджер
#   firefox-esr filezilla - браузер, SFTP/FTP
#   lxterminal openssh-client - терминал (заменил xterm/st), ssh/scp
#   dbus-x11 xauth - сессионный bus, mcookie для Xauth
#   setxkbmap xkeyboard-config - раскладки клавиатуры
#   ttf-dejavu terminus-font - шрифты (включая кириллицу)
#   shadow sed tzdata - adduser/chpasswd, GNU sed, часовой пояс
#   wine winetricks - запуск Windows/.NET приложений
#   freerdp cabextract wget - RDP-клиент, распаковка CAB, загрузчик
RUN apk add --no-cache \
    xrdp xorgxrdp xorg-server \
    xf86-video-dummy xf86-input-libinput \
    openbox tint2 pcmanfm \
    firefox-esr filezilla \
    lxterminal \
    openssh-client \
    dbus-x11 xauth sed tzdata \
    setxkbmap xkeyboard-config \
    ttf-dejavu terminus-font \
    shadow \
    wine@edge-community \
    winetricks@edge-testing \
    freerdp cabextract wget

RUN echo "allowed_users=anybody" > /etc/X11/Xwrapper.config

# Версия образа
COPY VERSION /opt/rdp/.version

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 3389

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD pgrep -x xrdp >/dev/null && pgrep -x xrdp-sesman >/dev/null && [ -S /var/run/xrdp/sesman.socket ]

ENTRYPOINT ["/entrypoint.sh"]
