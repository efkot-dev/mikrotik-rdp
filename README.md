# mikrotik-rdp

Alpine-based RDP-десктоп (тонкий клиент) для развертывания внутри контейнеров MikroTik RouterOS 7. 
Образ содержит `xrdp`, `openbox`, `firefox-esr`, терминал (`lxterminal`) и `wine` (для запуска Winbox и MikroREMOTE). 

**Главный принцип:** Контейнер не хранит конфигурации внутри себя. `entrypoint.sh`, лежащий на роутере, генерирует все конфиги (`startwm.sh`, `menu.xml`, обёртки, `.xbindkeysrc`) динамически при каждом старте. Источник истины — код в репозитории и на диске роутера.

---

## 1. Архитектура и монтирование в RouterOS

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
