#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product pacer-server
BIN="$(swift build -c "$CONFIG" --product pacer-server --show-bin-path)/pacer-server"
OUT="$ROOT/output/server/$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
mkdir -p "$OUT"
BINDIR="$(dirname "$BIN")"
cp "$BIN" "$OUT/pacer-server"
if [[ -d "$BINDIR/CodexPacerPortable_PacerCore.bundle" ]]; then
  rm -rf "$OUT/CodexPacerPortable_PacerCore.bundle"
  cp -R "$BINDIR/CodexPacerPortable_PacerCore.bundle" "$OUT/"
fi
if command -v shasum >/dev/null; then
  (cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS)
else
  (cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
fi
echo "$OUT/pacer-server"
