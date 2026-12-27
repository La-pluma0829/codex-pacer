#!/usr/bin/env bash
set -euo pipefail
BASE="${1:-http://127.0.0.1:18420}"
TOKEN="${PACER_AUTH_TOKEN:-}"
AUTH=()
if [[ -n "$TOKEN" ]]; then AUTH=(-H "Authorization: Bearer $TOKEN"); fi
curl -sf "${AUTH[@]}" "$BASE/v1/health"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/meta"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/providers"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/activities?provider=codex"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/quotas"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/grok/board"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/history?provider=codex&limit=5"; echo
curl -sf "${AUTH[@]}" "$BASE/v1/config"; echo
