#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
MODE="${1:-run}"
case "$MODE" in
  run|--verify|--status|--logs|--debug) ;;
  *) echo "usage: $0 [--verify|--status|--logs|--debug]" >&2; exit 2 ;;
esac
pkill -x Greytext >/dev/null 2>&1 || true
./scripts/build_app.sh
APP="$PWD/build/Greytext.app"
if [[ "$MODE" == --status ]]; then
  open -n "$APP" --args --show-status
else
  open -n "$APP"
fi
case "$MODE" in
  --verify|--status)
    sleep 2
    pgrep -x Greytext >/dev/null
    echo "Greytext is running: $APP"
    ;;
  --logs)
    /usr/bin/log stream --info --style compact --predicate 'process == "Greytext"'
    ;;
  --debug)
    source scripts/toolchain.sh
    lldb -n Greytext
    ;;
esac
