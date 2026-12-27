#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-$ROOT/.build/out/Products/Debug-linux-x86_64/pacer-server}"
PORT="${PORT:-18420}"
"$BIN" --host 0.0.0.0 --port "$PORT" --demo >/tmp/pacer-nonloopback.log 2>&1 && { echo "expected non-loopback refusal"; exit 1; } || test "$?" -eq 2
"$BIN" --host 127.0.0.1 --port "$PORT" --demo >/tmp/pacer-demo-ci.log 2>&1 &
PID=$!
trap 'kill $PID >/dev/null 2>&1 || true' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do
  curl -sf "http://127.0.0.1:${PORT}/v1/health" >/dev/null && break
  sleep 0.3
done
curl -sf "http://127.0.0.1:${PORT}/v1/health" | grep -q '"ok":true'
curl -sf "http://127.0.0.1:${PORT}/v1/activities" | grep -q '"available":true'
curl -sf "http://127.0.0.1:${PORT}/v1/quotas" | grep -q '"available":true'
SSE="$(curl -sS -N --max-time 2 "http://127.0.0.1:${PORT}/v1/stream" || true)"
printf '%s\n' "$SSE" | grep -q 'event: heartbeat'
python3 "$ROOT/examples/python/client.py" "http://127.0.0.1:${PORT}"
node "$ROOT/examples/node/client.mjs" "http://127.0.0.1:${PORT}"
python3 "$ROOT/examples/plugin/attention_watch.py" "http://127.0.0.1:${PORT}" --once
echo "demo examples passed"
