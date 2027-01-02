#!/bin/bash
# voiceover.sh <built dir> <shots dir>: real VoiceOver, moved to each item and told to activate it.
set -uo pipefail
dir=$1; shots=$2; mkdir -p "$shots"
limited() { perl -e 'alarm 8; exec @ARGV' "$@" 2>&1; }
vo() { limited osascript -e "tell application \"VoiceOver\" to $1"; }
keys() { limited osascript -e "tell application \"System Events\" to key code $1 using {$2}"; }
cursor() { vo 'get text under cursor of vo cursor'; }
phrase() { echo "  [$1] cursor: $(cursor) | said: $(vo 'get content of last phrase')"; }
# Let this disposable runner script VoiceOver, as @guidepup/setup does.
ps -axo comm= | grep -iE 'hosted-compute|provisioner|runner' | sort -u
for client in $(ps -axo comm= | grep -iE '^/[^ ]*(hosted-compute|provisioner)' | sort -u) /bin/bash /usr/bin/osascript /opt/hca/hosted-compute-agent /opt/hca/start_hca.sh /usr/local/opt/runner/provisioner/provisioner /usr/local/opt/runner/runprovisioner.sh; do
  for target in com.apple.VoiceOver com.apple.systemevents; do
    sql="INSERT OR REPLACE INTO access(service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier_type,indirect_object_identifier,flags) VALUES('kTCCServiceAppleEvents','$client',1,2,3,1,0,'$target',0);"
    sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
    sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
  done
done
defaults write com.apple.HIToolbox AppleDictationAutoEnable -bool false
sudo killall tccd; sleep 2
defaults write com.apple.VoiceOver4/default SCREnableAppleScript -bool true
defaults write com.apple.VoiceOverTraining doNotShowSplashScreen -bool true
sudo mkdir -p /private/var/db/Accessibility
printf a | sudo tee /private/var/db/Accessibility/.VoiceOverAppleScriptEnabled >/dev/null
open -a /System/Library/CoreServices/VoiceOver.app
sleep 15
for _ in {1..5}; do phrase start; sleep 2; done
screencapture -x "$shots/start.png"

summary=""
opened() { [[ "$("$dir/drive" "$pid" state)" == *"element: true"* ]] && echo open || echo closed; }
try() { # <app> <route to the item> <activation>
  local name=$1 route=$2 how=$3 base pid start routed after
  base="$shots/${name// /}-$route-$how"
  rm -f /tmp/probe-*.log
  echo "=== VoiceOver | $name | $route | $how"
  open -g -n --env PORTICO_UI_TEST_SCENARIO=online --env "PORTICO_UI_TEST_ROOT=/private/tmp/PorticoUITests-$(uuidgen)" "$dir/$name.app" --args --ui-testing
  sleep 5; pid=$(pgrep -f "$name.app/Contents/MacOS")
  start=$(opened)
  case "$route" in
    vo-m-m) limited osascript -e 'tell application "System Events"' -e 'key code 46 using {control down, option down}' -e 'key code 46 using {control down, option down}' -e 'end tell' ;;
    mouse) "$dir/drive" "$pid" hover; vo 'tell commander to perform command "move voiceover cursor to mouse pointer"' ;;
    control-f8) keys 100 "control down" ;;
  esac
  sleep 3; routed=$(opened); screencapture -x "$base-1-routed.png"; phrase "$route"
  "$dir/drive" "$pid" info | sed 's/^/  /' | grep item:
  case "$how" in
    vo-space) keys 49 "control down, option down" ;;
    perform-action) vo 'tell vo cursor to perform action' ;;
  esac
  sleep 3; after=$(opened); screencapture -x "$base-2-activated.png"; phrase "$how"
  sed 's/^/  log: /' /tmp/probe-*.log 2>/dev/null
  summary+="$name | $route then $how | at start $start | after $route $routed | after $how $after | VoiceOver pid $(pgrep -x VoiceOver)"$'\n'
  kill "$pid"; sleep 2
}
for name in Probe-appkit-action Probe-swiftui-window "Portico Dev"; do
  try "$name" vo-m-m vo-space
  try "$name" mouse vo-space
  try "$name" mouse perform-action
  try "$name" control-f8 none
done
echo "=== VO SUMMARY"; echo "$summary"
