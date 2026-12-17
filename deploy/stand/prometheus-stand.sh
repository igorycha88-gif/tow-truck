#!/usr/bin/env bash
# deploy/stand/prometheus-stand.sh — локальный стенд сбора метрик (TASK-INF-005,
# ЧТЗ_Стабилизация_прода). Проверяет prometheus/prometheus.tpl.yml на настоящем
# Prometheus: событийная метрика business_phone_clicks_event (явные таймстампы,
# повторы каждый опрос) больше не вызывает отбрасываний семплов, агрегаты доступны.
#
#   1. Отрицательный контроль: та же задача БЕЗ metric_relabel_configs → за 12 опросов
#      появляются «too old…» / «…same timestamp» (значит, стенд видит проблему).
#   2. Новый шаблон: 25 опросов, 0 таких предупреждений, business_phone_clicks_12h равен
#      значению экспортёра, business_phone_clicks_event в TSDB отсутствует.
#   3. Сценарии 0 / 1 / 3 клика (для 3 — два клика в одну миллисекунду).
#   4. promtool check config по сгенерированному из шаблона конфигу.
#
# Запуск: bash deploy/stand/prometheus-stand.sh   (нужен локальный prom/prometheus:v2.53.0)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TPL="$ROOT/prometheus/prometheus.tpl.yml"
STAND="$(mktemp -d "${TMPDIR:-/tmp}/evk-prom-stand.XXXXXX")"
IMG="${PROM_IMAGE:-}"
PROM=evk-prom-stand
EXPORTER=evk-prom-exporter
PROM_PORT="${PROM_PORT:-9099}"
INTERVAL=2
REAL_DOCKER="$(command -v docker)"
PASS=0
FAIL=0
# Образ Prometheus: закреплённый (как в dev-стеке), иначе локальный latest (стенд не
# ходит в сеть). Правила metric_relabel_configs и сообщения скрейпа одинаковы в v2/v3.
if [ -z "$IMG" ]; then
  for candidate in prom/prometheus:v2.53.0 prom/prometheus:latest; do
    if "$REAL_DOCKER" image inspect "$candidate" >/dev/null 2>&1; then IMG="$candidate"; break; fi
  done
fi

pass() { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — ожидалось «$2», факт «$3»"; fi; }
warn_count() { "$REAL_DOCKER" logs "$PROM" 2>&1 | grep -cE "too old or are too far|different value but same timestamp|out-of-order samples"; }
query() { curl -s --max-time 5 "http://localhost:${PROM_PORT}/api/v1/query" --data-urlencode "query=$1"; }
query_value() { query "$1" | python3 -c 'import sys,json
try:
    r=json.load(sys.stdin)["data"]["result"]
    print(r[0]["value"][1] if len(r)==1 else ("MULTI" if r else "EMPTY"))
except Exception as e:
    print("ERR")'; }

cleanup() {
  "$REAL_DOCKER" rm -f "$PROM" "$EXPORTER" >/dev/null 2>&1
  "$REAL_DOCKER" network rm evk-prom-net >/dev/null 2>&1
  rm -rf "$STAND"
}
trap cleanup EXIT

lsof -nP -iTCP:"$PROM_PORT" -sTCP:LISTEN >/dev/null 2>&1 && { echo "порт $PROM_PORT занят"; exit 2; }
[ -n "$IMG" ] || { echo "нужен локальный образ prom/prometheus:v2.53.0 или prom/prometheus:latest"; exit 2; }
"$REAL_DOCKER" image inspect nginx:1.24-alpine >/dev/null 2>&1 || { echo "нужен локальный образ nginx:1.24-alpine"; exit 2; }
grep -q "business_phone_clicks_event" "$TPL" && pass "шаблон содержит правило для business_phone_clicks_event" || fail "в шаблоне нет metric_relabel_configs для business_phone_clicks_event"

# Экспортёр — nginx-контейнер в одной сети с Prometheus (как app в dev-стеке): отдаёт
# файл с той же формой выдачи, что /metrics/tracking — агрегат + события с ЯВНЫМИ
# таймстампами (мс), повторяемые каждый опрос. CLICKS — число кликов (для 3 два клика
# попадают в одну миллисекунду). Файл перезаписывается на месте (alias читает с диска).
write_metrics() { # $1 кликов
  python3 - "$STAND/metrics.txt" "$1" <<'EOF'
import sys, time
path, clicks = sys.argv[1], int(sys.argv[2])
now = int(time.time() * 1000)
ts = [now - 3_600_000, now - 120_000, now - 120_000][:clicks]
body = ("# HELP business_phone_clicks_12h Phone number (tel:) clicks in the last 12 hours\n"
        "# TYPE business_phone_clicks_12h gauge\n"
        f"business_phone_clicks_12h {clicks}\n")
if clicks:
    body += ("# HELP business_phone_clicks_event Phone click events (last 24h), one sample per click\n"
             "# TYPE business_phone_clicks_event gauge\n"
             + "".join(f"business_phone_clicks_event 1 {t}\n" for t in ts))
open(path, "w").write(body)   # truncate in place: inode смонтированного файла сохраняется
EOF
}

write_metrics 3
printf 'server {\n    listen 3000;\n    location = /metrics/tracking {\n        default_type text/plain;\n        alias /srv/metrics.txt;\n    }\n}\n' > "$STAND/exporter.conf"
"$REAL_DOCKER" network create evk-prom-net >/dev/null 2>&1
"$REAL_DOCKER" run -d --name evk-prom-exporter --network evk-prom-net \
  -v "$STAND/metrics.txt:/srv/metrics.txt" -v "$STAND/exporter.conf:/etc/nginx/conf.d/default.conf:ro" \
  nginx:1.24-alpine >/dev/null
sleep 1
start_exporter() { write_metrics "$1"; }   # файл обновлён — следующий опрос получит новые значения

# Конфиг из РЕАЛЬНОГО шаблона: ключ, адрес экспортёра, ускоренный интервал.
make_config() { # $1 файл; $2 — keep|drop (оставить/убрать metric_relabel_configs)
  sed -e "s/__MONITORING_KEY__/stand-key/" \
      -e "s|targets: \['app:3000'\]|targets: ['evk-prom-exporter:3000']|" \
      -e "s/scrape_interval: 60s/scrape_interval: ${INTERVAL}s/" \
      -e "s/evaluation_interval: 60s/evaluation_interval: ${INTERVAL}s/" "$TPL" > "$1"
  if [ "$2" = "keep" ]; then
    # Авторизация: экспортёр стенда не требует ключа — убираем блок authorization.
    python3 - "$1" <<'EOF'
import sys, re
p = sys.argv[1]; s = open(p).read()
s = re.sub(r"    authorization:\n      type: Bearer\n      credentials: stand-key\n", "", s)
open(p, "w").write(s)
EOF
  else
    python3 - "$1" <<'EOF'
import sys, re
p = sys.argv[1]; s = open(p).read()
s = re.sub(r"    authorization:\n      type: Bearer\n      credentials: stand-key\n", "", s)
s = re.sub(r"    metric_relabel_configs:\n      - source_labels: \[__name__\]\n        regex: business_phone_clicks_event\n        action: drop\n", "", s)
open(p, "w").write(s)
EOF
  fi
}

start_prom() { # $1 файл конфига
  "$REAL_DOCKER" rm -f "$PROM" >/dev/null 2>&1
  "$REAL_DOCKER" run -d --name "$PROM" --network evk-prom-net -p "127.0.0.1:${PROM_PORT}:9090" -v "$1:/etc/prometheus/prometheus.yml:ro" "$IMG" >/dev/null
  for _ in $(seq 1 40); do curl -sf --max-time 1 "http://localhost:${PROM_PORT}/-/ready" >/dev/null && return 0; sleep 0.25; done
  return 1
}

# ─── 1. Отрицательный контроль: без правила отбрасывания ─────────────────
echo "▶ Отрицательный контроль (конфиг без metric_relabel_configs), 3 клика"
make_config "$STAND/old.yml" drop
start_prom "$STAND/old.yml" || { echo "Prometheus не стартовал"; exit 2; }
"$REAL_DOCKER" exec "$PROM" promtool check config /etc/prometheus/prometheus.yml >/dev/null 2>&1 && pass "promtool: старый конфиг синтаксически валиден" || fail "promtool: старый конфиг невалиден"
sleep $((INTERVAL * 12 + 2))
OLD_WARNS="$(warn_count)"
if [ "$OLD_WARNS" -gt 0 ]; then pass "без правила за 12 опросов — отбрасывания: $OLD_WARNS (проблема воспроизводится)"; else fail "без правила предупреждений нет — стенд не воспроизводит проблему"; fi
STORED_OLD="$(query 'count_over_time(business_phone_clicks_event[1h])' | python3 -c 'import sys,json
try:
    r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if len(r)==1 else "EMPTY")
except Exception: print("ERR")')"
case "$STORED_OLD" in 0|1|2) pass "без правила в TSDB попадает лишь часть кликов: $STORED_OLD из 3 (потери данных)";; *) fail "без правила ожидались потери (0–2 из 3), факт «$STORED_OLD»";; esac

# ─── 2. Новый шаблон ─────────────────────────────────────────────────────
echo "▶ Новый шаблон prometheus/prometheus.tpl.yml"
make_config "$STAND/new.yml" keep
start_prom "$STAND/new.yml" || { echo "Prometheus не стартовал"; exit 2; }
"$REAL_DOCKER" exec "$PROM" promtool check config /etc/prometheus/prometheus.yml >/dev/null 2>&1 && pass "promtool check config: конфиг из шаблона валиден" || fail "promtool: конфиг из шаблона невалиден"
sleep $((INTERVAL * 25 + 2))
check "25 опросов с 3 кликами: предупреждений о времени/дублях" 0 "$(warn_count)"
check "target up" 1 "$(query_value up)"
check "агрегат business_phone_clicks_12h = числу кликов экспортёра" 3 "$(query_value business_phone_clicks_12h)"
check "событийная метрика не попадает в локальный TSDB" EMPTY "$(query_value business_phone_clicks_event)"

start_exporter 1; sleep $((INTERVAL * 12))
check "1 клик: предупреждений не появилось" 0 "$(warn_count)"
check "1 клик: агрегат = 1" 1 "$(query_value business_phone_clicks_12h)"

start_exporter 0; sleep $((INTERVAL * 12))
check "0 кликов (блок метрики не рендерится): предупреждений нет" 0 "$(warn_count)"
check "0 кликов: агрегат = 0 (пустое окно не показывает старое значение)" 0 "$(query_value business_phone_clicks_12h)"

printf '\n══ Итог стенда Prometheus: ✅ %d  ❌ %d ══\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
