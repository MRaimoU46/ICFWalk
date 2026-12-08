#!/usr/bin/env bash
# Stops the test directory started by tools/runtime/ldap-up.sh. Its certificates, trust store and
# generated passwords stay in .runtime/ldap for the next run; delete that folder to regenerate them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PID_FILE="$ROOT/.runtime/ldap/server.pid"
if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  kill "$(cat "$PID_FILE")"
  echo "Stopped the test directory (pid $(cat "$PID_FILE"))."
else
  echo "The test directory is not running."
fi
rm -f "$PID_FILE"
