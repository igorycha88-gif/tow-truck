#!/usr/bin/env bash
# deploy/cleanup-images.sh — очистка старых образов приложения (TASK-INF-009, ADR-017).
#
#   cleanup-images.sh                 dry-run: показать, что будет удалено (по умолчанию)
#   cleanup-images.sh --apply         удалить перечисленное
#   cleanup-images.sh --keep 2        оставить 2 свежие версии приложения (по умолчанию 1)
#
# Никогда не удаляет: образы работающих контейнеров, образ с тегом :rollback (точка
# отката Blue-Green), N самых свежих версий приложения, тома и что-либо вне репозитория
# приложения. Удаляет по ID и только то, что перечислил dry-run.
#
# На проде (17.12.2026): 15 образов, 9.8 ГБ reclaimable — старые sha-<rev> версии app.

set -euo pipefail

REPOSITORY="${REPOSITORY:-ghcr.io/igorycha88-gif/tow-truck/app}"
ROLLBACK_TAG="${ROLLBACK_TAG:-tow-truck-app:rollback}"
KEEP=1
APPLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --keep) KEEP="${2:?--keep требует число}"; shift ;;
    --repository) REPOSITORY="$2"; shift ;;
    --rollback-tag) ROLLBACK_TAG="$2"; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; exit 1 ;;
  esac
  shift
done
case "$KEEP" in ''|*[!0-9]*) echo "--keep: нужно целое неотрицательное" >&2; exit 1 ;; esac

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
image_id() { docker image inspect -f '{{.Id}}' "$1" 2>/dev/null || true; }
size_of() { docker image inspect -f '{{.Size}}' "$1" 2>/dev/null || echo 0; }

# ─── Защищённые образы ───
PROTECTED="$(mktemp)"
trap 'rm -f "$PROTECTED"' EXIT
# 1. Образы всех работающих контейнеров (app, rollback-контейнер, grafana, …).
for c in $(docker ps -q); do docker inspect -f '{{.Image}}' "$c" 2>/dev/null || true; done >> "$PROTECTED"
# 2. Образ с тегом отката.
[ -n "$(image_id "$ROLLBACK_TAG")" ] && image_id "$ROLLBACK_TAG" >> "$PROTECTED"
# 3. N самых свежих версий приложения (по времени создания). При равенстве времени на
#    границе защищаются ВСЕ образы с этим временем: порядок «близнецов» не определён,
#    и безопаснее перестраховаться, чем удалить лишнее.
# --no-trunc: ID в том же виде (sha256:…), что и у docker inspect работающих контейнеров.
docker images "$REPOSITORY" --no-trunc --format '{{.CreatedAt}}\t{{.ID}}' 2>/dev/null | sort -r | awk -F'\t' '!seen[$2]++' > "$PROTECTED.dates"
# KEEP-я строка (самые свежие идут первыми) задаёт границу: защищено всё с датой >= неё.
CUTOFF=""
[ "$KEEP" -gt 0 ] && CUTOFF="$(sed -n "${KEEP}p" "$PROTECTED.dates" | cut -f1)"
if [ "$KEEP" -gt 0 ] && [ -z "$CUTOFF" ]; then
  cut -f2 "$PROTECTED.dates" >> "$PROTECTED"   # версий не больше KEEP — защищены все
elif [ -n "$CUTOFF" ]; then
  awk -F'\t' -v c="$CUTOFF" '$1 >= c { print $2 }' "$PROTECTED.dates" >> "$PROTECTED"
fi
rm -f "$PROTECTED.dates"
sort -u "$PROTECTED" -o "$PROTECTED"
protected() { grep -qxF "$1" "$PROTECTED"; }

# ─── Кандидаты: версии приложения вне защищённого списка ───
CANDIDATES="$(mktemp)"
trap 'rm -f "$PROTECTED" "$CANDIDATES"' EXIT
docker images "$REPOSITORY" --no-trunc --format '{{.ID}}\t{{.Tag}}\t{{.CreatedSince}}\t{{.Size}}' 2>/dev/null \
  | sort -u | while IFS=$'\t' read -r id tag since size; do
      if ! protected "$id"; then printf '%s\t%s\t%s\t%s\n' "$id" "$tag" "$since" "$size"; fi
    done > "$CANDIDATES"

log "Репозиторий: ${REPOSITORY}; защищено: $(wc -l < "$PROTECTED" | tr -d ' ') образов (работающие контейнеры, ${ROLLBACK_TAG}, свежие ${KEEP})"
if [ ! -s "$CANDIDATES" ]; then log "Нечего удалять — все образы защищены или отсутствуют."; exit 0; fi
TOTAL=0
while IFS=$'\t' read -r id tag since size; do
  TOTAL=$((TOTAL + $(size_of "$id")))
  log "  кандидат: ${tag} (${id#sha256:}) ${size}, создан ${since}"
done < "$CANDIDATES"
log "Кандидатов: $(wc -l < "$CANDIDATES" | tr -d ' '), освободится ≈ $((TOTAL / 1024 / 1024)) МБ"

if [ "$APPLY" != 1 ]; then
  log "DRY-RUN: ничего не удалено. Для удаления повторите с --apply."
  exit 0
fi

BEFORE="$(docker system df --format '{{.Size}}' 2>/dev/null | head -n 1 || true)"
while IFS=$'\t' read -r id tag since size; do
  # Удаляем по ID: снимает все теги этой версии, не трогает тома (без -f — если образ занят, rmi откажет).
  if docker rmi "$id" >/dev/null 2>&1; then
    log "удалён: ${tag}"
  else
    log "НЕ удалён (занят контейнером или зависимостью): ${tag}"
  fi
done < "$CANDIDATES"
log "Образы: ${BEFORE:-?} → $(docker system df --format '{{.Size}}' 2>/dev/null | head -n 1 || echo '?'); свободно на диске: $(df -h / | awk 'NR==2 {print $4}')"
log "ВЕРДИКТ: защищённые образы на месте: rollback=$([ -n "$(image_id "$ROLLBACK_TAG")" ] && echo да || echo 'нет тега')"
