#!/bin/bash
set -eu
server="$(cd "$(dirname "$0")" && pwd)/pacer-server"
if (( $# == 0 )); then set -- --manage; fi
exec "$server" "$@"
