#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose="docker compose -f docker-compose.yml -f docker-compose.local.yml"

echo "wait for gateway /health"
ready=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if curl -fsS http://127.0.0.1:9080/health >/dev/null; then
        ready=1
        break
    fi
    sleep 2
done
if [ "$ready" != "1" ]; then
    echo "gateway /health did not become ready" >&2
    $compose logs apisix --tail 80 >&2 || true
    exit 1
fi

health=$(curl -fsS http://127.0.0.1:9080/health)
echo "health: $health"
if [ "$health" != "ok" ]; then
    echo "expected health body ok" >&2
    exit 1
fi

app_key=local-app-key

unauth=$(curl -s -o /tmp/apisix-unauth.txt -w "%{http_code}" http://127.0.0.1:9080/)
echo "no token: $unauth"
if [ "$unauth" != "401" ]; then
    echo "expected 401 without a token" >&2
    cat /tmp/apisix-unauth.txt >&2
    exit 1
fi

bad_key=$(curl -s -o /tmp/apisix-bad-key.txt -w "%{http_code}" \
    -H "X-App-Key: not-a-real-key" \
    http://127.0.0.1:9080/)
echo "unknown app key: $bad_key"
if [ "$bad_key" != "401" ]; then
    echo "expected 401 with an unknown app key" >&2
    cat /tmp/apisix-bad-key.txt >&2
    exit 1
fi

play=$(curl -s -o /tmp/apisix-play.txt -w "%{http_code}" http://127.0.0.1:9080/play)
echo "play: $play"
if [ "$play" != "403" ]; then
    echo "expected 403 for /play" >&2
    cat /tmp/apisix-play.txt >&2
    exit 1
fi

dashboard=$(curl -s -o /tmp/apisix-dashboard.txt -w "%{http_code}" http://127.0.0.1:9080/dashboard)
echo "dashboard: $dashboard"
if [ "$dashboard" != "403" ]; then
    echo "expected 403 for /dashboard" >&2
    cat /tmp/apisix-dashboard.txt >&2
    exit 1
fi

echo "wait for keycloak"
token=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    token=$($compose --profile tools run --rm --no-deps curl -s -X POST \
        "http://keycloak:8080/realms/clickhouse/protocol/openid-connect/token" \
        -d "grant_type=password" \
        -d "client_id=clickhouse" \
        -d "client_secret=clickhouse-secret" \
        -d "username=boris" \
        -d "password=boris" || true)
    case "$token" in
        *"access_token"*) break ;;
    esac
    token=""
    sleep 3
done
if [ -z "$token" ]; then
    echo "keycloak did not issue a token" >&2
    exit 1
fi
access_token=$(printf '%s' "$token" | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')

key_only=$(curl -s -o /tmp/apisix-key-only.txt -w "%{http_code}" \
    -H "X-App-Key: $app_key" \
    http://127.0.0.1:9080/)
echo "app key only: $key_only"
if [ "$key_only" != "401" ]; then
    echo "expected 401 with app key and without JWT" >&2
    cat /tmp/apisix-key-only.txt >&2
    exit 1
fi

jwt_only=$(curl -s -o /tmp/apisix-jwt-only.txt -w "%{http_code}" \
    -H "Authorization: Bearer $access_token" \
    -H "Content-Type: text/plain" \
    -d "SELECT 1" \
    "http://127.0.0.1:9080/?query=SELECT%201")
echo "jwt only: $jwt_only"
if [ "$jwt_only" != "401" ]; then
    echo "expected 401 with JWT and without app key" >&2
    cat /tmp/apisix-jwt-only.txt >&2
    exit 1
fi

query_status=$(curl -s -o /tmp/apisix-query.txt -w "%{http_code}" \
    -H "X-App-Key: $app_key" \
    -H "Authorization: Bearer $access_token" \
    -H "Content-Type: text/plain" \
    -d "SELECT 1" \
    "http://127.0.0.1:9080/?query=SELECT%201")
echo "analyst query: $query_status"
cat /tmp/apisix-query.txt
echo
if [ "$query_status" != "200" ]; then
    echo "expected 200 for app key and JWT" >&2
    exit 1
fi

metrics_code=$(curl -s -o /tmp/apisix-metrics.txt -w "%{http_code}" http://127.0.0.1:9091/apisix/prometheus/metrics)
echo "metrics: $metrics_code"
if [ "$metrics_code" != "200" ]; then
    echo "expected 200 from prometheus metrics" >&2
    exit 1
fi
if ! grep -q 'apisix_' /tmp/apisix-metrics.txt; then
    echo "metrics response has no apisix_ series" >&2
    exit 1
fi
head -n 5 /tmp/apisix-metrics.txt
echo

echo "wait for kafka log"
logged=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    $compose exec -T kafka /opt/kafka/bin/kafka-console-consumer.sh \
        --bootstrap-server kafka:9092 \
        --topic clickhouse-gateway-access \
        --partition 0 \
        --offset earliest \
        --timeout-ms 8000 \
        --max-messages 20 > /tmp/apisix-kafka.txt 2>/dev/null || true
    if grep -q 'SELECT 1' /tmp/apisix-kafka.txt; then
        logged=1
        break
    fi
    sleep 2
done
if [ "$logged" != "1" ]; then
    echo "kafka log did not contain the query" >&2
    cat /tmp/apisix-kafka.txt >&2 || true
    $compose logs apisix --tail 40 >&2 || true
    exit 1
fi
python3 - <<'PY'
import base64
import json

rows = []
for line in open("/tmp/apisix-kafka.txt"):
    line = line.strip()
    if not line or line[0] not in "{[":
        continue
    parsed = json.loads(line)
    if isinstance(parsed, list):
        rows.extend(item for item in parsed if isinstance(item, dict))
    elif isinstance(parsed, dict):
        rows.append(parsed)
matched = [item for item in rows if "SELECT 1" in item.get("query", "")]
if not matched:
    raise SystemExit("kafka json has no query containing SELECT 1")
row = matched[-1]

def need(cond, message):
    if not cond:
        raise SystemExit(message)

need(row.get("log_schema_version") == "1", "log_schema_version is not 1")
need("resp_body" not in row, "kafka record contains resp_body")
need("response" not in row, "kafka record contains response")
need(row.get("username") == "boris", "kafka username is %r" % row.get("username"))
need(row.get("consumer") == "app-default", "kafka consumer is %r" % row.get("consumer"))
need(str(row.get("status")) == "200", "kafka status is %r" % row.get("status"))
need(bool(row.get("trace_id")), "kafka trace_id is empty")
blob = json.dumps(row)
need("local-app-key" not in blob, "kafka record contains the app key")
groups = row.get("groups")
if not isinstance(groups, str) or not groups:
    raise SystemExit("kafka groups is empty")
try:
    decoded = base64.b64decode(groups).decode()
except Exception:
    decoded = groups
need("clickhouse-analyst" in decoded, "kafka groups %r has no clickhouse-analyst" % groups)
print("kafka:", {k: row[k] for k in ("username", "groups", "query", "status", "trace_id")})
PY

echo "smoke ok"
