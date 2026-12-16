# mikrotik-rdp

Alpine-based RDP-десктоп (тонкий клиент) для развертывания внутри контейнеров MikroTik RouterOS 7. 
Образ содержит `xrdp`, `openbox`, `firefox-esr`, терминал (`lxterminal`) и `wine` (для запуска Winbox и MikroREMOTE). 

**Главный принцип:** Контейнер не хранит конфигурации внутри себя. `entrypoint.sh`, лежащий на роутере, генерирует все конфиги (`startwm.sh`, `menu.xml`, обёртки, `.xbindkeysrc`) динамически при каждом старте. Источник истины — код в репозитории и на диске роутера.

---

## Plain Linux / VPS (Debian 13)

Образ переносим как есть: всё «роутерное» заменяется флагами Docker.
Внутри нет `mount --bind` и требований к capabilities.

Быстро (host-network, порт 33489, nftables + fail2ban, данные `/srv/rdp`):

```bash
curl -fsSLO https://raw.githubusercontent.com/efkot-dev/mikrotik-rdp/main/deploy/debian-vps.sh
sudo ADMIN_IPS="ВАШ.IP.ЗДЕСЬ" bash debian-vps.sh
```

Что делает скрипт: `docker.io` + `daemon.json {"iptables": false, "ip6tables": false}`,
swap 2G (`vm.swappiness=10`), `/srv/rdp` (`users.conf` 600, `session.d/`, `Soft/`),
таблица `inet rdp-vps` (chain input priority 100, policy drop; RDP только из `@rdp_admins`),
jail `[xrdp]` (logpath `/srv/rdp/entrypoint.log`), pull и запуск.

Ручной запуск:

```bash
docker run -d --name rdp-desktop --restart unless-stopped \
  --network host --shm-size=512m \
  -e TZ=Europe/Moscow -e RDP_PORT=33489 \
  -v /srv/rdp:/opt/rdp ghcr.io/efkot-dev/mikrotik-rdp:latest
```

Доступ к RDP добавляется/удаляется так (и правится в `/etc/nftables.d/rdp.nft`):

```bash
nft add element inet rdp-vps rdp_admins '{ 203.0.113.5 }'
nft delete element inet rdp-vps rdp_admins '{ 203.0.113.5 }'
```

Проверки:

```bash
docker ps                                   # healthy (HEALTHCHECK = sesman.socket)
docker logs rdp-desktop                     # версия, без FATAL
docker exec rdp-desktop ls /var/run/xrdp/sesman.socket
tail -f /srv/rdp/entrypoint.log             # сюда же идут xrdp.log и sesman.log
fail2ban-regex /srv/rdp/entrypoint.log /etc/fail2ban/filter.d/xrdp.conf
```

Заметки:
* `RDP_PORT` меняет только `[Globals] port=`; `port=-1` в `[Xorg]` — это «спросить sesman», его трогать нельзя.
* Каналы в xrdp 0.10 задаются секцией `[Channels]` (ключа `AllowChannels` нет).
* fail2ban ловит строку `AUTHFAIL: user=... ip=... time=...` (xrdp ≥ 0.10, уровень INFO).
* 2 GiB RAM: swap обязателен, `--shm-size=512m`, `START_TERMINAL=no`; wine запускать вручную из меню.
* Образ только `linux/amd64`.
* Обновление — repull (`docker pull` + пересоздание контейнера), данные в `/srv/rdp` сохраняются.

## Архитектура и монтирование в RouterOS

В RouterOS 7 контейнер монтирует директорию с диска в `/opt/rdp/`.

**Структура на роутере (`disk1/rdp/`):**
* `entrypoint.sh` — главный скрипт запуска.
* `users.conf` — список пользователей и паролей.
* `session.d/<user>.conf` — настройки сессии конкретного пользователя.
* `profiles/<user>/` — персистентные профили Firefox.
* `wine-dotnet472.tar` — шаблон префикса Wine.
* `fonts/`, `MikrotikREMOTE/`, `winbox.exe` — внешние ресурсы и приложения.

**Пример настроек Mounts в RouterOS:**
* `src: /usb1-part1/rdp` -> `dest: /opt/rdp`

**Переменные окружения (ENV):**
* `TZ=Asia/Yekaterinburg` (или ваш часовой пояс).
* `PROFILE=full` (для мульти-сборок, если реализовано в CI).

---

## 2. Конфигурация пользователей

Файл `/opt/rdp/users.conf` определяет, кто может зайти по RDP.
* **Формат:** `login:password` (по одной строке).
* **Критично:** Файл должен быть в кодировке **UTF-8 без BOM** и с окончаниями строк **LF** (Unix). CRLF ломает `chpasswd`, а BOM делает первого юзера невидимым для системы.
* При старте `entrypoint.sh` сам выставляет права `chmod 600` на этот файл, чтобы скрыть пароли от процессов внутри контейнера.

### Пер-пользовательские настройки (`session.d/`)
Чтобы переопределить поведение рабочего стола для конкретного юзера, создайте файл `/opt/rdp/session.d/<login>.conf`. 
Поддерживаемые переменные (переопределяют дефолты из `startwm.sh`):

```sh
# /opt/rdp/session.d/admin.conf
START_FF=yes           # Автозапуск Firefox (yes/no)
START_TERMINAL=yes     # Автозапуск lxterminal (yes/no)
START_PANEL=yes        # Показывать панель tint2 (yes/no)
KB_LAYOUT="us,ru"      # Раскладки клавиатуры
KB_OPTION="grp:alt_shift_toggle" # Переключение раскладки
