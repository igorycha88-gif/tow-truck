#!/usr/bin/env bash
# deploy/blue-green-deploy.sh — безопасный Blue-Green деплой «Эвакуация» на VPS.
# Исполняемая реализация PIPELINE_PROD.js → Этап 3 (DEPLOY) + авто-откат.
#
# Запуск (на VPS или через SSH из GitHub Actions):
#   ./deploy/blue-green-deploy.sh <IMAGE>
#   IMAGE=ghcr.io/igorycha88-gif/tow-truck/app:sha-abc1234 ./deploy/blue-green-deploy.sh
#
# Поведение:
#   0. Каноническая раскладка: BLUE работает и обслуживает трафик.
#   1. Фиксация предыдущего образа ПО ID (не по тегу!) + тег :rollback.
#   2. Бэкап БД (pg_dump через контейнер tow-truck-db).
#   3. Pull, запуск GREEN (порт 3003) — BLUE (3001) продолжает работать.
#   4. Health GREEN (HTTP: status/db/redis + свой port; Docker: healthy).
#      Провал → авто-откат (BLUE не тронут).
#   5. nginx → GREEN, smoke через реальный HTTPS virtual host со сверкой upstream.
#   6. Стоп BLUE → новый prod на 3001 → health → nginx → 3001 → smoke → cleanup GREEN.
#
# Гарантии отката (ADR-017, TASK-INF-004):
#   - предыдущий образ запоминается как неизменяемый ID (sha256:…) ДО pull: тег
#     :latest после pull уже указывает на НОВЫЙ образ, откат «по тегу» поднимал
#     бы неисправную версию;
#   - предыдущий образ помечается тегом :rollback — его не удалит image prune;
#   - nginx никогда не переключается на мёртвый порт: если BLUE не поднялся,
#     сначала предпринимается возврат предыдущего образа (трафик всё это время
#     обслуживает GREEN), при неудаче трафик остаётся на последней
#     работоспособной стороне, переключения останавливаются.
#
# Не требует подтверждений: откат автоматический при провале critical-шага.

set -euo pipefail
umask 077

# ─── Конфигурация ───
IMAGE="${1:-${IMAGE:-}}"
PROJECT_DIR="${PROJECT_DIR:-/root/tow-truck}"
BLUE_PORT="${BLUE_PORT:-3001}"
GREEN_PORT="${GREEN_PORT:-3003}"
CONTAINER="${CONTAINER:-tow-truck-app}"
CONTAINER_GREEN="${CONTAINER_GREEN:-tow-truck-app-green}"
DB_CONTAINER="${DB_CONTAINER:-tow-truck-db}"
# Реальный upstream-файл nginx (см. deploy/nginx/evakuaciya-upstream.conf).
NGINX_UPSTREAM="${NGINX_UPSTREAM:-/etc/nginx/conf.d/evakuaciya-upstream.conf}"
# Punycode-домен: smoke идёт через настоящий HTTPS server-блок (SNI), минуя DNS.
DOMAIN="${DOMAIN:-xn--80aae0ai8cwa4cza.online}"
BACKUP_DIR="${PROJECT_DIR}/backups"
DEPLOY_LOG_DIR="${DEPLOY_LOG_DIR:-/var/log/tow-truck-deploy}"
DEPLOY_LOG="${DEPLOY_LOG_DIR}/deploy-$(date +%Y%m%d-%H%M%S).log"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-120}"
# Тег предыдущего образа: защита от prune и «читаемая» точка отката.
ROLLBACK_TAG="${ROLLBACK_TAG:-${CONTAINER}:rollback}"
SMOKE_PATHS="${SMOKE_PATHS:-/ /politika /evakuator-legkovyh /api/health}"
# nginx -s reload асинхронен: старые воркеры ещё отвечают какое-то время после сигнала.
SMOKE_SETTLE_TIMEOUT="${SMOKE_SETTLE_TIMEOUT:-20}"

# ─── Хуки локального стенда (deploy/stand/blue-green-stand.sh). На VPS не задавать. ───
NETWORK="${NETWORK:-host}"                      # host | имя bridge-сети (порты публикуются на 127.0.0.1)
# Хост в upstream. Может содержать %s — подставляется порт стороны (стенд: app-%s).
UPSTREAM_HOST="${UPSTREAM_HOST:-127.0.0.1}"
# Network-alias контейнера по шаблону с %s (порт) — только для bridge-сети стенда.
NETWORK_ALIAS="${NETWORK_ALIAS:-}"
NGINX_TEST_CMD="${NGINX_TEST_CMD:-nginx -t}"
NGINX_RELOAD_CMD="${NGINX_RELOAD_CMD:-nginx -s reload}"
SMOKE_BASE_URL="${SMOKE_BASE_URL:-https://${DOMAIN}}"
SMOKE_RESOLVE="${SMOKE_RESOLVE---resolve ${DOMAIN}:443:127.0.0.1}"   # стенд задаёт пустую строку

# ─── Логирование ───
log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$DEPLOY_LOG" >&2; }
ok()   { log "✅ $*"; }
warn() { log "⚠️  $*"; }
die()  { log "❌ $*"; exit 1; }

mkdir -p "$BACKUP_DIR" "$DEPLOY_LOG_DIR"

[ -n "$IMAGE" ] || die "IMAGE не задан (аргумент \$1 или env IMAGE)."
[ -f "${PROJECT_DIR}/.env" ] || die ".env не найден в ${PROJECT_DIR}."
command -v python3 >/dev/null || die "Для проверки JSON нужен python3"
mkdir "$PROJECT_DIR/.deploy.lock" || die "Деплой уже запущен или остался lock"
trap 'rmdir "$PROJECT_DIR/.deploy.lock"' EXIT

# ─── Примитивы ───
container_running() { docker ps --format '{{.Names}}' | grep -Fx "$1" >/dev/null; }
image_ref_of() { docker inspect --format='{{.Config.Image}}' "$1" 2>/dev/null || echo "none"; }
image_id_of() {
  local id
  id="$(docker inspect --format='{{.Image}}' "$1")" && docker image inspect -f '{{.Id}}' "$id"
}
version_of() { docker exec "$1" node -p 'require("/app/package.json").version'; }
BLUE_VERSION=""
GREEN_VERSION=""
LEGACY_VERSION=""
valid_response() {
  local expected="$BLUE_VERSION"
  if [ "$1" = "$GREEN_PORT" ]; then expected="$GREEN_VERSION"; fi
  [ -n "$expected" ] || return 1
  python3 -c '
import json,sys
try:
    data=json.load(sys.stdin)
    port,version,legacy=sys.argv[1:]
    valid=(data.get("port")==int(port) or ("port" not in data and version==legacy))
    sys.exit(0 if valid and data.get("version")==version and data.get("status")=="ok"
             and data.get("db")=="up" and data.get("redis")=="up" else 1)
except (ValueError,AttributeError):
    sys.exit(1)' "$1" "$expected" "$LEGACY_VERSION"
}
# Docker healthcheck образа: healthy | unhealthy | starting | none (у образа нет HEALTHCHECK).
docker_health() { docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null || echo "missing"; }

health_body() { curl -s --max-time 3 -w '\n%{http_code}' "http://127.0.0.1:$1/api/health" 2>/dev/null || true; }
health_json() { health_body "$1" | head -n 1; }

# Полный признак здоровья экземпляра на порту $1: HTTP 200 + status=ok + db=up +
# redis=up + (если поле есть) port равен ожидаемому — экземпляр отвечает на СВОЁМ порту.
health_ok() {
  local body code
  body="$(health_body "$1")"
  code="${body##*$'\n'}"
  [ "$code" = "200" ] || return 1
  body="${body%$'\n'*}"
  valid_response "$1" <<<"$body"
}

# Ждёт HTTP-health, затем (если у образа есть HEALTHCHECK) статуса Docker healthy.
wait_healthy() { # $1 порт, $2 контейнер, $3 метка
  local port="$1" name="$2" label="$3" http_ok=0 dstate=starting
  local deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! container_running "$name"; then
      log "$label: контейнер не работает — последние строки журнала:"
      docker logs --tail 30 "$name" 2>&1 | tee -a "$DEPLOY_LOG" >&2 || true
      return 1
    fi
    if health_ok "$port"; then http_ok=1; break; fi
    sleep 3
  done
  [ "$http_ok" = 1 ] || { warn "$label: HTTP-health не прошёл за ${HEALTH_TIMEOUT}с: $(health_json "$port" | cut -c1-200)"; return 1; }
  while [ "$(date +%s)" -lt "$deadline" ]; do
    dstate="$(docker_health "$name")"
    case "$dstate" in
      healthy) ok "$label healthy (Docker: $dstate): $(health_json "$port")"; return 0 ;;
      none) [ "$port" = "$BLUE_PORT" ] && [ "$BLUE_VERSION" = "$LEGACY_VERSION" ] && return 0
            warn "$label: нет HEALTHCHECK"; return 1 ;;
      unhealthy) warn "$label: Docker healthcheck = unhealthy"; return 1 ;;
    esac
    sleep 2
  done
  warn "$label: Docker healthcheck не достиг healthy за отведённое время ($dstate)"
  return 1
}

run_container() { # $1 имя, $2 порт, $3 образ (ID или тег), $4 restart-policy
  local args=(run -d --name "$1" --restart "$4" --env-file "${PROJECT_DIR}/.env" -e PORT="$2" -e NODE_ENV=production)
  if [ "$NETWORK" = "host" ]; then
    args+=(--network host)
  else
    args+=(--network "$NETWORK" -p "127.0.0.1:${2}:${2}")
    if [ -n "$NETWORK_ALIAS" ]; then args+=(--network-alias "$(printf "$NETWORK_ALIAS" "$2")"); fi
  fi
  docker "${args[@]}" "$3" >/dev/null || return 1
  [ "$(image_id_of "$1")" = "$3" ]
}

upstream_host_for() { printf "$UPSTREAM_HOST" "$1"; }   # без %s — вернёт как есть

nginx_points_to() {
  local host
  host="$(upstream_host_for "$1")"
  grep -qE "server[[:space:]]+${host//./\\.}:${1};" "$NGINX_UPSTREAM" 2>/dev/null
}

set_nginx() { # $1 = порт
  printf 'upstream app {\n    server %s:%s;\n    keepalive 32;\n}\n' "$(upstream_host_for "$1")" "$1" \
    | tee "$NGINX_UPSTREAM" >/dev/null || return 1
  $NGINX_TEST_CMD && $NGINX_RELOAD_CMD
}

http_code() { # $1 URL → код ответа (000 — нет ответа)
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 $SMOKE_RESOLVE "$1" 2>/dev/null || true)"
  [ -n "$code" ] || code=000
  printf '%s' "$code"
}

# Ждёт, пока nginx ПОСЛЕ reload действительно обслуживает экземпляр на порту $1:
# reload асинхронен, и первый запрос часто ещё попадает в старый воркер. Сверка —
# по версии и порту. Только прежний образ первого выпуска может не иметь port.
wait_upstream() { # $1 порт; успех → 0
  local port="$1" body="" deadline=$(( $(date +%s) + SMOKE_SETTLE_TIMEOUT ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if body="$(curl -s --max-time 5 -w '\n%{http_code}' $SMOKE_RESOLVE "${SMOKE_BASE_URL}/api/health")" &&
       [ "${body##*$'\n'}" = 200 ] && valid_response "$port" <<<"${body%$'\n'*}"; then return 0; fi
    sleep 0.5
  done
  warn "nginx за ${SMOKE_SETTLE_TIMEOUT}с не начал обслуживать экземпляр на :${port}: $(cut -c1-160 <<<"$body")"
  return 1
}

# Smoke через nginx: конфиг указывает на :$1, nginx уже обслуживает :$1,
# все пути → 200 (с повторами на время смены воркеров).
smoke() { # $1 порт; успех → 0
  local port="$1" path code attempt
  if ! nginx_points_to "$port"; then
    warn "nginx upstream указывает не на :${port}: $(tr '\n' ' ' < "$NGINX_UPSTREAM" 2>/dev/null)"
    return 1
  fi
  wait_upstream "$port" || return 1
  for path in $SMOKE_PATHS; do
    code=000
    for attempt in 1 2 3 4 5; do
      code="$(http_code "${SMOKE_BASE_URL}${path}")"
      if [ "$code" = "200" ]; then break; fi
      sleep 1
    done
    if [ "$code" != "200" ]; then
      warn "smoke ${SMOKE_BASE_URL}${path} → ${code} (ожидался 200)"
      return 1
    fi
  done
  wait_upstream "$port" || return 1
  ok "smoke OK через ${SMOKE_BASE_URL} (upstream :${port})"
}

# ─── Откат ───
# Порядок: (1) старый BLUE жив → трафик к нему; (2) BLUE мёртв → вернуть
# предыдущий образ по ID, пока трафик обслуживает GREEN; (3) не получилось →
# оставить последнюю работоспособную сторону (GREEN) и остановить переключения.
rollback() { # $1 = причина
  warn "ОТКАТ: $1"
  BLUE_VERSION="$PREVIOUS_VERSION"
  if ! container_running "$CONTAINER" || [ "$(image_id_of "$CONTAINER")" != "$PREVIOUS_IMAGE_ID" ] || ! health_ok "$BLUE_PORT"; then
    health_ok "$GREEN_PORT" && set_nginx "$GREEN_PORT" && smoke "$GREEN_PORT" ||
      die "Не подтверждён GREEN; контейнеры сохранены, переключения остановлены"
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    run_container "$CONTAINER" "$BLUE_PORT" "$PREVIOUS_IMAGE_ID" unless-stopped &&
      wait_healthy "$BLUE_PORT" "$CONTAINER" "BLUE(откат)" ||
      die "Не удалось восстановить BLUE; оставлен GREEN, переключения остановлены"
  fi
  if set_nginx "$BLUE_PORT" && smoke "$BLUE_PORT"; then
    docker rm -f "$CONTAINER_GREEN" >/dev/null 2>&1 || true
    die "Деплой провален. Выполнен откат к предыдущему образу ${PREVIOUS_IMAGE_ID}."
  fi
  if health_ok "$GREEN_PORT" && set_nginx "$GREEN_PORT" && smoke "$GREEN_PORT"; then
    die "Откат не подтверждён, оставлен GREEN; переключения остановлены"
  fi
  die "Откат не подтверждён; контейнеры сохранены, требуется проверка nginx"
}

log "═══════════════════════════════════════════"
log "🚀 BLUE-GREEN DEPLOY"
log "   IMAGE:  $IMAGE"
log "   BLUE=${BLUE_PORT}  GREEN=${GREEN_PORT}  network=${NETWORK}"
log "═══════════════════════════════════════════"

# ─── 0. Каноническая раскладка: BLUE работает и обслуживает трафик ───
# После неудачного деплоя может остаться только GREEN (предыдущая версия).
# Удалять его до health нового GREEN нельзя — сначала восстанавливаем BLUE.
if container_running "$CONTAINER_GREEN"; then
  GREEN_VERSION="$(version_of "$CONTAINER_GREEN")"
fi
if ! container_running "$CONTAINER"; then
  if container_running "$CONTAINER_GREEN" && health_ok "$GREEN_PORT"; then
    warn "BLUE отсутствует, трафик обслуживает предыдущий GREEN — восстанавливаю BLUE из его образа…"
    LAYOUT_IMAGE_ID="$(image_id_of "$CONTAINER_GREEN")"
    BLUE_VERSION="$GREEN_VERSION"
    docker rm "$CONTAINER" >/dev/null 2>&1 || true
    if run_container "$CONTAINER" "$BLUE_PORT" "$LAYOUT_IMAGE_ID" unless-stopped \
       && wait_healthy "$BLUE_PORT" "$CONTAINER" "BLUE(восстановление)" \
       && set_nginx "$BLUE_PORT" && smoke "$BLUE_PORT"; then
      docker rm -f "$CONTAINER_GREEN" >/dev/null 2>&1 || true
      ok "Раскладка восстановлена: BLUE на :${BLUE_PORT}."
    else
      set_nginx "$GREEN_PORT" && smoke "$GREEN_PORT" || warn "Проверьте nginx"
      die "Не удалось восстановить BLUE; контейнеры сохранены"
    fi
  else
    die "Нет работающего экземпляра для отката"
  fi
fi

# ─── 1. Фиксация предыдущего образа (ДО pull) ───
PREVIOUS_IMAGE="$(image_ref_of "$CONTAINER")"
PREVIOUS_IMAGE_ID="$(image_id_of "$CONTAINER")"
PREVIOUS_VERSION="$(version_of "$CONTAINER")"
BLUE_VERSION="$PREVIOUS_VERSION"
if ! health_json "$BLUE_PORT" | grep -q '"port"'; then LEGACY_VERSION="$PREVIOUS_VERSION"; fi
health_ok "$BLUE_PORT" && smoke "$BLUE_PORT" || die "Исходный BLUE не подтверждён; контейнеры сохранены"
if [ "$PREVIOUS_IMAGE_ID" != "none" ]; then
  docker tag "$PREVIOUS_IMAGE_ID" "$ROLLBACK_TAG"
  ok "Предыдущий образ: ${PREVIOUS_IMAGE} → ${PREVIOUS_IMAGE_ID} (тег ${ROLLBACK_TAG})"
else
  die "Предыдущий образ не найден"
fi
DEPLOY_TIME=$(date +%s)

# ─── 2. Бэкап БД ───
log "💾 Backup БД..."
if container_running "$DB_CONTAINER"; then
  BAK="${BACKUP_DIR}/db_$(date +%Y%m%d_%H%M%S).sql.gz"
  if docker exec "$DB_CONTAINER" pg_dump -U "${POSTGRES_USER:-postgres}" "${POSTGRES_DB:-tow_truck}" | gzip > "$BAK.tmp" &&
     gzip -dc "$BAK.tmp" | tail -n 25 | grep -Fx -- '-- PostgreSQL database dump complete' >/dev/null &&
     mv "$BAK.tmp" "$BAK"; then
    ok "Бэкап: $BAK ($(du -h "$BAK" | cut -f1))"
  else
    rm -f "$BAK.tmp"
    die "Бэкап пустой или pg_dump failed"
  fi
else
  die "Контейнер БД '$DB_CONTAINER' не найден"
fi

# ─── 3. Pull образа ───
log "🏗️  Pull образа: $IMAGE"
docker pull "$IMAGE" || die "docker pull failed."
IMAGE="$(docker image inspect -f '{{.Id}}' "$IMAGE")"
ok "Образ получен."

# ─── 4. Запуск GREEN ───
log "🟢 Запуск GREEN на :${GREEN_PORT} (BLUE продолжается на :${BLUE_PORT})..."
docker rm -f "$CONTAINER_GREEN" >/dev/null 2>&1 || true
run_container "$CONTAINER_GREEN" "$GREEN_PORT" "$IMAGE" unless-stopped || die "docker run GREEN failed."
GREEN_VERSION="$(version_of "$CONTAINER_GREEN")" || rollback "Нет версии GREEN"
[ -n "$GREEN_VERSION" ] && [ "$GREEN_VERSION" != "$LEGACY_VERSION" ] || rollback "Неоднозначная версия GREEN"
[ "$GREEN_VERSION" = "${EXPECTED_VERSION:-$GREEN_VERSION}" ] || rollback "Версия GREEN не соответствует релизу"
wait_healthy "$GREEN_PORT" "$CONTAINER_GREEN" "GREEN" || rollback "Healthcheck GREEN не прошёл."

# ─── 5. nginx → GREEN, smoke ───
log "🔁 nginx → GREEN (:${GREEN_PORT})..."
set_nginx "$GREEN_PORT" || rollback "nginx switch на GREEN failed."
smoke "$GREEN_PORT" || rollback "smoke GREEN через nginx не прошёл."
ok "Трафик пошёл на GREEN."

# ─── 6. Стоп BLUE → новый prod на BLUE-порту ───
log "🔄 Замена BLUE новым prod на :${BLUE_PORT}..."
docker stop "$CONTAINER" 2>/dev/null || true
docker rm "$CONTAINER" 2>/dev/null || true
BLUE_VERSION="$GREEN_VERSION"
run_container "$CONTAINER" "$BLUE_PORT" "$IMAGE" unless-stopped || rollback "docker run нового BLUE failed."
wait_healthy "$BLUE_PORT" "$CONTAINER" "BLUE" || rollback "Healthcheck нового BLUE не прошёл."

# nginx → BLUE (финальное каноническое состояние: prod на BLUE-порту).
set_nginx "$BLUE_PORT" || rollback "nginx switch на BLUE failed."
smoke "$BLUE_PORT" || rollback "smoke BLUE через nginx не прошёл."
docker rm -f "$CONTAINER_GREEN" >/dev/null 2>&1 || true

# ─── 7. Итог ───
ELAPSED=$(( $(date +%s) - DEPLOY_TIME ))
ok "═══════════════════════════════════════════"
ok "🎉 ДЕПЛОЙ УСПЕШЕН (за ${ELAPSED}с)"
ok "   prod: ${CONTAINER} на :${BLUE_PORT}"
ok "   image: ${IMAGE}"
ok "   health: $(health_json "$BLUE_PORT")"
ok "   откат к: ${ROLLBACK_TAG} (${PREVIOUS_IMAGE_ID})"
ok "═══════════════════════════════════════════"

# Очистка отдельно: deploy/cleanup-images.sh, сначала dry-run.
exit 0
