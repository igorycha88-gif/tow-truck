#!/usr/bin/env bash
# deploy/stand/backup-restore-check.sh — локальная проверка deploy/backup/backup-db.sh
# (TASK-INF-002, ЧТЗ_Стабилизация_прода) на одноразовом PostgreSQL с НАСТОЯЩЕЙ схемой
# проекта (миграции применяются Prisma). Рабочие БД не затрагиваются.
#
#   дамп + контроль → шифрованная внешняя копия (обратная расшифровка) → --check → ротация
#   → замок (живой/устаревший) → сбои (нет БД, нет контейнера) без потери последней копии
#   → внешняя копия не настроена (код 3) → устаревшая копия (код 5)
#   → --drill: восстановление в изолированную БД, сверка строк, отказы небезопасных целей.
#
# Запуск: bash deploy/stand/backup-restore-check.sh   (нужен локальный postgres:16-alpine)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/deploy/backup/backup-db.sh"
PG=evk-backup-stand-pg
PGPORT="${PGPORT:-5439}"
STAND="$(mktemp -d "${TMPDIR:-/tmp}/evk-backup-stand.XXXXXX")"
REAL_DOCKER="$(command -v docker)"
N=0
F=0

pass() { N=$((N + 1)); printf '  ✅ %s\n' "$*"; }
fail() { F=$((F + 1)); printf '  ❌ %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — ожидалось «$2», факт «$3»"; fi; }
perm() { stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" 2>/dev/null; }
sha() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }

cleanup() {
  "$REAL_DOCKER" rm -f "$PG" >/dev/null 2>&1
  [ -n "${SLEEP_PID:-}" ] && kill "$SLEEP_PID" 2>/dev/null
  rm -rf "$STAND"
}
trap cleanup EXIT

lsof -nP -iTCP:"$PGPORT" -sTCP:LISTEN >/dev/null 2>&1 && { echo "порт $PGPORT занят"; exit 2; }
"$REAL_DOCKER" image inspect postgres:16-alpine >/dev/null 2>&1 || { echo "нужен локальный образ postgres:16-alpine"; exit 2; }
[ -x "$SCRIPT" ] || { echo "$SCRIPT не исполняемый (chmod +x)"; exit 2; }

# ─── Одноразовый PostgreSQL с реальной схемой ───────────────────────────
"$REAL_DOCKER" run -d --name "$PG" -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=tow_truck \
  -p "127.0.0.1:${PGPORT}:5432" postgres:16-alpine >/dev/null
for _ in $(seq 1 60); do
  "$REAL_DOCKER" exec "$PG" pg_isready -U postgres -d tow_truck >/dev/null 2>&1 && break
  sleep 0.5
done
( cd "$ROOT" && DATABASE_URL="postgresql://postgres:postgres@127.0.0.1:${PGPORT}/tow_truck" \
    npx prisma migrate deploy >"$STAND/migrate.log" 2>&1 ) \
  || { echo "миграции не применились:"; tail -5 "$STAND/migrate.log"; exit 2; }
pass "миграции проекта применены к одноразовой БД"
"$REAL_DOCKER" exec -i "$PG" psql -U postgres -d tow_truck -q -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
INSERT INTO "Order" (id, name, phone, "addressFrom", "serviceType", "consentAt", "updatedAt") VALUES
  ('order-1', 'Тестовый Клиент', '+79000000001', 'Москва, Тверская 1', 'light_vehicle', now(), now()),
  ('order-2', 'Ещё Один', '+79000000002', 'Химки', 'moto', now(), now());
INSERT INTO "Visit" (id, page, "viewId") VALUES ('visit-1', 'home', 'view-00000001'), ('visit-2', 'politika', 'view-00000002'), ('visit-3', 'home', 'view-00000003');
INSERT INTO "ClickEvent" (id, "eventType", page) VALUES ('click-1', 'click_phone', 'home'), ('click-2', 'service_click', 'home');
INSERT INTO "BotVisit" (id, ts, "botName", vendor, path) VALUES ('bot-1', now(), 'YandexBot', 'yandex', '/'), ('bot-2', now(), 'Googlebot', 'google', '/politika');
SQL
MIGRATIONS="$("$REAL_DOCKER" exec "$PG" psql -U postgres -d tow_truck -Atc 'SELECT count(*) FROM "_prisma_migrations"')"
pass "тестовые строки: Order 2, Visit 3, ClickEvent 2, BotVisit 2, миграций $MIGRATIONS"

BACKUP_DIR="$STAND/backups"; STATE_DIR="$STAND/state"; OFFSITE="$STAND/offsite"
KEY="$STAND/key.txt"; printf 'stand-passphrase-%s\n' "$(openssl rand -hex 16)" > "$KEY"
mkdir -p "$OFFSITE"
mkdir "$STAND/bin"
printf '#!/bin/sh\nexit "${MOUNT_RC:-0}"\n' > "$STAND/bin/mountpoint"
chmod +x "$STAND/bin/mountpoint"
export PATH="$STAND/bin:$PATH"
COMMON=(DB_CONTAINER="$PG" BACKUP_DIR="$BACKUP_DIR" STATE_DIR="$STATE_DIR" LOCK_DIR="$STAND/lock" OFFSITE_DIR="$OFFSITE" ENC_KEY_FILE="$KEY")
run_backup() { env "${COMMON[@]}" "$@" bash "$SCRIPT" backup; }
echo "▶ Дамп, контроль, шифрованная внешняя копия"
OUT="$STAND/t1.log"; run_backup >"$OUT" 2>&1; RC=$?
check "код возврата — 0" 0 "$RC"
DUMP="$(ls "$BACKUP_DIR"/db_*.sql.gz 2>/dev/null | head -n 1)"
[ -n "$DUMP" ] && pass "создан дамп $(basename "$DUMP")" || fail "дамп не создан: $(tail -3 "$OUT" | tr '\n' ' ')"
check "число строк в .counts совпадает с БД (Order=2, Visit=3, ClickEvent=2, BotVisit=2, миграции=$MIGRATIONS)" \
  "_prisma_migrations=$MIGRATIONS Order=2 Visit=3 ClickEvent=2 BotVisit=2" "$(tr '\n' ' ' < "${DUMP%.sql.gz}.counts" | sed 's/ $//')"
check "права дампа 600" 600 "$(perm "$DUMP")"
check "права каталога копий 700" 700 "$(perm "$BACKUP_DIR")"
check "нет временных файлов после публикации" 0 "$(ls -a "$BACKUP_DIR" | grep -c '\.tmp' || true)"
check "status: result=OK" "result=OK" "$(grep '^result=' "$STATE_DIR/status")"
ENC="$(ls "$OFFSITE"/*/*/*.sql.gz.enc 2>/dev/null | head -n 1)"
[ -n "$ENC" ] && pass "внешняя копия создана: ${ENC#$OFFSITE/}" || fail "внешняя копия не создана"
if [ -n "$ENC" ]; then
  openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$KEY" -in "$ENC" -out "$STAND/decrypted.gz" 2>/dev/null
  check "расшифрованная внешняя копия побайтово = оригиналу" "$(sha "$DUMP")" "$(sha "$STAND/decrypted.gz")"
  printf 'wrong-key\n' > "$STAND/wrong.txt"
  if openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$STAND/wrong.txt" -in "$ENC" -out /dev/null 2>/dev/null; then fail "внешняя копия расшифровывается неверным ключом"; else pass "без ключа внешняя копия не читается"; fi
fi
PII_HITS="$(grep -cE 'Тестовый Клиент|7900000000|Тверская' "$OUT" || true)"
check "в журнале нет персональных данных (только размеры и счётчики)" 0 "$PII_HITS"
env "${COMMON[@]}" bash "$SCRIPT" --check >"$STAND/check.log" 2>&1; RC=$?
check "--check: код 0, копия свежая" "0:$(cut -c1-3 "$STAND/check.log")" "$RC:$(cut -c1-3 "$STAND/check.log")"
cp "$STATE_DIR/offsite_last_success" "$STAND/epoch"
echo 1 > "$STATE_DIR/offsite_last_success"
env "${COMMON[@]}" bash "$SCRIPT" --check >/dev/null
check "нет свежей внешней копии" 5 "$?"
cp "$STAND/epoch" "$STATE_DIR/offsite_last_success"
printf '#!/bin/sh\nexit 1\n' > "$STAND/bin/mv"
chmod +x "$STAND/bin/mv"
cp "$STATE_DIR/last_success.file" "$STAND/before"
run_backup >"$STAND/mv.log" 2>&1
check "ошибка публикации" 2 "$?"
rm "$STAND/bin/mv"
cmp -s "$STATE_DIR/last_success.file" "$STAND/before"
check "отметка не изменилась" 0 "$?"

echo "▶ Ротация локальных копий"
OLD_TS="$(date -v-10d '+%Y%m%d%H%M' 2>/dev/null || date -d '-10 days' '+%Y%m%d%H%M')"
sleep 1
for i in 1 2 3; do printf 'x' | gzip > "$BACKUP_DIR/db_2000010${i}_000000.sql.gz"; touch -t "$OLD_TS" "$BACKUP_DIR/db_2000010${i}_000000.sql.gz"; done
run_backup >"$STAND/t4.log" 2>&1; RC=$?
check "повторный бэкап — код 0" 0 "$RC"
check "копии старше 7 дней удалены" 0 "$(ls "$BACKUP_DIR"/db_2000*.sql.gz 2>/dev/null | wc -l | tr -d ' ')"
check "свежие копии сохранены (2 дампа)" 2 "$(ls "$BACKUP_DIR"/db_*.sql.gz | wc -l | tr -d ' ')"
check "последняя копия — самая новая" "$(ls -t "$BACKUP_DIR"/db_*.sql.gz | head -n 1 | xargs basename)" "$(basename "$(ls "$BACKUP_DIR"/db_*.sql.gz | tail -n 1)")"

echo "▶ Замок параллельного запуска"
sleep 60 & SLEEP_PID=$!
mkdir -p "$STAND/lock"; printf '%s\n' "$SLEEP_PID" > "$STAND/lock/pid"
run_backup >"$STAND/t5.log" 2>&1; RC=$?
check "при живом владельце замка — код 4" 4 "$RC"
check "число дампов не изменилось" 2 "$(ls "$BACKUP_DIR"/db_*.sql.gz | wc -l | tr -d ' ')"
printf '99999999\n' > "$STAND/lock/pid"
run_backup >"$STAND/t5b.log" 2>&1; RC=$?
check "устаревший замок (процесса нет) перехвачен — код 0" 0 "$RC"
check "замок снят после завершения" 0 "$([ -d "$STAND/lock" ] && echo 1 || echo 0)"

echo "▶ Сбои: последняя исправная копия не теряется"
LAST_GOOD="$(cat "$STATE_DIR/last_success")"; COUNT_BEFORE="$(ls "$BACKUP_DIR"/db_*.sql.gz | wc -l | tr -d ' ')"
run_backup POSTGRES_DB=does_not_exist >"$STAND/t6.log" 2>&1; RC=$?
check "несуществующая БД — код 2" 2 "$RC"
check "журнал: причина сбоя pg_dump" 1 "$(grep -c 'pg_dump завершился с ошибкой' "$STAND/t6.log")"
check "last_success не сдвинулся" "$LAST_GOOD" "$(cat "$STATE_DIR/last_success")"
check "частичный файл не опубликован" "$COUNT_BEFORE" "$(ls "$BACKUP_DIR"/db_*.sql.gz | wc -l | tr -d ' ')"
check "нет остатков .tmp" 0 "$(ls -a "$BACKUP_DIR" | grep -c '\.tmp' || true)"
run_backup DB_CONTAINER=evk-no-such-container >"$STAND/t7.log" 2>&1; RC=$?
check "контейнер БД недоступен — код 2" 2 "$RC"
check "после двух сбоев исправные копии на месте" "$COUNT_BEFORE" "$(ls "$BACKUP_DIR"/db_*.sql.gz | wc -l | tr -d ' ')"

echo "▶ Внешняя копия не настроена — «заблокировано», а не «выполнено»"
OFFSITE_EPOCH="$(cat "$STATE_DIR/offsite_last_success")"
run_backup OFFSITE_DIR= >"$STAND/t8.log" 2>&1; RC=$?
check "без OFFSITE_DIR — код 3" 3 "$RC"
check "локальная копия при этом создана" 1 "$(grep -c 'LOCAL OK' "$STAND/t8.log")"
check "status: result=OFFSITE_BLOCKED" "result=OFFSITE_BLOCKED" "$(grep '^result=' "$STATE_DIR/status")"
check "offsite_last_success не обновился" "$OFFSITE_EPOCH" "$(cat "$STATE_DIR/offsite_last_success")"
run_backup ENC_KEY_FILE= >"$STAND/t8b.log" 2>&1; RC=$?
check "без ключа шифрования — код 3 (ПД наружу не уходят)" 3 "$RC"
# T1 + ротация + захват устаревшего замка = 3 внешние копии; сбои их не добавляют.
check "сбой внешней копии не дал новых .enc" 3 "$(ls "$OFFSITE"/*/*/*.sql.gz.enc | wc -l | tr -d ' ')"


echo "▶ --check: устаревшая копия"
sleep 1
env "${COMMON[@]}" MAX_AGE_SECONDS=0 bash "$SCRIPT" --check >"$STAND/c2.log" 2>&1; RC=$?
check "лимит 0 с → код 5, STALE" "5:STALE" "$RC:$(cut -c1-5 "$STAND/c2.log")"
env "${COMMON[@]}" STATE_DIR="$STAND/empty-state" bash "$SCRIPT" --check >"$STAND/c3.log" 2>&1; RC=$?
check "копий никогда не было → код 5" 5 "$RC"

echo "▶ Учебное восстановление (--drill)"
mkdir "$STAND/unmounted"
run_backup OFFSITE_DIR="$STAND/unmounted" MOUNT_RC=1 >"$STAND/mount.log" 2>&1
check "отключён диск" 3 "$?"
check "на локальный диск не записано" "" "$(ls -A "$STAND/unmounted")"
env "${COMMON[@]}" bash "$SCRIPT" --drill "$DUMP" restore_check >"$STAND/d1.log" 2>&1; RC=$?
check "--drill в изолированную БД — код 0" 0 "$RC"
check "все 5 таблиц сверены с дампом" 5 "$(grep -c 'совпадает с дампом' "$STAND/d1.log")"
check "DRILL OK в журнале" 1 "$(grep -c 'DRILL OK' "$STAND/d1.log")"
check "учебная БД удалена после проверки" 0 "$("$REAL_DOCKER" exec "$PG" psql -U postgres -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='restore_check'")"
env "${COMMON[@]}" bash "$SCRIPT" --drill "$DUMP" restore_keep --keep >"$STAND/d2.log" 2>&1; RC=$?
check "--keep: код 0" 0 "$RC"
check "--keep: учебная БД оставлена" 1 "$("$REAL_DOCKER" exec "$PG" psql -U postgres -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='restore_keep'")"
check "в восстановленной БД заявки на месте" 2 "$("$REAL_DOCKER" exec "$PG" psql -U postgres -d restore_keep -Atc 'SELECT count(*) FROM "Order"')"
"$REAL_DOCKER" exec "$PG" psql -U postgres -d postgres -qc 'DROP DATABASE restore_keep' >/dev/null
env "${COMMON[@]}" bash "$SCRIPT" --drill "$DUMP" tow_truck >"$STAND/d3.log" 2>&1; RC=$?
check "ОТКАЗ: цель совпадает с рабочей БД — код 6" 6 "$RC"
env "${COMMON[@]}" bash "$SCRIPT" --drill "$DUMP" postgres >"$STAND/d4.log" 2>&1; RC=$?
check "ОТКАЗ: существующая БД — код 6" 6 "$RC"
env "${COMMON[@]}" bash "$SCRIPT" --drill "$DUMP" 'bad;name' >"$STAND/d5.log" 2>&1; RC=$?
check "ОТКАЗ: недопустимое имя БД — код 6" 6 "$RC"
head -c 1500 "$DUMP" > "$STAND/truncated.sql.gz"
env "${COMMON[@]}" bash "$SCRIPT" --drill "$STAND/truncated.sql.gz" restore_trunc >"$STAND/d6.log" 2>&1; RC=$?
check "повреждённый дамп не проходит проверку — код 6" 6 "$RC"
check "после неудачного восстановления мусорных БД нет" 0 "$("$REAL_DOCKER" exec "$PG" psql -U postgres -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname LIKE 'restore_%'")"

printf '\n══ Итог проверки бэкапа: ✅ %d  ❌ %d ══\n' "$N" "$F"
[ "$F" = 0 ]
