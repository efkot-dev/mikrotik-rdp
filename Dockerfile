FROM alpine:3.21

RUN echo "@edge-community https://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories && \
    echo "@edge-testing https://dl-cdn.alpinelinux.org/alpine/edge/testing" >> /etc/apk/repositories

RUN apk add --no-cache \
    xrdp xorgxrdp xorg-server \
    xf86-video-dummy xf86-input-libinput \
    openbox tint2 pcmanfm \
    firefox-esr \
    mc 7zip xarchiver xdg-utils \
    lxterminal \
    openssh-client openssl \
    dbus-x11 xauth sed tzdata \
    xbindkeys \
    setxkbmap xkeyboard-config \
    ttf-dejavu terminus-font \
    shadow \
    wine@edge-community \
    geany dos2unix \
    winetricks@edge-testing \
    freerdp cabextract wget \
    x11vnc novnc websockify xxkb musl-locales

RUN echo "allowed_users=anybody" > /etc/X11/Xwrapper.config

COPY VERSION /etc/rdp-version
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 3389 6080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD [ -S /var/run/xrdp/sesman.socket ]

ENTRYPOINT ["/entrypoint.sh"]
