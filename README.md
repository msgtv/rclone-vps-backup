# rclone-vps-backup

Полный резервный бэкап файлов сервера: `tar` + `gzip` → загрузка в удалённое
хранилище через [rclone](https://rclone.org/) → проверка загрузки → ротация
старых копий. Управляется systemd service/timer, устанавливается одним скриптом.

Проект рассчитан на Debian/Ubuntu, но не привязан к конкретному хосту, пути или
провайдеру: подходит любой rclone-remote (Google Drive, S3, SFTP, WebDAV и т.д.).

## Возможности

- Архив выбранных путей с сохранением ACL, xattr и числовых владельцев.
- Загрузка в rclone-remote с проверкой (`rclone check`) после копирования.
- Ротация: хранится N последних архивов на хост (`KEEP_LAST`, `0` — без лимита).
- Несколько расписаний systemd (`BACKUP_SCHEDULE`), опциональный случайный сдвиг.
- Защита от параллельного запуска (`flock`).
- Автоисключение временного каталога из архива (нет самовключения архива).
- Валидация конфигурации и путей, защита от `..`, `/` и wildcard-инъекций.
- Режимы `--check` и `--dry-run` без сети и без загрузки.
- Идемпотентная установка: рабочий конфиг не перезаписывается без
  `--force-config`; есть `--uninstall`/`--purge`.
- Тесты без root, rclone и systemd (заглушки), shellcheck в CI.

## Технологии

- Bash 4.4+ (strict mode: `set -Eeuo pipefail`).
- GNU tar, gzip, coreutils, `flock`.
- rclone (любой remote).
- systemd (service + timer).
- Make, shellcheck — только для разработки/проверок.
- GitHub Actions — CI (`make ci`).

## Архитектура

```
install.sh ──> /opt/rclone-vps-backup/{backup.sh,config.conf,paths.txt}
           ──> /etc/systemd/system/rclone-vps-backup.service
           ──> /etc/systemd/system/rclone-vps-backup.timer
                    │ OnCalendar
                    ▼
              backup.sh (root)
                    │
      ┌─────────────┼──────────────┐
      ▼             ▼              ▼
   tar archive   rclone copy   rclone check
      │             │              │
      └──── TEMP_DIR┴──── REMOTE:REMOTE_DIR/<host> ──> retention
```

`backup.sh` — весь рантайм: загрузка конфига, валидация, подготовка списка
путей, архив, загрузка, проверка, ротация. `install.sh` — только установка,
генерация unit-файлов и их валидация. Общей библиотеки нет намеренно: логика
сосредоточена в одном исполняемом файле, установщик переиспользует её через
`backup.sh --check`.

## Структура проекта

```
.
├── backup.sh                  # бэкап + CLI (--check, --dry-run, ...)
├── install.sh                 # установка/удаление systemd units
├── config.conf                # конфигурация (шаблон, копируется при установке)
├── paths.txt                  # список путей для бэкапа
├── Makefile                   # check / lint / test / ci / install / ...
├── tests/
│   ├── run.sh                 # тесты на чистом bash
│   └── stubs/                 # заглушки rclone и flock
├── .github/workflows/ci.yml   # shellcheck + тесты
├── README.md
└── AGENTS.md
```

## Требования

- Debian 12 / Ubuntu 22.04+ (или совместимый дистрибутив с systemd).
- root-доступ (systemd, чтение `/etc`, `/root`, `/var`).
- `bash`, GNU `tar`, `gzip`, `rclone`, `flock`, `systemd`, `systemd-analyze`.
- Свободное место в `TEMP_DIR` не меньше размера одного архива.

## Установка

1. Настройте rclone **от root** (служба работает от root и читает конфиг root):

   ```bash
   sudo rclone config
   sudo rclone lsd gdrive:
   ```

   В примере используется remote `gdrive`; имя может быть любым.

2. Отредактируйте `config.conf`:

   ```bash
   REMOTE="gdrive"
   REMOTE_DIR="vps-backups"
   KEEP_LAST=7
   ```

   Если rclone-конфиг лежит не в стандартном месте root, укажите путь:

   ```bash
   sudo rclone config file
   # RCLONE_CONFIG="/root/.config/rclone/rclone.conf"
   ```

3. Отредактируйте `paths.txt` — абсолютные пути, по одному на строку.
   Комментарии (`#`) и пустые строки игнорируются.

4. Проверьте конфигурацию офлайн:

   ```bash
   bash backup.sh --check
   bash backup.sh --dry-run
   ```

5. Установите:

   ```bash
   sudo ./install.sh
   # или
   sudo make install
   ```

   Установщик скопирует файлы в `/opt/rclone-vps-backup`, создаст и включит
   `rclone-vps-backup.timer`. Повторная установка **не перезаписывает** существующие
   `config.conf`/`paths.txt`; для принудительного сброса:

   ```bash
   sudo ./install.sh --force-config
   ```

6. Проверьте таймер и запустите вручную:

   ```bash
   systemctl list-timers rclone-vps-backup.timer
   sudo systemctl start rclone-vps-backup.service
   journalctl -u rclone-vps-backup.service -f
   ```

## Конфигурация

`config.conf` — bash-файл, который подключается (`source`) рантаймом. Он должен
быть доступен только root (установщик ставит mode `600`).

| Ключ | По умолчанию | Описание |
|---|---|---|
| `RCLONE_CONFIG` | `""` | Путь к rclone.conf. Пусто — стандартный конфиг rclone (для root). |
| `REMOTE` | `gdrive` | Имя rclone-remote без `:`. |
| `REMOTE_DIR` | `vps-backups` | Каталог на remote; архив попадает в `REMOTE_DIR/<hostname>`. |
| `KEEP_LAST` | `7` | Сколько архивов хранить на хост; `0` — не удалять. |
| `TEMP_DIR` | `/var/tmp/rclone-vps-backup` | Временный каталог для архива. |
| `TRANSFERS` | `2` | Параллельные передачи rclone. |
| `COMPRESSION_LEVEL` | `6` | Уровень gzip, 1–9. |
| `LOCK_FILE` | `/run/lock/rclone-vps-backup.lock` | Lock-файл от параллельных запусков. |
| `BACKUP_HOST` | `hostname` (полное имя) | Необязательное переопределение имени хоста. |
| `BACKUP_SCHEDULE` | `("*-*-* 03:00:00")` | Массив systemd `OnCalendar`. |
| `RANDOMIZED_DELAY` | `""` | Необязательный `RandomizedDelaySec`, например `15min`. |

Переменные окружения `BACKUP_HOST`, `CONFIG_FILE`, `PATHS_FILE`, `REMOTE`,
`REMOTE_DIR`, `KEEP_LAST`, `TEMP_DIR`, `TRANSFERS`, `COMPRESSION_LEVEL`,
`LOCK_FILE`, `RCLONE_CONFIG` используются как значения по умолчанию; ключи из
`config.conf` имеют приоритет. Пути к конфигу и списку путей можно задать
флагами `--config`/`--paths`.

### Расписание

`BACKUP_SCHEDULE` принимает любые `OnCalendar`-выражения systemd, например:

```bash
BACKUP_SCHEDULE=(
    "*-*-* 03:00:00"
    "Sun *-*-* 04:00:00"
)
```

`install.sh` проверяет каждое выражение через `systemd-analyze calendar`.
Изменение расписания применяется повторным запуском `install.sh`.

## Запуск

```bash
# Проверка конфигурации и путей (без сети)
/opt/rclone-vps-backup/backup.sh --check

# Показать план (без архива и загрузки)
/opt/rclone-vps-backup/backup.sh --dry-run

# Ручной бэкап
sudo /opt/rclone-vps-backup/backup.sh

# Другой конфиг/список путей
sudo /opt/rclone-vps-backup/backup.sh --config /path/config.conf --paths /path/paths.txt
```

Логи systemd:

```bash
journalctl -u rclone-vps-backup.service -f
journalctl -u rclone-vps-backup.service --since today
```

Коды возврата: `0` — успех; ненулевой — ошибка валидации, архивации, загрузки,
проверки или ротации. Если архив загружен, но не удалось применить retention,
сообщение об этом будет явным, а код — ненулевым.

## Восстановление

1. Посмотрите доступные архивы:

   ```bash
   rclone lsf gdrive:vps-backups/<hostname>
   ```

2. Скачайте нужный архив:

   ```bash
   mkdir -p /var/tmp/restore
   rclone copy gdrive:vps-backups/<hostname>/<hostname>-<date>.tar.gz /var/tmp/restore/
   ```

3. Проверьте содержимое:

   ```bash
   tar -tzf /var/tmp/restore/<archive>.tar.gz | less
   ```

4. Распакуйте в отдельный каталог (не поверх работающей системы):

   ```bash
   mkdir -p /var/tmp/restore/root
   sudo tar -xzf /var/tmp/restore/<archive>.tar.gz \
       -C /var/tmp/restore/root \
       --acls --xattrs --numeric-owner
   ```

5. Скопируйте нужные файлы/каталоги из `/var/tmp/restore/root` в систему.
   Для баз данных и сервисов останавливайте процессы или используйте их
   штатные средства бэкапа: архив файлов не гарантирует согласованность
   состояния приложения.

## Тестирование и разработка

```bash
make check    # bash -n для всех скриптов
make lint     # shellcheck -x (должен быть установлен)
make test     # тесты без root/rclone/systemd
make ci       # check + lint + test
```

Тесты используют заглушки `tests/stubs/rclone` и `tests/stubs/flock`, создают
временные каталоги и проверяют полный цикл: архив → загрузка → проверка →
retention, а также негативные сценарии (CRLF-конфиг, неверные пути, glob-
инъекции, self-inclusion, сбои rclone).

Интеграционная проверка выполняется на одноразовой Debian-ВМ с systemd:
реальный `rclone` с локальным remote, установка юнитов, запуск сервиса,
переустановка и удаление. В автотесты она не входит, так как требует root и
systemd.

## Обновление и удаление

```bash
# Обновить код (конфиг сохраняется)
sudo ./install.sh

# Перезаписать конфиг/список путей шаблонами (старые сохраняются в *.bak.*)
sudo ./install.sh --force-config

# Удалить юниты, оставить /opt/rclone-vps-backup
sudo ./install.sh --uninstall

# Удалить юниты и каталог установки
sudo ./install.sh --uninstall --purge
```

### Смена имени хоста

Имя хоста берётся из `hostname` (полное имя из `/etc/hostname`, например
`node1.example.com`). Архивы лежат в `REMOTE_DIR/<hostname>`, а файлы
называются `<hostname>-YYYY-MM-DD_HH-MM-SS.tar.gz`. После переименования
сервера старые архивы остаются под прежним каталогом и префиксом, поэтому
retention их больше не видит — перенесите и переименуйте их вручную:

```bash
rclone move gdrive:vps-backups/old-name gdrive:vps-backups/node1.example.com
# затем каждый old-name-<date>.tar.gz -> node1.example.com-<date>.tar.gz
```

Либо удалите старые архивы вручную после проверки. Чтобы это не повторялось,
можно зафиксировать имя в `BACKUP_HOST`.

## Ограничения и особенности

- Каждый запуск создаёт **полный** архив; инкрементальности и дедупликации нет.
- Архив не шифруется. Для шифрования используйте rclone crypt remote.
- Согласованность баз данных не гарантируется — это файловый бэкап.
- Нет встроенных уведомлений; статус — код возврата systemd и журнал.
- `TimeoutStartSec=infinity`: зависший rclone блокирует следующий запуск таймера,
  пока служба не будет остановлена вручную.
- Временный архив занимает место в `TEMP_DIR` до успешной загрузки и проверки.
- Один remote и один каталог на хост; retention работает по именам
  `HOST-YYYY-MM-DD_HH-MM-SS.tar.gz`.
- Имя хоста берётся из `hostname` как есть (полное имя, например
  `node1.example.com`), переопределяется `BACKUP_HOST`.
- Требуется root для чтения системных файлов; служба запускается от root.
- CRLF в `config.conf`/`paths.txt` обрабатывается, но в репозитории файлы
  хранятся с LF (см. `.gitattributes`).
- `KEEP_LAST` считает архивы по имени, а не по времени изменения на remote.

## Устранение неполадок

- `Timer is not active` — `systemctl status rclone-vps-backup.timer`,
  `systemd-analyze verify /etc/systemd/system/rclone-vps-backup.timer`.
- `rclone remote is unavailable` — проверьте `sudo rclone lsd <remote>:` и путь
  `RCLONE_CONFIG`.
- `Another backup is already running` — предыдущий запуск ещё идёт; проверьте
  `journalctl -u rclone-vps-backup.service` и lock-файл.
- `Path does not exist` — путь из `paths.txt` отсутствует или указан относительно;
  пути должны быть абсолютными.
- Ошибка `tar` про изменившийся файл — файл менялся во время чтения;
  исключите изменчивые каталоги из `paths.txt`.
