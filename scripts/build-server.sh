#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product pacer-server
BINDIR="$(swift build -c "$CONFIG" --product pacer-server --show-bin-path)"
OUT="$ROOT/output/server/$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
mkdir -p "$ROOT/output/server"
STAGE="$(mktemp -d "$OUT.tmp.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
cp "$BINDIR/pacer-server" "$STAGE/"

# SwiftPM emits .resources on Linux and .bundle on macOS.
for suffix in resources bundle; do
  bundle="CodexPacerPortable_PacerCore.$suffix"
  if [[ -d "$BINDIR/$bundle" ]]; then
    cp -R "$BINDIR/$bundle" "$STAGE/"
  fi
done
if [[ ! -d "$STAGE/CodexPacerPortable_PacerCore.resources" && ! -d "$STAGE/CodexPacerPortable_PacerCore.bundle" ]]; then
  echo "Missing PacerCore resources" >&2
  exit 1
fi
(
  cd "$STAGE"
  hash=(sha256sum)
  if command -v shasum >/dev/null; then hash=(shasum -a 256); fi
  find . -type f ! -path ./SHA256SUMS -exec "${hash[@]}" {} + | LC_ALL=C sort -k2 > SHA256SUMS
  "${hash[@]}" -c SHA256SUMS >/dev/null
)

# Replace the package only after successful verification. Never mix old resources into the new build.
if [[ -e "$OUT" ]]; then mv "$OUT" "$STAGE.previous"; fi
if ! mv "$STAGE" "$OUT"; then
  if [[ -e "$STAGE.previous" ]]; then mv "$STAGE.previous" "$OUT"; fi
  exit 1
fi
rm -rf "$STAGE.previous"
echo "$OUT/pacer-server"
