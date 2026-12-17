# mikrotik-rdp

Alpine-based RDP-десктоп (тонкий клиент) для развертывания внутри контейнеров MikroTik RouterOS 7.
Образ содержит `xrdp`, `openbox`, `firefox-esr`, терминал (`lxterminal`) и `wine` (для запуска Winbox и MikroREMOTE).
Первый вход в RDP после установки/обновления занимает несколько минут:
создаётся дефолтный префикс Wine и применяется дельта .NET 4.7.2.
Сеанс не закрывать до появления рабочего стола.
**Главный принцип:** Контейнер не хранит конфигурации внутри себя. `entrypoint.sh` генерирует все конфиги (`startwm.sh`, `menu.xml`, обёртки, `.xbindkeysrc`) динамически при каждом старте, данные лежат на mount-каталоге (`/opt/rdp`).

---

## Plain Linux / VPS (Debian 13)

Образ переносим как есть: всё «роутерное» заменяется флагами Docker.
Внутри нет `mount --bind` и требований к capabilities.

Быстро (host-network, порт 33489, данные `/srv/rdp`). Качаем файл и запускаем под root
из консоли VPS — скрипт интерактивный, через `curl ... | bash` не работает:

```bash
curl -fsSLO https://raw.githubusercontent.com/efkot-dev/mikrotik-rdp/main/deploy/debian-vps.sh
bash debian-vps.sh
```

Что делает скрипт: `docker.io` + `daemon.json {"iptables": false, "ip6tables": false}`,
swap 2G (`vm.swappiness=10`), `/srv/rdp` (`users.conf` 600, `session.d/`, `Soft/`),
спрашивает **один** логин и пароль (Enter — генерация 16 символов; пароль показывается
сразу и в итоговом блоке), сеет `session.d/<login>.conf` с `START_TERMINAL=no`,
ставит rate-limit новых соединений к RDP (20/мин с IP) и jail `[xrdp]`
(logpath `/srv/rdp/entrypoint.log`), тянет образ и запускает контейнер.

Списка разрешённых IP нет: доступ с мобильных/домашних адресов и из-за CGNAT.
Порт открыт всему интернету — защита: TLS, длинный пароль, rate-limit и fail2ban.
Дополнительных пользователей владелец добавляет руками: строки `login:password`
в `/srv/rdp/users.conf`, затем `docker restart rdp-desktop`.

Ручной запуск:

```bash
docker run -d --name rdp-desktop --restart unless-stopped \
  --network host --shm-size=512m \
  -e TZ=Europe/Moscow -e RDP_PORT=33489 \
  -v /srv/rdp:/opt/rdp ghcr.io/efkot-dev/mikrotik-rdp:latest
```

Rate-limit новых соединений (20/мин с одного IP, burst 5) лежит в `/etc/nftables.d/rdp.nft`
и применяется `nft -f /etc/nftables.d/rdp.nft`. Своя таблица `inet rdp-vps`, `policy accept` —
чужие правила и SSH не затрагиваются. Забанить себя можно и через fail2ban: разбан с консоли
`fail2ban-client set xrdp unbanip <IP>`.

Проверки:

```bash
docker ps                                   # healthy (HEALTHCHECK = sesman.socket)
docker logs rdp-desktop                     # версия, без FATAL
docker exec rdp-desktop ls /var/run/xrdp/sesman.socket
tail -f /srv/rdp/entrypoint.log             # сюда же идут xrdp.log и sesman.log
fail2ban-regex /srv/rdp/entrypoint.log /etc/fail2ban/filter.d/xrdp.conf
fail2ban-client status xrdp
nft list table inet rdp-vps
```

Обновление — repull: повторный запуск `bash debian-vps.sh` (существующий `users.conf`
не трогается, вопросы не задаются) либо вручную `docker pull` + `docker rm -f rdp-desktop`
+ тот же `docker run`. Данные в `/srv/rdp` сохраняются.

Заметки:
* `RDP_PORT` меняет только `[Globals] port=`; `port=-1` в `[Xorg]` — это «спросить sesman», его трогать нельзя.
* Каналы в xrdp 0.10 задаются секцией `[Channels]` (ключа `AllowChannels` нет).
* fail2ban ловит строку `AUTHFAIL: user=... ip=... time=...` (xrdp ≥ 0.10, уровень INFO).
* Jail `[xrdp]` автономен: свои `banaction`/`backend`/`logpath`, `[DEFAULT]` не пишем — чужие jail (например `sshd`) не затрагиваются.
* 2 GiB RAM: swap обязателен, `--shm-size=512m`, `START_TERMINAL=no`; wine запускать вручную из меню.
* Образ только `linux/amd64`.
* Только `docker run --network host`: за bridge/docker-proxy все клиенты в логе выглядят как `172.17.0.1`, и fail2ban по логу xrdp бесполезен.

---

## 1. Архитектура и монтирование в RouterOS

В RouterOS 7 контейнер монтирует директорию с диска в `/opt/rdp/`.

**Структура на роутере (`disk1/rdp/`):**
* `entrypoint.sh` — главный скрипт запуска.
* `users.conf` — список пользователей и паролей.
* `session.d/<user>.conf` — настройки сессии конкретного пользователя.
* `profiles/<user>/` — персистентные профили Firefox.
* `wine-dotnet472.tar` — шаблон префикса Wine.
* `fonts/`, `MikroREMOTE/`, `winbox.exe` — внешние ресурсы и приложения.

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
```
