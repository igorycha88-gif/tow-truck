#!/usr/bin/env bash
# deploy/backup/backup-db.sh — резервное копирование PostgreSQL «Эвакуация»
# (ADR-017, TASK-INF-002). До этого дамп делался только перед деплоем.
#
#   backup-db.sh                        дамп → контроль → ротация → шифрованная копия вне VPS
#   backup-db.sh --check                0 — последняя успешная копия не старше MAX_AGE_SECONDS
#   backup-db.sh --drill ФАЙЛ БД [--keep]
#                                       учебное восстановление в ИЗОЛИРОВАННУЮ базу того же
#                                       сервера со сверкой числа строк (рабочая БД не трогается)
#
# Гарантии:
#   - дамп публикуется атомарно только после контроля (gzip цел, признак завершения
#     pg_dump, наличие данных ключевых таблиц; число строк пишется рядом — .counts);
#   - сбой даёт ненулевой код выхода и НЕ удаляет последнюю исправную копию;
#   - параллельный запуск исключён (mkdir-замок с проверкой устаревания);
#   - внешняя копия отправляется только в зашифрованном виде (персональные данные,
#     152-ФЗ) и проверяется обратной расшифровкой; без настройки внешней копии задание
#     завершается кодом 3 — «заблокировано», а не «выполнено»;
#   - в журнал попадают только размеры и числа строк, без содержимого данных.
#
# Коды выхода: 0 ок · 1 использование · 2 сбой дампа · 3 внешняя копия не настроена/сбой
#              4 уже выполняется · 5 --check: копия устарела/отсутствует · 6 --drill не прошёл
# Переносим без GNU-утилит (работает и на macOS — для локальной проверки).

set -euo pipefail

CONFIG_FILE="${CONFIG_FILE:-/etc/evakuaciya-backup.env}"
# shellcheck disable=SC1090
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

PROJECT_DIR="${PROJECT_DIR:-/root/tow-truck}"
DB_CONTAINER="${DB_CONTAINER:-tow-truck-db}"
PGUSER_="${POSTGRES_USER:-postgres}"
PGDATABASE="${POSTGRES_DB:-tow_truck}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/evakuaciya}"
STATE_DIR="${STATE_DIR:-/var/lib/evakuaciya-backup}"
KEEP_LOCAL_DAYS="${KEEP_LOCAL_DAYS:-7}"
MAX_AGE_SECONDS="${MAX_AGE_SECONDS:-86400}"
# Внешнее хранилище: каталог, смонтированный на VPS (sshfs/rclone mount/сетевой диск).
OFFSITE_DIR="${OFFSITE_DIR:-}"
OFFSITE_KEEP_DAYS="${OFFSITE_KEEP_DAYS:-30}"
# Ключ шифрования внешних копий (файл с парольной фразой), хранится ОТДЕЛЬНО от копий.
ENC_KEY_FILE="${ENC_KEY_FILE:-}"
OFFSITE_REQUIRED="${OFFSITE_REQUIRED:-1}"
# Таблицы, наличие и число строк которых проверяется (дамп → восстановление).
CHECK_TABLES="${CHECK_TABLES:-_prisma_migrations Order Visit ClickEvent BotVisit}"
LOCK_DIR="${LOCK_DIR:-/run/evakuaciya-backup.lock}"
NOTIFY_CMD="${NOTIFY_CMD:-}"   # необязательно: команда, получающая текст оповещения в $1

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit "${2:-2}"; }
notify() { if [ -n "$NOTIFY_CMD" ]; then $NOTIFY_CMD "$1" >/dev/null 2>&1 || true; fi; }
sha256() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
now() { date +%s; }

psql_db() { # $1 база, остальные аргументы — psql
  local db="$1"; shift
  docker exec -i "$DB_CONTAINER" psql -U "$PGUSER_" -d "$db" -At -v ON_ERROR_STOP=1 "$@"
}

# Число строк данных таблицы, взятое ИЗ САМОГО дампа (блок COPY … FROM stdin до «\.»).
# Точный эталон для сверки после восстановления. Пусто — таблицы в дампе нет.
dump_table_count() { # $1 файл дампа (.sql.gz), $2 таблица
  gzip -dc "$1" | awk -v t="$2" '
    index($0, "COPY public.\"" t "\" (") == 1 || index($0, "COPY public." t " (") == 1 { in_copy = 1; next }
    in_copy && $0 == "\\." { print n + 0; in_copy = 0 }
    in_copy { n++ }'
}

acquire_lock() {
  umask 077
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK_DIR/pid"
    return 0
  fi
  local pid
  pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  # Устаревший замок: процесс-владелец больше не существует.
  if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
    rm -rf "$LOCK_DIR"
    acquire_lock
    return
  fi
  log "ERROR: копирование уже выполняется (pid=${pid:-неизвестен})"
  exit 4
}

# Дата из epoch в ISO (UTC): GNU date -d @… или BSD date -r ….
iso_epoch() {
  local e="$1" out
  if [ "$(date -u -d '@0' '+%s' 2>/dev/null || true)" = "0" ]; then
    out="$(date -u -d "@${e}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
  else
    out="$(date -r "$e" -u '+%Y-%m-%d %H:%M:%S' 2>/dev/null || true)"
  fi
  printf '%s' "${out:-never}"
}

write_status() { # $1 итог, $2 детали
  local last
  last="$(cat "$STATE_DIR/last_success" 2>/dev/null || echo 0)"
  printf 'result=%s\nlast_success_epoch=%s\nlast_success_iso=%s\n%s\n' \
    "$1" "$last" "$(iso_epoch "$last")" "$2" > "$STATE_DIR/status"
  chmod 600 "$STATE_DIR/status"
}

rotate_local() { # $1 — имя последней успешной копии (не удаляется никогда)
  find "$BACKUP_DIR" -maxdepth 1 -type f -name 'db_*.sql.gz' -mtime +"$KEEP_LOCAL_DAYS" ! -name "$1" 2>/dev/null \
    | while read -r old; do
        rm -f "$old" "${old%.sql.gz}.counts"
        log "Ротация: удалена локальная копия старше ${KEEP_LOCAL_DAYS} дн.: $(basename "$old")"
      done
}

offsite_copy() ( # Удерживаем смонтированную ФС как cwd до конца публикации.
  if [ -z "$OFFSITE_DIR" ]; then
    log "OFFSITE BLOCKED: OFFSITE_DIR не задан — копия вне VPS НЕ создана (заблокировано до выбора хранилища)"
    return 3
  fi
  if [ -z "$ENC_KEY_FILE" ] || [ ! -s "$ENC_KEY_FILE" ]; then
    log "OFFSITE BLOCKED: ENC_KEY_FILE не задан — без шифрования персональные данные наружу не отправляются (152-ФЗ)"
    return 3
  fi
  local base dest encrypted
  cd "$OFFSITE_DIR" && mountpoint -q . || { log "OFFSITE BLOCKED: нет монтирования"; return 3; }
  base="$(basename "$1" .sql.gz)"
  dest="./$(date +%Y/%m)"
  mkdir -p "$dest" && chmod 700 "$dest" || return 3
  encrypted="${dest}/${base}.sql.gz.enc"
  trap 'rm -f "$encrypted.tmp" "$dest/$base.counts.tmp"' EXIT
  umask 077
  openssl enc -aes-256-cbc -pbkdf2 -salt -in "$1" -out "$encrypted.tmp" -pass "file:${ENC_KEY_FILE}" || return 3
  cp "${1%.sql.gz}.counts" "${dest}/${base}.counts.tmp" || return 3
  # Контроль: расшифрованная внешняя копия побайтово совпадает с оригиналом.
  if ! openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:${ENC_KEY_FILE}" -in "$encrypted.tmp" | cmp -s - "$1"; then
    log "OFFSITE ERROR: расшифрованная копия отличается от оригинала"
    return 3
  fi
  mv "$dest/$base.counts.tmp" "$dest/$base.counts" && mv "$encrypted.tmp" "$encrypted" || return 3
  find . -maxdepth 3 -type f \( -name 'db_*.sql.gz.enc' -o -name 'db_*.counts' \) -mtime +"$OFFSITE_KEEP_DAYS" -delete || return 3
  record_success offsite_last_success "${encrypted#./}" || return 3
  log "OFFSITE OK: ${dest}/${base}.sql.gz.enc ($(wc -c < "${dest}/${base}.sql.gz.enc" | tr -d ' ') байт, шифрование aes-256-cbc/pbkdf2)"
  return 0
)

record_success() {
  printf '%s\n' "$2" > "$STATE_DIR/$1.file.tmp" &&
    now > "$STATE_DIR/$1.tmp" &&
    mv "$STATE_DIR/$1.file.tmp" "$STATE_DIR/$1.file" &&
    mv "$STATE_DIR/$1.tmp" "$STATE_DIR/$1"
}

finish_backup() {
  local rc=$?
  if [ -n "${tmp:-}" ]; then rm -f "$tmp" "$tmp.err" "$tmp.counts" || true; fi
  rm -rf "$LOCK_DIR"
  if [ "$rc" != 0 ]; then notify "Эвакуация: бэкап БД завершился с кодом ${rc} (journalctl -u evakuaciya-backup)"; fi
}

do_backup() {
  acquire_lock
  tmp=""
  trap finish_backup EXIT
  umask 077
  mkdir -p "$BACKUP_DIR" "$STATE_DIR"
  chmod 700 "$BACKUP_DIR" "$STATE_DIR"

  local stamp name final counts t n size
  stamp="$(date +%Y%m%d_%H%M%S)"
  name="db_${stamp}"
  tmp="${BACKUP_DIR}/.${name}.sql.gz.tmp"
  final="${BACKUP_DIR}/${name}.sql.gz"
  # Имя с точностью до секунды: повторный запуск в ту же секунду не должен затирать
  # уже созданную копию — такому дампу добавляется pid.
  if [ -e "$final" ]; then
    name="${name}_$$"
    tmp="${BACKUP_DIR}/.${name}.sql.gz.tmp"
    final="${BACKUP_DIR}/${name}.sql.gz"
  fi
  counts="$tmp.counts"

  log "Дамп ${PGDATABASE} (${DB_CONTAINER}) → ${final}"
  if ! docker exec "$DB_CONTAINER" pg_dump -U "$PGUSER_" -d "$PGDATABASE" --no-owner --no-privileges 2>"${tmp}.err" | gzip -6 > "$tmp"; then
    log "ERROR: pg_dump завершился с ошибкой: $(head -c 300 "${tmp}.err" 2>/dev/null | tr '\n' ' ')"
    rm -f "$tmp" "${tmp}.err"
    return 2
  fi
  rm -f "${tmp}.err"
  [ -s "$tmp" ] || { log "ERROR: дамп пустой"; rm -f "$tmp"; return 2; }
  gzip -t "$tmp" 2>/dev/null || { log "ERROR: архив дампа повреждён (gzip -t)"; rm -f "$tmp"; return 2; }
  if [ "$(gzip -dc "$tmp" | tail -n 25 | grep -c 'PostgreSQL database dump complete')" != "1" ]; then
    log "ERROR: в дампе нет признака завершения pg_dump"
    rm -f "$tmp"
    return 2
  fi
  : > "$counts"
  for t in $CHECK_TABLES; do
    n="$(dump_table_count "$tmp" "$t")"
    [ -n "$n" ] || { log "ERROR: в дампе нет данных таблицы ${t} (схема изменилась?)"; rm -f "$tmp" "$counts"; return 2; }
    printf '%s=%s\n' "$t" "$n" >> "$counts"
  done

  chmod 600 "$tmp" "$counts" || return 2
  mv "$counts" "${final%.sql.gz}.counts" || return 2
  if ! mv "$tmp" "$final" || [ ! -s "$final" ]; then
    rm -f "${final%.sql.gz}.counts"
    log "ERROR: публикация дампа не удалась"
    return 2
  fi
  size="$(wc -c < "$final" | tr -d ' ')"
  record_success last_success "$(basename "$final")" || return 2
  log "LOCAL OK: $(basename "$final") (${size} байт); строк: $(tr '\n' ' ' < "${final%.sql.gz}.counts")"
  rotate_local "$(basename "$final")"

  if offsite_copy "$final"; then
    write_status OK "offsite=ok"
    log "BACKUP OK"
    return 0
  fi
  write_status OFFSITE_BLOCKED "offsite=blocked"
  log "BACKUP: локальная копия готова; внешняя копия НЕ выполнена (код 3)"
  notify "Эвакуация: локальный бэкап БД создан, внешняя копия НЕ создана (не настроено или сбой) — ${final}"
  return 3
}

fresh() {
  local last age file
  last="$(cat "$STATE_DIR/$1" 2>/dev/null)" || return 1
  file="$(cat "$STATE_DIR/$1.file" 2>/dev/null)" || return 1
  [[ "$last" =~ ^[0-9]+$ ]] && [ -f "$2/$file" ] && [ -s "$2/$file" ] || return 1
  age=$(( $(now) - last ))
  [ "$age" -ge 0 ] && [ "$age" -le "$MAX_AGE_SECONDS" ]
}

do_check() {
  fresh last_success "$BACKUP_DIR" || { echo "STALE: локальная копия"; return 5; }
  if [ "$OFFSITE_REQUIRED" = 1 ]; then
    [ -n "$OFFSITE_DIR" ] && mountpoint -q "$OFFSITE_DIR" && fresh offsite_last_success "$OFFSITE_DIR" ||
      { echo "STALE: внешняя копия"; return 5; }
  fi
  echo "OK: требуемые копии доступны и не старше ${MAX_AGE_SECONDS} с"
}

do_drill() { # $1 файл дампа, $2 имя изолированной БД, $3 — keep|drop
  local dump="$1" target="$2" mode="${3:-drop}" t expected actual errors=0 err
  [ -f "$dump" ] || die "файл дампа не найден: $dump" 6
  printf '%s' "$target" | grep -qE '^[A-Za-z0-9_]{1,40}$' || die "имя учебной БД: только латиница, цифры, _ (получено: $target)" 6
  [ "$target" != "$PGDATABASE" ] || die "ОТКАЗ: учебная БД совпадает с рабочей (${PGDATABASE})" 6
  if [ -n "$(psql_db postgres -c "SELECT 1 FROM pg_database WHERE datname = '${target}'" 2>/dev/null || true)" ]; then
    die "ОТКАЗ: база ${target} уже существует — учебное восстановление не перезаписывает существующие БД" 6
  fi
  err="$(mktemp)"
  log "DRILL: восстановление $(basename "$dump") → изолированная БД ${target}"
  psql_db postgres -c "CREATE DATABASE \"${target}\"" >/dev/null 2>"$err" || die "CREATE DATABASE: $(head -c 200 "$err")" 6
  if ! gzip -dc "$dump" | docker exec -i "$DB_CONTAINER" psql -U "$PGUSER_" -d "$target" -q -v ON_ERROR_STOP=1 > /dev/null 2>"$err"; then
    log "DRILL ERROR: восстановление прервалось: $(head -c 300 "$err" | tr '\n' ' ')"
    psql_db postgres -c "DROP DATABASE \"${target}\"" >/dev/null 2>&1 || true
    rm -f "$err"
    exit 6
  fi
  for t in $CHECK_TABLES; do
    if [ -f "${dump%.sql.gz}.counts" ]; then
      expected="$(grep "^${t}=" "${dump%.sql.gz}.counts" | cut -d= -f2)"
    else
      expected="$(dump_table_count "$dump" "$t")"
    fi
    actual="$(psql_db "$target" -c "SELECT count(*) FROM public.\"${t}\"" 2>/dev/null || echo ERR)"
    if [ "$expected" = "$actual" ]; then
      log "DRILL: ${t} — ${actual} строк (совпадает с дампом)"
    else
      log "DRILL MISMATCH: ${t} — в дампе ${expected:-?}, восстановлено ${actual}"
      errors=$((errors + 1))
    fi
  done
  local migrations
  migrations="$(psql_db "$target" -c 'SELECT count(*) FROM "_prisma_migrations" WHERE finished_at IS NOT NULL' 2>/dev/null || echo ERR)"
  if [ "$migrations" != "ERR" ] && [ -n "$migrations" ]; then
    log "DRILL: применённых миграций в восстановленной БД — ${migrations}"
  else
    log "DRILL ERROR: таблица миграций _prisma_migrations не восстановилась"
    errors=$((errors + 1))
  fi
  if [ "$mode" = "keep" ]; then
    log "DRILL: база ${target} оставлена (--keep)"
  else
    psql_db postgres -c "DROP DATABASE \"${target}\"" >/dev/null 2>&1 || true
  fi
  rm -f "$err"
  if [ "$errors" = 0 ]; then log "DRILL OK"; return 0; fi
  notify "Эвакуация: учебное восстановление бэкапа НЕ прошло (${errors} расхождений) — $(basename "$dump")"
  return 6
}

case "${1:-backup}" in
  backup) do_backup ;;
  --check) do_check ;;
  --drill) shift; dump="${1:-}"; target="${2:-}"; mode="${3:---drop}"; [ -n "$dump" ] && [ -n "$target" ] || die "--drill ФАЙЛ БД [--keep|--drop]" 1; do_drill "$dump" "$target" "${mode#--}" ;;
  -h|--help|help) sed -n '2,24p' "$0"; exit 0 ;;
  *) die "неизвестная команда: $1 (backup | --check | --drill)" 1 ;;
esac
