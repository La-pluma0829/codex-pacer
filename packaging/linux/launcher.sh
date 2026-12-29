#!/bin/bash
# build-run.sh appends a gzip-compressed tar archive after this script.
set -euo pipefail
umask 077
# The dynamic loader interprets these characters in LD_LIBRARY_PATH.
case "${TMPDIR:-/tmp}" in
  *[:\;\$]*) echo "Choose a TMPDIR without loader metacharacters." >&2; exit 1 ;;
esac
work="$(mktemp -d --tmpdir pacer-server.XXXXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
unset TAR_OPTIONS
tail -n +@PAYLOAD_LINE@ -- "$0" | tar -xzf - -C "$work" --no-same-owner
if [[ ! -x "$work/pacer-server" ]]; then
  echo "Cannot execute pacer-server. Set TMPDIR to a writable directory allowing execution." >&2
  exit 1
fi

# Retain the caller's working directory and stdin, including for the interactive
# shell. Forward signals sent to the wrapper PID and wait for graceful shutdown.
if (( $# == 0 )); then set -- --manage; fi
child=
pending=
forward() {
  pending="$1"
  if [[ -n "$child" ]]; then kill -s "$1" "$child" 2>/dev/null || true; fi
}
trap 'forward TERM' TERM
trap 'forward INT' INT
trap 'forward HUP' HUP
# Bash starts asynchronous commands with SIGINT ignored. Reset it before
# exec so the payload can handle forwarded interrupts even in a shell.
env --default-signal=INT LD_LIBRARY_PATH="$work/lib" "$work/pacer-server" "$@" <&0 &
child=$!
if [[ -n "$pending" ]]; then forward "$pending"; fi
while true; do
  pending=
  if wait "$child"; then exit 0; else status=$?; fi
  # A trapped signal interrupts Bash's wait before the child exits.
  if [[ -z "$pending" ]]; then exit "$status"; fi
done
