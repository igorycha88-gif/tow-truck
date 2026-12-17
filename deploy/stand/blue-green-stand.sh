#!/usr/bin/env bash
# deploy/stand/blue-green-stand.sh — локальный стенд Blue-Green деплоя (TASK-INF-004,
# ЧТЗ_Стабилизация_прода). Прогоняет deploy/blue-green-deploy.sh на настоящем Docker
# Engine с локальным registry и nginx, воспроизводя аварийные сценарии:
#
#   A. :latest сдвинулся на версию с db=down → GREEN не допущен до трафика,
#      работающий BLUE не тронут (тот же контейнер), тег :rollback → прежний образ.
#   B. После остановки BLUE новый BLUE не стартует → поднят ПРЕЖНИЙ образ ПО ID
#      (не по тегу :latest, который уже указывает на новую версию), простоев нет.
#   C. Возврат прежнего образа тоже невозможен → трафик остаётся на GREEN
#      (последняя работоспособная сторона), nginx не переключён на мёртвый порт.
#   D. Успех: BLUE = новая версия, nginx → BLUE, GREEN убран, :rollback сохранён.
#   E. Перед деплоем остался только GREEN → раскладка восстановлена до переключений.
#
# Запуск (Docker Desktop, из корня проекта):   bash deploy/stand/blue-green-stand.sh
# Сценарии B/C имитируют сбой запуска shim'ом docker (deploy/stand/README.md).
# Стенд не ходит в сеть: нужен только локальный образ nginx:1.24-alpine (фейковое
# приложение собрано на нём); `docker pull` — no-op через shim, сдвиг тега :latest
# эмулируется локальным перетегированием (тот же эффект: в момент отката тег уже
# указывает на новый образ).

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY="$ROOT/deploy/blue-green-deploy.sh"
STAND="$(mktemp -d "${TMPDIR:-/tmp}/evk-bg-stand.XXXXXX")"
BLUE_PORT="${BLUE_PORT:-3101}"
GREEN_PORT="${GREEN_PORT:-3103}"
NGINX_PORT="${NGINX_PORT:-3109}"
REG="evk-stand-app"
NET=evk-bg-net
BLUE=evk-bg-blue
GREEN=evk-bg-green
NGX=evk-bg-nginx
REAL_DOCKER="$(command -v docker)"
POLLER=""
PASS=0
FAIL=0
CUR_FAILS=0

say()  { printf '   %s\n' "$*"; }
pass() { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); CUR_FAILS=$((CUR_FAILS + 1)); printf '  ❌ %s\n' "$*"; }
check() { # $1 описание, $2 ожидаемо, $3 фактически
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — ожидалось «$2», факт «$3»"; fi
}
diagnostics() { # журнал последнего деплоя и сбои опроса — только для сценариев с ошибками
  echo "  ── журнал последнего деплоя ──"
  tail -n 40 "$STAND/last-deploy.log" 2>/dev/null | sed 's/^/  │ /'
  if [ -s "$STAND/poll.log" ]; then echo "  ── сбои опроса трафика через nginx ──"; head -n 12 "$STAND/poll.log" | sed 's/^/  │ /'; fi
}
scenario() {
  [ "$CUR_FAILS" -gt 0 ] && diagnostics
  CUR_FAILS=0
  printf '\n▶ Сценарий %s\n' "$*"
}

cleanup() {
  [ -n "$POLLER" ] && { kill "$POLLER" 2>/dev/null; wait "$POLLER" 2>/dev/null; }
  "$REAL_DOCKER" rm -f "$BLUE" "$GREEN" "$NGX" >/dev/null 2>&1
  "$REAL_DOCKER" network rm "$NET" >/dev/null 2>&1
  "$REAL_DOCKER" rmi -f "$BLUE:rollback" >/dev/null 2>&1
  for v in v1 v2-dbdown v3 v4 latest; do "$REAL_DOCKER" rmi -f "$REG:$v" >/dev/null 2>&1; done
  rm -rf "$STAND"
}
trap cleanup EXIT

free_port() { ! lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 || { echo "порт $1 занят"; exit 2; }; }
free_port "$BLUE_PORT"; free_port "$GREEN_PORT"; free_port "$NGINX_PORT"
[ -x "$DEPLOY" ] || { echo "$DEPLOY не исполняемый (chmod +x)"; exit 2; }
bash -n "$DEPLOY" || exit 2
"$REAL_DOCKER" image inspect nginx:1.24-alpine >/dev/null 2>&1 || { echo "нужен локальный образ nginx:1.24-alpine (docker pull nginx:1.24-alpine)"; exit 2; }

# ─── Стенд: фейковое приложение, nginx ──────────────────────────────────
mkdir -p "$STAND/app" "$STAND/bin" "$STAND/logs"
: > "$STAND/.env"
# Фейковое приложение стенда: nginx отдаёт /api/health той же формы, что «Эвакуация»
# (status/version/port/db/redis); остальные пути — 200 HTML. Шаблон заполняется
# envsubst официального entrypoint nginx (переменные экспортированы в 10-app-env.envsh).
cat > "$STAND/app/Dockerfile" <<'EOF'
FROM nginx:1.24-alpine
ARG APP_VERSION=dev
ARG DB_STATE=up
ENV APP_VERSION=$APP_VERSION DB_STATE=$DB_STATE PORT=3000
COPY 10-app-env.envsh /docker-entrypoint.d/10-app-env.envsh
COPY default.conf.template /etc/nginx/templates/default.conf.template
RUN rm -f /etc/nginx/conf.d/default.conf && chmod +x /docker-entrypoint.d/10-app-env.envsh
HEALTHCHECK --interval=1s --timeout=2s --start-period=2s --retries=10 CMD wget -qO- http://127.0.0.1:${PORT}/api/health >/dev/null 2>&1 || exit 1
EOF
cat > "$STAND/app/10-app-env.envsh" <<'EOF'
#!/bin/sh
# Код и статус health зависят от DB_STATE (up → 200/ok, иначе 503/degraded).
if [ "$DB_STATE" = "up" ]; then export HEALTH_CODE=200 HEALTH_STATUS=ok; else export HEALTH_CODE=503 HEALTH_STATUS=degraded; fi
EOF
cat > "$STAND/app/default.conf.template" <<'EOF'
server {
    listen ${PORT};
    location = /api/health {
        default_type application/json;
        return ${HEALTH_CODE} '{"status":"${HEALTH_STATUS}","version":"${APP_VERSION}","port":${PORT},"db":"${DB_STATE}","redis":"up","timestamp":"2026-01-01T00:00:00.000Z"}';
    }
    location / {
        default_type text/html;
        return 200 '<!doctype html><html><head><title>${APP_VERSION}</title></head><body><h1>${APP_VERSION}</h1></body></html>';
    }
}
EOF
# Shim docker: всё — настоящему docker, `docker pull` — no-op (образы локальны), а
# `docker run`, аргументы которого содержат ВСЕ подстроки FAIL_IF_CONTAINS (через |),
# падает — имитация сбоя запуска контейнера.
cat > "$STAND/bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "pull" ]; then exit 0; fi
if [[ "\${FAIL_RELOAD:-}" == yes && "\$*" == "exec $NGX nginx -s reload" ]] &&
   grep -q ":$BLUE_PORT;" "$STAND/upstream.conf"; then exit 1; fi
if [ "\${1:-}" = ps ]; then "$REAL_DOCKER" "\$@"; echo evk-bg-no-db; exit; fi
if [ "\${1:-}" = exec ] && [ "\$2" = evk-bg-no-db ]; then
  [ "\${FAIL_DUMP:-}" != yes ] || exit 1
  echo '-- PostgreSQL database dump complete'
  exit
fi
if [ "\${1:-}" = exec ] && [ "\${3:-}" = node ]; then exec "$REAL_DOCKER" exec "\$2" printenv APP_VERSION; fi
if [ "\${1:-}" = "run" ] && [ -n "\${FAIL_IF_CONTAINS:-}" ]; then
  joined="\$*"; hit=1
  IFS='|' read -ra pats <<<"\$FAIL_IF_CONTAINS"
  for p in "\${pats[@]}"; do [[ "\$joined" == *"\$p"* ]] || hit=0; done
  if [ "\$hit" = 1 ]; then echo "docker: Error response from daemon: stand shim — simulated docker run failure" >&2; exit 125; fi
fi
exec "$REAL_DOCKER" "\$@"
EOF
chmod +x "$STAND/bin/docker"
cat > "$STAND/bin/curl" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == */politika && "\${FAIL_PAGE:-}" == yes ]] &&
   "$(command -v curl)" -s http://localhost:${NGINX_PORT}/api/health | grep -q '"version":"v3","port":${BLUE_PORT}'; then
  echo 500
  exit
fi
exec "$(command -v curl)" "\$@"
EOF
chmod +x "$STAND/bin/curl"

upstream_blue() {
  printf 'upstream app {\n    server app-%s:%s;\n    keepalive 32;\n}\n' "$BLUE_PORT" "$BLUE_PORT" > "$STAND/upstream.conf"
  "$REAL_DOCKER" exec "$NGX" nginx -s reload >/dev/null 2>&1
}
json_field() { grep -oE "\"$2\":\"[^\"]*\"" <<<"$1" | head -n 1 | cut -d'"' -f4; }
json_port()   { grep -oE "\"port\":[0-9]+" <<<"$1" | head -n 1 | cut -d: -f2; }
via_nginx()   { curl -s --max-time 5 "http://localhost:${NGINX_PORT}/api/health" || true; }
blue_health() { curl -s --max-time 3 "http://127.0.0.1:${BLUE_PORT}/api/health" || true; }
# Канонический ID образа (по тегу, sha256:… или ID контейнера) — для сравнения.
canonical_id() { "$REAL_DOCKER" image inspect -f '{{.Id}}' "$1" 2>/dev/null || echo none; }
blue_id()     { "$REAL_DOCKER" inspect -f '{{.Image}}' "$BLUE" 2>/dev/null | { read -r id; canonical_id "${id:-none}"; } ; }
blue_cid()    { "$REAL_DOCKER" inspect -f '{{.Id}}' "$BLUE" 2>/dev/null || echo none; }
running()     { "$REAL_DOCKER" ps --format '{{.Names}}' | grep -qx "$1" && echo yes || echo no; }
wait_http() { # $1 порт
  for _ in $(seq 1 40); do
    curl -sf --max-time 2 "http://127.0.0.1:$1/api/health" >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  return 1
}

start_poller() {
  : > "$STAND/poll.log"
  ( set +e; while true; do
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://localhost:${NGINX_PORT}/api/health" 2>/dev/null)"
      [ "$code" = "200" ] || echo "$(date +%T) code=$code" >> "$STAND/poll.log"
      sleep 0.3
    done ) &
  POLLER=$!
}
stop_poller() { kill "$POLLER" 2>/dev/null; wait "$POLLER" 2>/dev/null; POLLER=""; }

# Деплой скриптом продакшна со стендовыми хуками (NETWORK=bridge, nginx в контейнере).
deploy() { # $1 образ; $2 — FAIL_IF_CONTAINS shim'а (может быть пусто); код возврата — код скрипта
  ( export PROJECT_DIR="$STAND" BLUE_PORT GREEN_PORT CONTAINER="$BLUE" CONTAINER_GREEN="$GREEN" \
        DB_CONTAINER="evk-bg-no-db" NGINX_UPSTREAM="$STAND/upstream.conf" NETWORK="$NET" \
        UPSTREAM_HOST="app-%s" NETWORK_ALIAS="app-%s" \
        NGINX_TEST_CMD="docker exec $NGX nginx -t" NGINX_RELOAD_CMD="docker exec $NGX nginx -s reload" \
        SMOKE_BASE_URL="http://localhost:${NGINX_PORT}" SMOKE_RESOLVE="" \
        DEPLOY_LOG_DIR="$STAND/logs" HEALTH_TIMEOUT=20 ROLLBACK_TAG="$BLUE:rollback" \
        FAIL_IF_CONTAINS="$2" PATH="$STAND/bin:$PATH"
    bash "$DEPLOY" "$1" >"$STAND/last-deploy.log" 2>&1 )
}
log_has() { grep -qF "$1" "$STAND/last-deploy.log"; }

# ─── Подъём стенда ───────────────────────────────────────────────────────
echo "Blue-Green стенд: $STAND"
# nginx → приложение ходят внутри Docker-сети по алиасу app-<порт> (как на VPS — без
# проброса хост-портов в этом звене; алиас уникален для каждой стороны).
"$REAL_DOCKER" network create "$NET" >/dev/null

build_app() { # $1 тег, $2 db_state
  "$REAL_DOCKER" build -q -t "$REG:$1" --build-arg APP_VERSION="$1" --build-arg DB_STATE="$2" "$STAND/app" >/dev/null
}
build_app v1 up
build_app v2-dbdown down
build_app v3 up
build_app v4 up
"$REAL_DOCKER" tag "$REG:v1" "$REG:latest"
V1_ID="$(canonical_id "$REG:v1")"

# Исходное состояние = прод: BLUE запущен из тега :latest (v1).
"$REAL_DOCKER" run -d --name "$BLUE" --restart unless-stopped --env-file "$STAND/.env" \
  -e PORT="$BLUE_PORT" -e NODE_ENV=production --network "$NET" --network-alias "app-${BLUE_PORT}" \
  -p "127.0.0.1:${BLUE_PORT}:${BLUE_PORT}" "$REG:latest" >/dev/null
wait_http "$BLUE_PORT" || { echo "стендовое приложение не отвечает"; exit 2; }

# nginx стенда поднимается ПОСЛЕ BLUE: алиас app-<порт> в upstream должен
# разрешаться уже при старте nginx (иначе «host not found in upstream»).
# upstream-файл пишется заранее (монтируется одним файлом), reload — после старта.
upstream_blue
"$REAL_DOCKER" run -d --name "$NGX" --network "$NET" -p "127.0.0.1:${NGINX_PORT}:80" \
  -v "$STAND/upstream.conf:/etc/nginx/conf.d/upstream.conf" nginx:1.24-alpine >/dev/null
# Контейнер должен быть готов к exec (сразу после run Docker Desktop отвечает «broken pipe»).
nginx_exec_ready=0
for _ in $(seq 1 40); do
  if "$REAL_DOCKER" exec "$NGX" true >/dev/null 2>&1; then nginx_exec_ready=1; break; fi
  sleep 0.25
done
[ "$nginx_exec_ready" = 1 ] || { echo "nginx стенда не готов к exec: $("$REAL_DOCKER" logs --tail 3 "$NGX" 2>&1 | tr '\n' ' ')"; exit 2; }
printf 'server {\n    listen 80 default_server;\n    location / {\n        proxy_pass http://app;\n        proxy_http_version 1.1;\n        proxy_set_header Connection "";\n        proxy_next_upstream off;\n    }\n}\n' \
  > "$STAND/stand.conf"
"$REAL_DOCKER" cp "$STAND/stand.conf" "$NGX:/etc/nginx/conf.d/stand.conf"
"$REAL_DOCKER" exec "$NGX" rm -f /etc/nginx/conf.d/default.conf
"$REAL_DOCKER" exec "$NGX" nginx -t >/dev/null 2>&1 || { echo "конфиг nginx стенда не прошёл nginx -t"; exit 2; }
"$REAL_DOCKER" exec "$NGX" nginx -s reload >/dev/null 2>&1
NGINX_JSON=""
for _ in $(seq 1 40); do
  NGINX_JSON="$(via_nginx)"
  if grep -q '"port"' <<<"$NGINX_JSON"; then break; fi
  sleep 0.25
done
grep -q '"port"' <<<"$NGINX_JSON" || { echo "nginx стенда не проксирует к BLUE: ${NGINX_JSON:-нет ответа}"; exit 2; }
check "стенд поднят: nginx → BLUE (port)" "$BLUE_PORT" "$(json_port "$NGINX_JSON")"

# ─── A: :latest сдвигается на версию с db=down ──────────────────────────
scenario "A — :latest → неисправная версия (db=down)"
CID_BEFORE="$(blue_cid)"
"$REAL_DOCKER" tag "$REG:v2-dbdown" "$REG:latest"
deploy "$REG:latest" ""; RC=$?
check "код возврата — провал" 1 "$RC"
check "BLUE не перезапускался (тот же контейнер)" "$CID_BEFORE" "$(blue_cid)"
check "BLUE продолжает обслуживать прежнюю версию" v1 "$(json_field "$(blue_health)" version)"
check "nginx → BLUE" "$BLUE_PORT" "$(json_port "$(via_nginx)")"
check "GREEN убран" no "$(running "$GREEN")"
check "тег :rollback → прежний образ (по ID)" "$V1_ID" "$(canonical_id "$BLUE:rollback")"
log_has "Healthcheck GREEN не прошёл" && pass "в журнале: GREEN отклонён по health" || fail "в журнале нет причины отклонения GREEN"

# ─── B: новый BLUE не стартует после остановки прежнего ─────────────────
scenario "B — новый BLUE не стартует (docker run failed) после остановки прежнего"
"$REAL_DOCKER" tag "$REG:v3" "$REG:latest"
start_poller
deploy "$REG:latest" "--name $BLUE|$(canonical_id "$REG:v3")"; RC=$?
stop_poller
check "код возврата — провал" 1 "$RC"
check "восстановлен ПРЕЖНИЙ образ по ID (v1), не :latest (v3)" "$V1_ID" "$(blue_id)"
check "BLUE отвечает прежней версией" v1 "$(json_field "$(blue_health)" version)"
check "nginx → BLUE" "$BLUE_PORT" "$(json_port "$(via_nginx)")"
check "GREEN убран после отката" no "$(running "$GREEN")"
check "простоев трафика через nginx за сценарий" 0 "$(wc -l < "$STAND/poll.log" | tr -d ' ')"
log_has "Выполнен откат к предыдущему образу" && pass "в журнале: откат к предыдущему образу" || fail "в журнале нет записи отката"

scenario "Отказы дампа, версии и smoke при здоровом новом BLUE"
FAIL_DUMP=yes deploy "$REG:latest" ""; RC=$?
check "сбой pg_dump останавливает деплой" 1 "$RC"
check "после сбоя дампа сохранён BLUE" "$V1_ID" "$(blue_id)"
EXPECTED_VERSION=other deploy "$REG:latest" ""; RC=$?
check "отклонена неверная версия" 1 "$RC"
FAIL_PAGE=yes deploy "$REG:latest" ""; RC=$?
check "ошибка страницы BLUE прерывает релиз" 1 "$RC"
log_has "smoke BLUE через nginx не прошёл" && pass "отказ страницы воспроизведён" || fail "не достигнут smoke BLUE"
check "после ошибки страницы возвращён старый ID" "$V1_ID" "$(blue_id)"
check "nginx вернул прежнюю версию" v1 "$(json_field "$(via_nginx)" version)"

# ─── C: вернуть прежний образ тоже не удаётся ───────────────────────────
scenario "C — откат невозможен: трафик остаётся на GREEN"
# Shim ломает ЛЮБОЙ docker run контейнера BLUE (и новую версию, и возврат прежнего образа);
# GREEN (--name evk-bg-green) не затронут.
start_poller
deploy "$REG:latest" "--name $BLUE"; RC=$?
stop_poller
check "код возврата — провал" 1 "$RC"
check "nginx → GREEN (последняя работоспособная сторона)" "$GREEN_PORT" "$(json_port "$(via_nginx)")"
check "через nginx отвечает новая версия" v3 "$(json_field "$(via_nginx)" version)"
check "GREEN оставлен работать" yes "$(running "$GREEN")"
check "BLUE не запущен" no "$(running "$BLUE")"
check "простоев трафика через nginx за сценарий" 0 "$(wc -l < "$STAND/poll.log" | tr -d ' ')"
log_has "переключения остановлены" && pass "в журнале: переключения остановлены" || fail "в журнале нет отметки об остановке"

# ─── E: перед деплоем остался только GREEN ──────────────────────────────
scenario "E — перед деплоем остался только GREEN (незавершённый прошлый деплой)"
check "исходно: BLUE отсутствует" no "$(running "$BLUE")"
deploy "$REG:latest" ""; RC=$?
check "код возврата — успех" 0 "$RC"
check "BLUE запущен" yes "$(running "$BLUE")"
check "nginx → BLUE" "$BLUE_PORT" "$(json_port "$(via_nginx)")"
check "GREEN убран" no "$(running "$GREEN")"
log_has "Раскладка восстановлена" && pass "в журнале: раскладка восстановлена до переключений" || fail "в журнале нет восстановления раскладки"

# ─── D: обычный успешный деплой поверх рабочей версии ───────────────────
scenario "D — успешный деплой"
BEFORE_ID="$(blue_id)"
start_poller
deploy "$REG:v4" ""; RC=$?
stop_poller
check "код возврата — успех" 0 "$RC"
check "BLUE = новая версия" v4 "$(json_field "$(blue_health)" version)"
check "nginx → BLUE" "$BLUE_PORT" "$(json_port "$(via_nginx)")"
check "GREEN убран" no "$(running "$GREEN")"
check ":rollback → образ, работавший до деплоя" "$BEFORE_ID" "$(canonical_id "$BLUE:rollback")"
check "простоев трафика через nginx за сценарий" 0 "$(wc -l < "$STAND/poll.log" | tr -d ' ')"
check "Docker healthcheck контейнера" healthy "$("$REAL_DOCKER" inspect -f '{{.State.Health.Status}}' "$BLUE")"

scenario "Отказ reload при возврате на BLUE"
FAIL_RELOAD=yes deploy "$REG:v3" ""; RC=$?
check "нет ложного успеха" 1 "$RC"
check "после отказа reload сохранён GREEN" yes "$(running "$GREEN")"
check "после отказа reload nginx обслуживает GREEN" "$GREEN_PORT" "$(json_port "$(via_nginx)")"
check "восстановленный BLUE не потерян" v4 "$(json_field "$(blue_health)" version)"

[ "$CUR_FAILS" -gt 0 ] && diagnostics
printf '\n══ Итог стенда Blue-Green: ✅ %d  ❌ %d ══\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
