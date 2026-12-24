# --- builder: xxkb (бинарник + картинки; конфиг берём из репо) ---
FROM alpine:3.21 AS builder

RUN apk add --no-cache \
    build-base \
    imake \
    xorg-cf-files \
    libx11-dev \
    libxpm-dev \
    libxt-dev \
    libxext-dev \
    curl

WORKDIR /build
RUN curl -L "https://sourceforge.net/projects/xxkb/files/xxkb-1.11.1-src.tar.gz/download" \
    -o xxkb.tar.gz \
    && tar -xzf xxkb.tar.gz \
    && mv xxkb-1.11.1 xxkb 2>/dev/null || true

WORKDIR /build/xxkb
RUN xmkmf \
    && make \
    && mkdir -p /install/usr/bin /install/usr/share/xxkb \
    && cp xxkb /install/usr/bin/ \
    && find . -name '*.xpm' -exec cp {} /install/usr/share/xxkb/ \;

# --- финальный образ ---
FROM alpine:3.21

RUN echo "@edge-community https://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories && \
    echo "@edge-testing https://dl-cdn.alpinelinux.org/alpine/edge/testing" >> /etc/apk/repositories

RUN apk add --no-cache \
    xrdp xorgxrdp xorg-server \
    openbox tint2 pcmanfm \
    firefox-esr \
    mc 7zip xarchiver xdg-utils \
    lxterminal \
    openssh-client openssl \
    xauth xprop sed tzdata \
    setxkbmap xkeyboard-config \
    ttf-dejavu terminus-font \
    shadow \
    musl-locales \
    wine@edge-community \
    geany dos2unix \
    winetricks@edge-testing \
    freerdp cabextract wget \
    x11vnc novnc websockify \
    libx11 libxpm libxt libxext \
    keepassxc keepassxc-firefox-manifest keepassxc-lang

RUN echo "allowed_users=anybody" > /etc/X11/Xwrapper.config

# FF сам поставит KeePassXC-Browser в профиль (профиль на mount → переживает repull)
RUN mkdir -p /etc/firefox/policies && \
    printf '%s\n' '{"policies":{"ExtensionSettings":{"keepassxc-browser@keepassxc.org":{"installation_mode":"normal_installed","install_url":"https://addons.mozilla.org/firefox/downloads/latest/keepassxc-browser/latest.xpi"}}}}' > /etc/firefox/policies/policies.json

# xxkb: бинарник и картинки из builder, app-defaults из репо (источник истины)
COPY --from=builder /install/usr/bin/xxkb /usr/bin/xxkb
COPY --from=builder /install/usr/share/xxkb/ /usr/share/xxkb/
COPY rootfs/XXkb /usr/share/X11/app-defaults/XXkb

COPY VERSION /etc/rdp-version
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 3389 6080

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD [ -S /var/run/xrdp/sesman.socket ]

ENTRYPOINT ["/entrypoint.sh"]
