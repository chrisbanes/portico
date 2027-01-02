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
for client in /bin/bash /usr/bin/osascript /opt/hca/hosted-compute-agent /opt/hca/start_hca.sh /usr/local/opt/runner/provisioner/provisioner /usr/local/opt/runner/runprovisioner.sh; do
  for target in com.apple.VoiceOver com.apple.systemevents; do
    sql="INSERT OR REPLACE INTO access(service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier_type,indirect_object_identifier,flags) VALUES('kTCCServiceAppleEvents','$client',1,2,3,1,0,'$target',0);"
    sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
    sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "$sql"
  done
done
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
try() { # <app> <method>
  local name=$1 how=$2 pid text found="" state
  rm -f /tmp/probe-*.log
  echo "=== VoiceOver | $name | $how"
  open -g -n --env PORTICO_UI_TEST_SCENARIO=online --env "PORTICO_UI_TEST_ROOT=/private/tmp/PorticoUITests-$(uuidgen)" "$dir/$name.app" --args --ui-testing
  sleep 5; pid=$(pgrep -f "$name.app/Contents/MacOS")
  for route in vo-m-m mouse mouse-key control-f8; do
    case "$route" in
      vo-m-m) limited osascript -e 'tell application "System Events"' -e 'key code 46 using {control down, option down}' -e 'delay 0.3' -e 'key code 46 using {control down, option down}' -e 'end tell' ;;
      control-f8) keys 100 "control down" ;;
      mouse) "$dir/drive" "$pid" hover; vo 'tell commander to perform command "move voiceover cursor to mouse pointer"' ;;
      mouse-key) "$dir/drive" "$pid" hover; keys 96 "control down, option down, shift down" ;;
    esac
    sleep 2; phrase "$route"
    for direction in none right left; do
      for _ in {1..7}; do
        text=$(cursor)
        # SwiftUI names the probe's item after its star symbol.
        [[ "$text" == *Probe* || "$text" == *Favorite* || "$text" == *Portico* ]] && { found=$route; break 3; }
        [[ "$direction" == none ]] && break
        [[ "$text" == "missing value" ]] && break 2
        case "$direction" in right) keys 124 "control down, option down" ;; left) keys 123 "control down, option down" ;; esac
        sleep 1; phrase "$direction"
      done
    done
  done
  echo "  focused the item: ${found:-no}; cursor bounds: $(vo 'get bounds of vo cursor')"
  "$dir/drive" "$pid" info | sed 's/^/  /' | grep item:
  "$dir/drive" "$pid" state | sed 's/^/  before: /'
  screencapture -x "$shots/${name// /}-$how-1-focused.png"
  if [[ -n "$found" ]]; then
    case "$how" in
      perform-action) vo 'tell vo cursor to perform action' ;;
      vo-space) keys 49 "control down, option down" ;;
      vo-shift-space) keys 49 "control down, option down, shift down" ;;
    esac
    sleep 3; phrase activated
  fi
  state=$("$dir/drive" "$pid" state); echo "$state" | sed 's/^/  after: /'
  sed 's/^/  log: /' /tmp/probe-*.log 2>/dev/null
  screencapture -x "$shots/${name// /}-$how-2-activated.png"
  summary+="$name | $how | focused=${found:-no} | $([[ "$state" == *"element: true"* ]] && echo opened || echo NOT-opened) | VoiceOver pid $(pgrep -x VoiceOver)"$'\n'
  kill "$pid"; sleep 2
}
for name in Probe-appkit-action Probe-swiftui-window "Portico Dev"; do
  for how in perform-action vo-space vo-shift-space; do try "$name" "$how"; done
done
echo "=== VO SUMMARY"; echo "$summary"
