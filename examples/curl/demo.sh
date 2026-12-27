#!/usr/bin/env bash
set -euo pipefail
BASE="${1:-http://127.0.0.1:18420}"
TOKEN="${PACER_AUTH_TOKEN:-}"
get() {
  if [[ -n "$TOKEN" ]]; then
    printf 'Authorization: Bearer %s\n' "$TOKEN" | curl -fsS --max-time 5 -H @- "$BASE/v1/$1"
  else
    curl -fsS --max-time 5 "$BASE/v1/$1"
  fi
  echo
}
get health
get meta
get providers
get 'activities?provider=codex'
get quotas
get grok/board
get 'history?provider=codex&limit=5'
get config
