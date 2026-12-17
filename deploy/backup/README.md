# Резервное копирование PostgreSQL (TASK-INF-002, ADR-017)

До этого дамп делался только перед деплоем. Теперь — ежедневно, с контролем,
ротацией и шифрованной копией вне VPS. Цели: потеря не более 24 ч данных (RPO),
восстановление на подготовленном сервере — не дольше 2 ч (RTO).

| Файл | Назначение |
|---|---|
| `backup-db.sh` | дамп + контроль + ротация + внешняя копия; `--check`; `--drill` |
| `evakuaciya-backup.service` / `.timer` | ежедневный запуск в 03:00 МСК |
| `deploy/stand/backup-restore-check.sh` | локальная проверка скрипта (одноразовый PostgreSQL) |

## Что делает одно выполнение

1. Замок (`mkdir`): параллельный запуск исключён, устаревший замок перехватывается.
2. `pg_dump` (plain SQL) → `gzip` во временный файл; проверка: архив цел, есть признак
   завершения pg_dump, в дампе есть данные ключевых таблиц (`_prisma_migrations`,
   `Order`, `Visit`, `ClickEvent`, `BotVisit`), число строк пишется рядом (`.counts`).
3. Атомарная публикация (права 600, каталог 700) и обновление `last_success`.
4. Ротация локальных копий старше `KEEP_LOCAL_DAYS` (последняя не удаляется никогда).
5. Внешняя копия: **только зашифрованная** (`openssl enc aes-256-cbc -pbkdf2`, ключ —
   отдельный файл) в `OFFSITE_DIR/ГОД/МЕСЯЦ/`, с проверкой обратной расшифровкой;
   ротация старше `OFFSITE_KEEP_DAYS`.
6. Сбой дампа → код 2, последняя исправная копия не трогается. Внешняя копия не
   настроена или не удалась → код 3: задание считается **не выполненным**.

Вывод содержит только размеры и числа строк — без содержимого данных.

## Установка на VPS

```bash
cd /root/tow-truck
sudo cp deploy/backup/evakuaciya-backup.service deploy/backup/evakuaciya-backup.timer /etc/systemd/system/
```

`/etc/evakuaciya-backup.env` (права 600, владелец root):

```bash
POSTGRES_USER=postgres
POSTGRES_DB=tow_truck
DB_CONTAINER=tow-truck-db
BACKUP_DIR=/var/backups/evakuaciya
KEEP_LOCAL_DAYS=7
# Выделенная точка монтирования (не подкаталог), обязательна утилита mountpoint.
# Все пути абсолютные. --check проверяет файлы и возраст обеих копий.
OFFSITE_DIR=/mnt/backups-evakuaciya
OFFSITE_KEEP_DAYS=30
ENC_KEY_FILE=/root/.evakuaciya-backup.key      # парольная фраза, хранится отдельно от копий
OFFSITE_REQUIRED=1
# Необязательно: команда оповещения (получает текст в $1). Пример — Telegram:
# NOTIFY_CMD=/root/tow-truck/deploy/backup/notify-telegram.sh
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now evakuaciya-backup.timer
sudo systemctl start evakuaciya-backup.service && journalctl -u evakuaciya-backup -n 20 --no-pager
```

Пока `OFFSITE_DIR` и `ENC_KEY_FILE` не настроены, каждое выполнение завершится кодом 3 —
это сделано намеренно: внешняя копия «заблокирована», а не «выполнена». Журнал и состояние:

```bash
systemctl list-timers evakuaciya-backup.timer
cat /var/lib/evakuaciya-backup/status          # результат и время последней успешной копии
B=/root/tow-truck/deploy/backup/backup-db.sh
$B --check                                    # 0 — копия не старше 24 ч, 5 — устарела
```

Оповещение о сбое: `OnFailure=` в unit или внешний мониторинг вызывает `--check`
(код 5 = последняя успешная копия старше `MAX_AGE_SECONDS`, по умолчанию 24 ч).

## Учебное восстановление (ежемесячно и перед заменой VPS)

```bash
DUMP=$(ls -t /var/backups/evakuaciya/db_*.sql.gz | head -1)
$B --drill "$DUMP" restore_drill
```

Дамп восстанавливается в **изолированную** базу того же сервера, число строк пяти
таблиц сверяется с эталоном из самого дампа (`.counts`), база удаляется. Рабочая БД
не используется: совпадение имени с рабочей базой, существующая база и недопустимое
имя — отказ (код 6). Из ВНЕШНЕЙ копии — сначала расшифровать:

```bash
openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/root/.evakuaciya-backup.key \
  -in /mnt/backups-evakuaciya/2026/12/db_20261217_030000.sql.gz.enc -out /tmp/db.sql.gz
```

**Восстановление рабочей БД из копии — только с явного подтверждения владельца**
(`SKILL_DEVOPS_PROD.md → Защита данных`): остановить приложение, восстановить в пустую
базу, проверить `--drill`-сверкой, переключить `DATABASE_URL`.

## Локальная проверка

```bash
bash deploy/stand/backup-restore-check.sh
```

Поднимяет одноразовый `postgres:16-alpine`, применяет миграции проекта и проходит
все сценарии, включая отказы. Ничего на VPS не делает.
