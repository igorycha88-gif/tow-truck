#!/usr/bin/env bash
# Из корня после npm run build. Docker Desktop, одноразовая БД и Prometheus.
set -euo pipefail
trap 'echo "Ошибка проверки метрик: строка $LINENO" >&2' ERR
tmp="$(mktemp -d)"
pg="evk-sql-$$"
prom="evk-metrics-$$"
cleanup() {
  if [ -n "${pid:-}" ]; then kill "$pid" 2>/dev/null || true; fi
  docker rm -f "$pg" "$prom" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
docker run -d --name "$pg" -e POSTGRES_PASSWORD=postgres -p 127.0.0.1::5432 postgres:16-alpine >/dev/null
port="$(docker port "$pg" 5432/tcp | cut -d: -f2)"
export DATABASE_URL="postgresql://postgres:postgres@127.0.0.1:$port/postgres"
export MONITORING_KEY="stand-$$"
export REDIS_URL=redis://127.0.0.1:6381
for _ in {1..30}; do docker exec "$pg" pg_isready -h 127.0.0.1 -U postgres >/dev/null && break; sleep 1; done
npx prisma migrate deploy >/dev/null
sql() { docker exec "$pg" psql -U postgres -At -v ON_ERROR_STOP=1 -c "$1"; }
sed -e "s/__MONITORING_KEY__/$MONITORING_KEY/" -e 's/app:3000/host.docker.internal:3028/' \
  -e 's/scrape_interval: 60s/scrape_interval: 1s/' prometheus/prometheus.tpl.yml > "$tmp/prom.yml"
chmod 644 "$tmp/prom.yml"
docker run -d --name "$prom" -p 127.0.0.1::9090 -v "$tmp/prom.yml:/etc/prometheus/prometheus.yml:ro" prom/prometheus:v2.53.0 >/dev/null
url="http://$(docker port "$prom" 9090/tcp)/api/v1/query"
query() {
  curl -fsS "$url" --data-urlencode "query=$1" | node -pe \
    'JSON.parse(require("fs").readFileSync(0)).data.result[0]?.value[1] ?? "empty"'
}
for count in 3 1 0; do
  sql 'TRUNCATE "ClickEvent"' >/dev/null
  sql "INSERT INTO \"ClickEvent\" (id,\"createdAt\") SELECT i::text, now() - (i%2)*interval '1 second' FROM generate_series(1,$count) i" >/dev/null
  # Новый процесс для каждого снимка, чтобы не смешать окна TTL 60 с.
  node node_modules/next/dist/bin/next start -p 3028 > "$tmp/next.log" 2>&1 &
  pid=$!
  for _ in {1..30}; do
    kill -0 "$pid"
    if curl -fs -H "Authorization: Bearer $MONITORING_KEY" http://localhost:3028/metrics/tracking > "$tmp/body"; then break; fi
    sleep 1
  done
  test -s "$tmp/body"
  actual="$(sql "SELECT count(*) FROM \"ClickEvent\" WHERE \"eventType\"='click_phone' AND \"createdAt\" >= now()-interval '12 hours'")"
  test "$actual" = "$count"
  test "$(awk '/^business_phone_clicks_event / {n++} END {print n+0}' "$tmp/body")" = "$actual"
  expected="$actual"
  if [ "$actual" = 0 ]; then expected=empty; fi
  for _ in {1..25}; do
    if [ "$(query 'up{job="evakuaciya-business"}')" = 1 ] &&
       [ "$(query business_phone_clicks_12h)" = "$expected" ]; then break; fi
    sleep 1
  done
  for _ in {1..10}; do
    test "$(query 'up{job="evakuaciya-business"}')" = 1
    test "$(query business_phone_clicks_12h)" = "$expected"
    test "$(query business_phone_clicks_event)" = empty
    sleep 1
  done
  echo "SQL=$actual, экспорт=$actual, Prometheus=$expected: 10 проверок OK"
  kill "$pid"
  wait "$pid" || true
  pid=""
done
docker logs "$prom" > "$tmp/prom.log" 2>&1
if grep -Ei 'too old or are too far|different value but same timestamp|out-of-order samples' "$tmp/prom.log"; then exit 1; fi
