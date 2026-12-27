#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CONFIG="${1:-release}"
swift build -c "$CONFIG" --product pacer-server
BINDIR="$(swift build -c "$CONFIG" --product pacer-server --show-bin-path)"
host="$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)"
OUT="$ROOT/output/server/$host"
mkdir -p "$ROOT/output/server" "$ROOT/output/deliverables"
STAGE="$(mktemp -d "$OUT.tmp.XXXXXX")"
work=
trap 'rm -rf "$STAGE" "${work:-}"' EXIT
work="$(mktemp -d "$ROOT/output/deliverables/.tmp.XXXXXX")"
cp "$BINDIR/pacer-server" "$STAGE/"
cp docs/server-api.md openapi.yaml LICENSE "$STAGE/"
mkdir "$STAGE/licenses"
cp native/Sources/CGzip/vendor/LICENSE "$STAGE/licenses/zlib.txt"
cp native/Sources/CZstd/LICENSE "$STAGE/licenses/zstd.txt"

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

hash=(sha256sum)
if command -v shasum >/dev/null; then hash=(shasum -a 256); fi

# Replace each directory only after verification, never merging stale files.
replace_directory() {
  local source="$1" destination="$2"
  if [[ -e "$destination" ]]; then mv "$destination" "$source.previous"; fi
  if ! mv "$source" "$destination"; then
    if [[ -e "$source.previous" ]]; then mv "$source.previous" "$destination"; fi
    return 1
  fi
  rm -rf "$source.previous"
}

mkdir "$work/dist"
case "$host" in
  linux-x86_64)
    platform=linux-x64
    file="pacer-server-$platform.run"
    cp windows/ThirdParty/Swift/*.txt "$STAGE/licenses/"
    for package in swift-crypto swift-asn1; do
      if [[ -f ".build/checkouts/$package/LICENSE.txt" ]]; then
        cp ".build/checkouts/$package/LICENSE.txt" "$STAGE/licenses/$package.txt"
      fi
    done
    bash packaging/linux/build-run.sh "$STAGE" "$work" "$work/dist/$file"
    ;;
  darwin-arm64|darwin-x86_64)
    platform=macos-arm64
    if [[ "$host" == darwin-x86_64 ]]; then platform=macos-x64; fi
    file="pacer-server-$platform.dmg"
    cp "packaging/macos/Pacer Server.command" "$STAGE/"
    chmod 755 "$STAGE" "$STAGE/Pacer Server.command"
    codesign --force --sign - --timestamp=none "$STAGE/pacer-server"
    codesign --verify --strict "$STAGE/pacer-server"
    hdiutil create -quiet -volname "Pacer Server" -fs HFS+ -format UDZO \
      -srcfolder "$STAGE" "$work/dist/$file"
    codesign --force --sign - --timestamp=none --identifier com.codexpacer.server.dmg "$work/dist/$file"
    codesign --verify --strict "$work/dist/$file"
    ;;
  *) platform= ;; # Retain local CLI builds on other architectures.
esac
if [[ -n "$platform" ]]; then
  (
    cd "$work/dist"
    "${hash[@]}" "$file" > SHA256SUMS
    "${hash[@]}" -c SHA256SUMS
  )
  replace_directory "$work/dist" "$ROOT/output/deliverables/$platform"
  echo "$ROOT/output/deliverables/$platform/$file"
fi
(
  cd "$STAGE"
  find . -type f ! -path ./SHA256SUMS -exec "${hash[@]}" {} + | LC_ALL=C sort -k2 > SHA256SUMS
  "${hash[@]}" -c SHA256SUMS >/dev/null
)
replace_directory "$STAGE" "$OUT"
echo "$OUT/pacer-server"
