#!/bin/bash
# voiceover.sh <built dir> <shots dir>: real VoiceOver, moved to each item and told to activate it.
set -uo pipefail
dir=$1; shots=$2; mkdir -p "$shots"; label=$(basename "$dir")
vo() { perl -e 'alarm 6; exec @ARGV' osascript -e "tell application \"VoiceOver\" to $1" 2>&1; }
phrase() { echo "  [$1] cursor: $(vo 'get text under cursor of vo cursor') | said: $(vo 'get content of last phrase')"; }
if ! pgrep -x VoiceOver >/dev/null; then
  # Let this disposable runner script VoiceOver, as @guidepup/setup does.
  for client in /bin/bash /usr/bin/osascript /opt/hca/hosted-compute-agent /opt/hca/start_hca.sh /usr/local/opt/runner/provisioner/provisioner /usr/local/opt/runner/runprovisioner.sh; do
    for target in com.apple.VoiceOver com.apple.systemevents; do
      sql="INSERT OR REPLACE INTO access(service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier_type,indirect_object_identifier,flags) VALUES('kTCCServiceAppleEvents','$client',1,2,3,1,0,'$target',0);"
      sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
      sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
    done
  done
  defaults write com.apple.VoiceOver4/default SCREnableAppleScript -bool true
  defaults write com.apple.VoiceOverTraining doNotShowSplashScreen -bool true
  sudo mkdir -p /private/var/db/Accessibility
  printf a | sudo tee /private/var/db/Accessibility/.VoiceOverAppleScriptEnabled >/dev/null
  open -a /System/Library/CoreServices/VoiceOver.app
  sleep 15
fi
echo "VoiceOver process: $(pgrep -lx VoiceOver)"
vo 'output "probe says hello"'; phrase start
screencapture -x "$shots/vo-$label-start.png"
if [[ "$(vo 'get content of last phrase')" != *"probe says hello"* ]]; then
  echo "VoiceOver does not answer AppleScript"
  sudo log show --last 1m --style compact --predicate 'process == "tccd" OR process == "VoiceOver"' | grep -i "voiceover" | tail -60
  exit 1
fi
for name in Probe-appkit-menu Probe-swiftui-window "Portico Dev"; do
  rm -f /tmp/probe-*.log
  echo "=== VoiceOver | $label | $name"
  open -n --env PORTICO_UI_TEST_SCENARIO=online --env "PORTICO_UI_TEST_ROOT=/private/tmp/PorticoUITests-$(uuidgen)" "$dir/$name.app" --args --ui-testing
  sleep 5; pid=$(pgrep -f "$name.app/Contents/MacOS")
  echo "  move to status menu: $(vo 'tell vo cursor to move to status menu')"; sleep 2; phrase "status menu"
  found=""
  for direction in right left; do
    for _ in {1..14}; do
      text=$(vo 'get text under cursor of vo cursor')
      [[ "$text" == *"Probe"* || "$text" == *"Portico Dev"* ]] && { found=1; break 2; }
      vo "tell vo cursor to move $direction" >/dev/null; sleep 1; phrase "$direction"
    done
  done
  screencapture -x "$shots/vo-$label-${name// /}-focused.png"
  echo "  focused the item: ${found:-no}"
  "$dir/drive" "$pid" state | sed 's/^/  before: /'
  [[ -n "$found" ]] && { echo "  perform action: $(vo 'tell vo cursor to perform action')"; sleep 3; phrase activated; }
  "$dir/drive" "$pid" state | sed 's/^/  after: /'
  sed 's/^/  /' /tmp/probe-*.log 2>/dev/null
  echo "  VoiceOver still running: $(pgrep -lx VoiceOver)"
  screencapture -x "$shots/vo-$label-${name// /}-activated.png"
  kill "$pid"; sleep 1
done
