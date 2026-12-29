#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-$ROOT/output/server/$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)/pacer-server}"
PORT="${PORT:-18420}"
BASE="http://127.0.0.1:$PORT"
unset PACER_CONFIG PACER_SAMPLE
PACER_AUTH_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
export PACER_AUTH_TOKEN
"$BIN" --host 127.0.0.1 --port "$PORT" --demo >/dev/null &
PID=$!
trap 'kill "$PID" 2>/dev/null || true; wait "$PID" || true' EXIT
for _ in {1..30}; do
  kill -0 "$PID"
  if printf 'Authorization: Bearer %s\n' "$PACER_AUTH_TOKEN" | curl -sf --max-time 1 -H @- "$BASE/v1/health" >/dev/null; then break; fi
  sleep 0.3
done
bash "$ROOT/examples/curl/demo.sh" "$BASE" >/dev/null
python3 "$ROOT/examples/python/client.py" "$BASE" >/dev/null
node "$ROOT/examples/node/client.mjs" "$BASE" >/dev/null
python3 "$ROOT/examples/plugin/attention_watch.py" "$BASE" --once
echo "Authenticated demo examples passed"
