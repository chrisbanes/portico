#!/bin/bash
# run.sh <built dir>: launch each app and print what its status item reports.
set -uo pipefail
dir=$1
for app in "$dir"/Probe-*.app "$dir/before/Portico Dev.app" "$dir/after/Portico Dev.app"; do
  name=$(basename "$app" .app); echo "=== ${app#"$dir"/}"
  PORTICO_UI_TEST_SCENARIO=first-run PORTICO_UI_TEST_ROOT="/private/tmp/PorticoUITests-$(uuidgen)" \
    "$app/Contents/MacOS/$name" --ui-testing >/dev/null 2>&1 &
  pid=$!; sleep 5
  "$dir/drive" "$pid"
  kill "$pid"; wait "$pid" 2>/dev/null || true
done
