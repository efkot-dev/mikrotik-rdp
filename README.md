# mikrotik-rdp

RDP-десктоп в контейнере: **MikroTik RouterOS 7** и **Debian VPS**.
Alpine 3.21 (+edge для wine), xrdp 0.10 (sesman через unix-сокет), openbox/tint2/pcmanfm,
firefox-esr, lxterminal, mc, 7zip/xarchiver, geany, wine + winetricks.
Веб-доступ к той же сессии через **noVNC/websockify с токен-авторизацией** на одном порту.

Один entrypoint-супервизор, без cron/watcher'ов. Обновление — repull образа, без миграций.

---

## Возможности

- RDP (TLS self-signed) и noVNC (wss + токен) смотрят в **один дисплей** одной сессии.
- Сессия по требованию: подъём при RDP-входе; опционально автостарт при старте контейнера (`WEB_AUTOSTART`).
- Пользователи и все их флаги — в одном файле `users.conf` на mount.
- Wine-префикс на mount, засев .NET 4.7.2 из дельта-тарбола (маркер успеха).
- Индикатор раскладки xxkb в трее tint2; переключение Alt+Shift и кликом.
- Локаль ru_RU.UTF-8 (musl-locales), TZ файлом `/etc/localtime`.
- TLS-серт на mount (переживает repull), общий для xrdp и websockify.
- Логи в `entrypoint.log` на mount (режим 600), ротация при старте.

## Образ и теги

- `ghcr.io/efkot-dev/mikrotik-rdp:latest` (и Docker Hub mirror)
- теги: `latest`, `<VER>`, `<sha>`; сборка GitHub Actions (`.github/workflows/build-push.yml`), linux/amd64.
- HEALTHCHECK: наличие `/var/run/xrdp/sesman.socket`.

---

## Быстрый старт: RouterOS 7

1. Смонтируй каталог данных в контейнер (`/opt/rdp`), положи `users.conf` (см. ниже) и при необходимости `wine-dotnet472-diff.tar.gz`, `Soft/`.
2. Добавь переменные окружения (list-стиль ROS): `TZ`, `RDP_PORT`, `NOVNC_PORT`, `WEB_ENABLE`, `WEB_HOST`.
3. Пробрось порты dst-nat на IP контейнера: `RDP_PORT` (tcp) и `NOVNC_PORT` (tcp) — тем же паттерном, что уже используешь для RDP.
4. Запусти контейнер. Ссылки noVNC появятся в `entrypoint.log` (строки `WEB login=… url=…`).

## Быстрый старт: Debian VPS

Готовый скрипт (host-network, nftables + fail2ban, swap, данные `/srv/rdp`):

```bash
curl -fsSLO https://raw.githubusercontent.com/efkot-dev/mikrotik-rdp/main/deploy/debian-vps.sh
bash debian-vps.sh
```

Скрипт: ставит docker/nftables/fail2ban, отключает iptables у docker, создаёт swap 2G,
сеет `users.conf` (интерактивно), пишет nft rate-limit для RDP+noVNC и jail/filter fail2ban
(`xrdp`, `novnc`), запускает контейнер, печатает итог со ссылкой и токеном.
Откат: `deploy/undeploy.sh`.

Ручной запуск (эквивалент):

```bash
docker run -d --name rdp-desktop --restart unless-stopped \
  --network host --shm-size=512m \
  -e TZ=Europe/Moscow -e RDP_PORT=33489 \
  -e NOVNC_PORT=6080 -e WEB_HOST=<внешний_IP_или_DDNS> \
  -v /srv/rdp:/opt/rdp ghcr.io/efkot-dev/mikrotik-rdp:latest
```

---

## users.conf — единственный per-user источник

Формат (флаги — остаток строки после третьего `:`, внутри значений двоеточия допустимы):

```
login:password[:token][:FLAG=val FLAG=val ...]
```

Примеры:

```
# токен сгенерится сам и допишется в файл
admin:SuperPass123
# автостарт сессии при старте контейнера + лёгкая сессия для 2G RAM
Konstantin:Pass::WEB_AUTOSTART=yes WEB_GEOMETRY=1500x860 START_FF=no START_TERMINAL=no
```

- `token` пусто → генерится (48 hex) и дописывается; свой токен: ≥16 символов `[A-Za-z0-9_-]`; дубликаты/битые — регенерируются.
- Пароль не может содержать `:`. Файл chmod 600.
- `session.d/` **больше не используется** — все флаги в строке.

### Флаги

| Флаг | Значения | Default | Смысл |
|---|---|---|---|
| `START_FF` | yes/no | yes | firefox при старте сессии |
| `START_TERMINAL` | yes/no | yes | lxterminal при старте |
| `START_PANEL` | yes/no | yes | tint2 |
| `WEB_AUTOSTART` | yes/no | no | сессия при старте контейнера (sesrun), web без RDP-входа |
| `WEB_GEOMETRY` | WxH | 1280x800 | геометрия автостарт-сессии |
| `WINE_SEED` | yes/no | yes | засев .NET 4.7.2 в префикс |
| `KB_LAYOUT` | строка | us,ru | раскладки |
| `KB_OPTION` | строка | grp:alt_shift_toggle | опции XKB |

Производные файлы (генерятся при старте, не править): `/etc/rdp-conf/<u>.env`,
`/etc/rdp-conf/<u>.port` (порт x11vnc = 5900+индекс), `/etc/websockify/tokens` (600).

## Переменные окружения

| ENV | Default | Смысл |
|---|---|---|
| `TZ` | UTC | часовой пояс (пишется в /etc/localtime) |
| `RDP_PORT` | 3389 | порт RDP |
| `NOVNC_PORT` | 6080 | порт noVNC/websockify |
| `WEB_ENABLE` | yes | вкл/выкл web-доступ |
| `WEB_HOST` | — | внешний IP/DDNS для ссылки в логе (иначе placeholder `HOST`) |

---

## noVNC (веб-доступ)

- Один websockify на `NOVNC_PORT`: TLS + статика noVNC + маршрутизация по токену (`TokenFile`).
- Ссылка (из `entrypoint.log`): `https://HOST:6080/vnc.html?path=websockify?token=<TOKEN>`.
- В браузере: **Scaling Mode = Local Scaling** (вписывает картинку в окно без полос).
  «Remote Resizing» не работает: xorgxrdp не принимает внешний resize дисплея.
- Web — зеркало **живой** сессии. Нет сессии → «Connection refused»: войди по RDP
  или включи `WEB_AUTOSTART=yes`.
- x11vnc на сессию: фиксированный порт юзера, только localhost, без RFB-пароля
  (авторизация токеном на websockify), следует за resize RDP-клиента.

## Сессия и автостарт

- RDP-вход создаёт/реконнектит сессию (Policy=Default, max_bpp=16 → один дисплей на юзера).
- `WEB_AUTOSTART=yes`: при старте контейнера entrypoint поднимает сессию через `xrdp-sesrun`
  (`-b 16`, геометрия `WEB_GEOMETRY`), последующий RDP-вход реконнектится в тот же дисплей.
- После «Завершить сессию» web гаснет до следующего RDP-входа или рестарта (без watcher'ов).

## Wine и .NET

- Префикс на mount: `/opt/rdp/wine/<u>` (`WINEPREFIX`).
- Засев: `wineboot --init` + распаковка `/opt/rdp/wine-dotnet472-diff.tar.gz`;
  маркер успеха `$WINEPREFIX/.rdp-dotnet472`, неудача — `.rdp-dotnet472.fail`, лог `wine-seed-<u>.log`.
- `WINE_SEED=no` отключает засев на юзера.
- Обёртки: `myff`, `mywb`, `mymr`, `mydude`, `myHeidi` (wine из `drive_c/ProgramData/...`).

## Soft, профили, логи

- `/opt/rdp/Soft/` — exe-файлы (MikroREMOTE, Dude, HeidiSQL, WinBox кладутся в префикс).
- `/opt/rdp/profiles/<u>` — профиль firefox (symlink `~/.ffprof`).
- `/opt/rdp/entrypoint.log` — общий лог (600, в нём web-токены), ротация 5000 строк при старте;
  сюда же течёт вывод сессии (x11vnc, tint2, xxkb).
- `/opt/rdp/tls/{cert,key}.pem` — self-signed TLS (переживает repull).

## Безопасность

- Токен noVNC = bearer: кто со ссылкой — тот в сессии. Ротация: очисти 3-е поле в `users.conf` + restart.
- TLS self-signed: браузер/клиент один раз принимает исключение.
- На VPS: nftables rate-limit новых соединений (RDP+noVNC) + fail2ban (`xrdp` по AUTHFAIL,
  `novnc` по `Token … not found`), баны в nftables.
- `entrypoint.log` и `users.conf` — 600; юзеры контейнера не читают чужие токены.

## Заметки / troubleshooting

- **web «Connection refused»** — нет живой сессии: RDP-вход или `WEB_AUTOSTART=yes`.
- **полосы прокрутки в noVNC** — включи Local Scaling; Remote Resizing не поддерживается.
- **раскладка в первой сессии** — xrdp при первом подключении срезает раскладку до одногрупповой;
  entrypoint возвращает двухгрупповый конфиг (~30 с), xxkb показывает группу в трее.
- **xxkb не в трее сразу** — ждёт готовности systray tint2 (`systray started`), при RDP-resize
  перевешивается автоматически.
- Долгие старты/зависания в прошлом лечились удалением dbus-демонов и обрезкой fd-таблицы
  x11vnc (`ulimit -n 4096`); в образе уже учтено.
- Хотфиксы в RW-слое контейнера затираются repull — закрепляй правки в репо и пеки образ.

## Структура репо

```
Dockerfile              # multi-stage: сборка xxkb + финальный образ
entrypoint.sh           # супервизор: users.conf, TLS, websockify, startwm, sesrun
VERSION
rootfs/XXkb             # app-defaults xxkb (tray, 15px)
deploy/debian-vps.sh    # развёртывание VPS
deploy/undeploy.sh      # откат
.github/workflows/build-push.yml
README.md
```

## Сборка

```bash
docker build -t mikrotik-rdp:local .
```

CI собирает и пушит `latest`/`<VER>`/`<sha>` в Docker Hub и ghcr при push в main.
