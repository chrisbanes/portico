#!/bin/bash
# run.sh <built dir> <shots dir>: every item by every method, in a fresh process each time.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); dir=$1; shots=$2; mkdir -p "$shots"; label=$(basename "$dir")
summary=""
pid=""
start() {
  rm -f /tmp/probe-*.log
  open -n --env PORTICO_UI_TEST_SCENARIO=online --env "PORTICO_UI_TEST_ROOT=/private/tmp/PorticoUITests-$(uuidgen)" "$dir/$1.app" --args --ui-testing
  for _ in {1..20}; do pid=$(pgrep -f "$1.app/Contents/MacOS") && break; sleep 0.5; done
  sleep 3
}
stop() { kill "$pid" 2>/dev/null; while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done; }
for name in Probe-appkit-menu Probe-appkit-action Probe-appkit-expanded Probe-swiftui-window Probe-swiftui-menu "Portico Dev"; do
  for how in info press system-events hit-press mouse keyboard; do
    start "$name"
    echo "=== $label | $name | $how"
    [[ "$how" == info ]] || "$dir/drive" "$pid" state | sed 's/^/before: /'
    if [[ "$how" == system-events ]]; then
      osascript -l JavaScript "$here/click.js" "$name" 2>&1
    else "$dir/drive" "$pid" "$how" 2>&1; fi
    sleep 2
    state=$("$dir/drive" "$pid" state); echo "$state"
    cat /tmp/probe-*.log 2>/dev/null
    screencapture -x "$shots/$label-${name// /}-$how.png"
    summary+="$label | $name | $how | $([[ "$state" == *"element: true"* ]] && echo settings-found || echo no-settings) | $(cat /tmp/probe-*.log 2>/dev/null | grep -v READY | awk '{$1=""; print}' | tr '\n' ';')"$'\n'
    stop
  done
done
echo "=== SUMMARY"; echo "$summary"
echo "$summary" >>"$shots/summary.txt"
