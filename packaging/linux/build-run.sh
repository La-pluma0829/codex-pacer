#!/usr/bin/env bash
set -euo pipefail
stage="$1"
work="$2"
output="$3"
launcher="$(dirname "$0")/launcher.sh"

# ldd includes indirect dependencies such as libdispatch and Foundation ICU.
# Copy the resolved bytes using the SONAME requested by the loader. Leave the
# system C/C++ runtime, SQLite and other distro libraries to the target OS.
mkdir -p "$work/lib"
dependencies="$(LC_ALL=C ldd "$stage/pacer-server")"
if [[ "$dependencies" == *"not found"* ]]; then
  echo "$dependencies" >&2
  exit 1
fi
mapping='^([^[:space:]/]+) => (/.+) \(0x[[:xdigit:]]+\)$'
while read -r line; do
  if [[ "$line" =~ $mapping ]]; then
    name="${BASH_REMATCH[1]}"
    path="${BASH_REMATCH[2]}"
    if [[ "$path" == */lib/swift/linux/* ]]; then
      cp -L "$path" "$work/lib/$name"
    fi
  fi
done <<< "$dependencies"
if [[ ! -f "$work/lib/libswiftCore.so" ]]; then
  echo "Missing Swift runtime in the resolved dependencies of pacer-server." >&2
  exit 1
fi

# Substitute the offset before appending binary data, without reading the
# archive through shell variables or needing a runtime text search.
line=$(( $(wc -l < "$launcher") + 1 ))
sed "s/@PAYLOAD_LINE@/$line/" "$launcher" > "$output"
tar -czf - --owner=0 --group=0 -C "$stage" . -C "$work" lib >> "$output"
chmod 755 "$output"
