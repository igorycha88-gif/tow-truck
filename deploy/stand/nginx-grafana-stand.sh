#!/usr/bin/env bash
# deploy/stand/nginx-grafana-stand.sh — локальный стенд location /grafana/ (TASK-INF-006,
# ЧТЗ_Стабилизация_прода). Берёт РЕАЛЬНЫЙ блок `location /grafana/` из
# deploy/nginx/evakuaciya-online.conf и map из evakuaciya-map.conf, ставит перед фейковым
# Grafana и проверяет:
#   1. без Basic-авторизации → 401; с неверным паролем → 401;
#   2. с верной Basic-авторизацией заголовок Authorization В Grafana не попадает
#      (а cookie сессии — попадает): два барьера разделены;
#   3. WebSocket (Grafana Live) → 101;
#   4. отрицательный контроль: тот же блок без `Authorization ""` пропускает
#      Basic-заголовок в Grafana (та самая причина «temporarily blocked»).
#
# Запуск: bash deploy/stand/nginx-grafana-stand.sh   (нужен локальный nginx:1.24-alpine)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ONLINE="$ROOT/deploy/nginx/evakuaciya-online.conf"
MAPCONF="$ROOT/deploy/nginx/evakuaciya-map.conf"
STAND="$(mktemp -d "${TMPDIR:-/tmp}/evk-grafana-stand.XXXXXX")"
NET=evk-grafana-stand-net
FRONT=evk-grafana-front
BACKEND=evk-grafana-fake
PORT="${PORT:-3110}"
USER_="ops"
PASS="stand-password"
REAL_DOCKER="$(command -v docker)"
PASS_N=0
FAIL_N=0

pass() { PASS_N=$((PASS_N + 1)); printf '  ✅ %s\n' "$*"; }
fail() { FAIL_N=$((FAIL_N + 1)); printf '  ❌ %s\n' "$*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — ожидалось «$2», факт «$3»"; fi; }

cleanup() {
  "$REAL_DOCKER" rm -f "$FRONT" "$BACKEND" >/dev/null 2>&1
  "$REAL_DOCKER" network rm "$NET" >/dev/null 2>&1
  rm -rf "$STAND"
}
trap cleanup EXIT

lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 && { echo "порт $PORT занят"; exit 2; }
"$REAL_DOCKER" image inspect nginx:1.24-alpine >/dev/null 2>&1 || { echo "нужен локальный образ nginx:1.24-alpine"; exit 2; }
grep -q 'proxy_set_header Authorization ""' "$ONLINE" && pass "в evakuaciya-online.conf есть Authorization \"\" для /grafana/" || fail "в evakuaciya-online.conf нет Authorization \"\" для /grafana/"

# ─── Фейковый Grafana: отдаёт факты получения заголовков, WebSocket → 101 ───
cat > "$STAND/grafana.conf" <<EOF
server {
    listen 3000;
    add_header X-Backend grafana-fake always;
    location = /grafana/__whoami {
        default_type application/json;
        return 200 '{"authorization":"\$http_authorization","cookie":"\$http_cookie"}';
    }
    location = /grafana/api/live/ws {
        default_type application/json;
        add_header Upgrade \$http_upgrade always;
        add_header Connection "Upgrade" always;
        if (\$http_upgrade = websocket) { return 101; }
        return 400 '{"error":"websocket expected"}';
    }
    location /grafana/ {
        default_type application/json;
        return 200 '{"ok":true,"uri":"\$uri"}';
    }
}
EOF

# ─── Фронт: map продакшна + РЕАЛЬНЫЙ location /grafana/ ─────────────────
# $1 — keep|drop: оставить/убрать строку Authorization "" (отрицательный контроль)
make_front() { # $1 файл конфига, $2 keep|drop
  cp "$MAPCONF" "$1"
  cat >> "$1" <<EOF
upstream app { server 127.0.0.1:1; }   # не используется: проверяется только /grafana/
server {
    listen 80 default_server;
$(sed -n '/location \/grafana\/ {/,/^    }/p' "$ONLINE" \
    | sed -e 's|proxy_pass http://127.0.0.1:3030;|proxy_pass http://grafana-fake:3000;|' \
    | if [ "$2" = "keep" ]; then cat; else grep -v 'proxy_set_header Authorization "";'; fi)
}
EOF
}

# htpasswd ({SHA} — поддерживается nginx; без утилиты htpasswd на хосте).
printf '%s:{SHA}%s\n' "$USER_" "$(printf '%s' "$PASS" | openssl dgst -binary -sha1 | base64)" > "$STAND/htpasswd"
make_front "$STAND/front.conf" keep
make_front "$STAND/front-old.conf" drop
grep -q 'location /grafana/' "$STAND/front.conf" && pass "блок location /grafana/ извлечён из реального конфига" || fail "не удалось извлечь location /grafana/"

"$REAL_DOCKER" network create "$NET" >/dev/null 2>&1
"$REAL_DOCKER" run -d --name "$BACKEND" --network "$NET" --network-alias grafana-fake \
  -v "$STAND/grafana.conf:/etc/nginx/conf.d/default.conf:ro" nginx:1.24-alpine >/dev/null

start_front() { # $1 конфиг
  "$REAL_DOCKER" rm -f "$FRONT" >/dev/null 2>&1
  "$REAL_DOCKER" run -d --name "$FRONT" --network "$NET" -p "127.0.0.1:${PORT}:80" \
    -v "$1:/etc/nginx/conf.d/default.conf:ro" -v "$STAND/htpasswd:/etc/nginx/.htpasswd-grafana:ro" nginx:1.24-alpine >/dev/null
  for _ in $(seq 1 40); do
    "$REAL_DOCKER" exec "$FRONT" nginx -t >/dev/null 2>&1 && break
    sleep 0.25
  done
  "$REAL_DOCKER" exec "$FRONT" nginx -t >/dev/null 2>&1
}
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" "http://localhost:${PORT}/grafana/login" 2>/dev/null || echo 000; }
whoami() { curl -s --max-time 5 --user "${USER_}:${PASS}" "$@" "http://localhost:${PORT}/grafana/__whoami" 2>/dev/null; }
field() { grep -oE "\"$2\":\"[^\"]*\"" <<<"$1" | head -n 1 | cut -d'"' -f4; }

echo "▶ Новый location /grafana/"
start_front "$STAND/front.conf" && pass "nginx -t: конфиг с реальным блоком /grafana/ валиден" || fail "nginx -t: конфиг невалиден"
check "без Basic-авторизации → 401" 401 "$(code)"
check "с неверным паролем → 401" 401 "$(code --user "${USER_}:wrong")"
check "с верной Basic-авторизацией → 200 (проксирование работает)" 200 "$(code --user "${USER_}:${PASS}")"
check "Basic-заголовок НЕ передаётся в Grafana (пустой authorization)" "" "$(field "$(whoami)" authorization)"
check "cookie сессии Grafana передаётся" "grafana_session=abc" "$(field "$(whoami -H 'Cookie: grafana_session=abc')" cookie)"
# После 101 curl держит туннель до таймаута и выходит не нулём — код уже напечатан в -w.
WS_CODE="$(curl -s -o /dev/null -w '%{http_code}' --http1.1 --max-time 3 --user "${USER_}:${PASS}" \
  -H 'Upgrade: websocket' -H 'Connection: Upgrade' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: c3RhbmQ=' \
  "http://localhost:${PORT}/grafana/api/live/ws" 2>/dev/null || true)"
check "WebSocket (Grafana Live) через nginx → 101" 101 "$WS_CODE"
check "запрос к /grafana/api/live/ws без Upgrade проходит до бэкенда (400 от Grafana)" 400 \
  "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --user "${USER_}:${PASS}" "http://localhost:${PORT}/grafana/api/live/ws" 2>/dev/null || echo 000)"

echo "▶ Отрицательный контроль (тот же блок без Authorization \"\")"
start_front "$STAND/front-old.conf" >/dev/null
AUTH_OLD="$(field "$(whoami)" authorization)"
if [ -n "$AUTH_OLD" ]; then pass "без правки Basic-заголовок попадает в Grafana (причина «temporarily blocked») — стенд видит проблему"; else fail "без правки заголовок не проходит — стенд не воспроизводит проблему"; fi

printf '\n══ Итог стенда nginx+Grafana: ✅ %d  ❌ %d ══\n' "$PASS_N" "$FAIL_N"
[ "$FAIL_N" = 0 ]
