#!/bin/bash

# Checks release-check.sh against a fake Mac in a temporary directory. Every
# command that could change or reach anything is a stub, and PATH holds only
# stubs and file tools, so nothing touches the real HOME, /Applications,
# launchd or network. Needs macOS, for plutil.
# shellcheck disable=SC1091,SC2329 # the sourced script calls the stubs

set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

bin="$root/bin"
mkdir "$bin"
for tool in awk cat chmod cp diff grep jq ln ls mkdir mktemp mv plutil rm sed shasum; do
  ln -s "$(command -v "$tool")" "$bin/$tool"
done
for tool in codesign curl date defaults ditto dscacheutil hdiutil id ifconfig launchctl lsof mdfind mdutil \
  open pgrep pkill killall osascript sleep spctl stat sw_vers sysctl; do
  printf '#!/bin/sh\necho "UNSTUBBED %s" >>"%s/unstubbed"\nexit 99\n' "$tool" "$root" >"$bin/$tool"
  chmod +x "$bin/$tool"
done
PATH="$bin"

source "$here/release-check.sh"
set +e +o pipefail

# --- The fake Mac ------------------------------------------------------------

log() { echo "$*" >>"$W/log"; }
has() { [[ -e "$W/$1" ]]; }
value() { cat "$W/$1" 2>/dev/null; }
put() { echo "$2" >"$W/$1"; }
next_pid() {
  local pid=$(($(value last_pid) + 1))
  put last_pid "$pid"
  echo "$pid"
}

id() { if [[ "$1" == -u ]]; then value uid; else echo tester; fi; }
dscacheutil() {
  if [[ "$2" == host ]]; then value resolved || true; else echo "name: tester" && echo "dir: $(value real_home)"; fi
}
sw_vers() { echo 27.0; }
# At least 20 fake seconds, so that a timeout takes few polls.
sleep() {
  put clock $(($(value clock) + ($1 < 20 ? 20 : $1)))
  ! has late_tsnet || command mv "$W/late_tsnet" "$W/real/Library/Application Support/Portico/tsnet"
  ! has late_identity || command mv "$W/late_identity" "$W/pref/BackgroundServiceRegisteredIdentity"
}
# As lsof does on macOS, a running process follows its file when that is moved.
mv() {
  local f path
  if [[ "${*: -1}" == "$app" ]]; then
    has app_locked && return 1
    if has app_locked_once; then
      rm "$W/app_locked_once"
      return 1
    fi
  fi
  command mv "$@" || return
  for f in "$W"/exe/*; do
    [[ -f "$f" ]] || continue
    path=$(cat "$f")
    [[ "$path" != "$1/"* ]] || echo "$2/${path#"$1"/}" >"$f"
  done
}
date() { if [[ "$1" == -u ]]; then echo 12:00:00; else value clock; fi; }
ifconfig() { value ifconfig; }
sysctl() { value boot; }
mdutil() { value indexing; }
mdfind() {
  has mdfind_broken && return 1
  value copies || true
}
codesign() { ! has codesign_rejects; }
spctl() { ! has spctl_rejects; }
pgrep() {
  if has pgrep_broken; then return 3; fi
  [[ -s "$W/proc/$2" ]] || return 1
  cat "$W/proc/$2"
}
lsof() { echo "p$3" && echo "n$(value "exe/$3")"; }
kill() {
  local f
  log "kill $1"
  # The v0.0.2 helper goes with its app.
  [[ "$(value proc/Portico)" != "$1" ]] || has helper_stays || rm -f "$W/proc/portico-helper"
  for f in "$W"/proc/*; do [[ "$(cat "$f")" != "$1" ]] || rm "$f"; done
}
defaults() {
  if has defaults_broken; then
    echo "cfprefsd is unavailable" >&2
    return 1
  fi
  if [[ $# -eq 2 ]]; then
    has prefs && return 0
    if has missing_message; then value missing_message >&2; else echo "Domain $2 does not exist" >&2; fi
    return 1
  fi
  cat "$W/pref/$3" 2>/dev/null
}
start_service() {
  local pid
  pid=$(next_pid)
  put job "$pid"
  put proc/portico-service "$pid"
  put "exe/$pid" "$app/Contents/Helpers/portico-service"
}
stop_service() { rm -f "$W/job" "$W/proc/portico-service"; }
launchctl() {
  case "$1 $2" in
    "getenv TS_AUTHKEY")
      value launchd_key
      ! has getenv_broken
      ;;
    "print gui/501") ! has no_gui ;;
    "print gui/501/$LABEL")
      has job && printf '\tstate = running\n\tpid = %s\n' "$(value job)" && return 0
      return "$(value job_rc)"
      ;;
    "kickstart -k")
      log "launchctl kickstart"
      start_service
      ;;
    *) log "launchctl $*" ;;
  esac
}
hdiutil() {
  local mount dmg build contents
  if [[ "$1" == detach ]]; then
    log detach
    rm -rf "${2:?}/Portico.app"
    return 0
  fi
  has mount_fails && return 1
  mount=$5 dmg=$6
  build=$(cat "$dmg")
  contents="$mount/Portico.app/Contents"
  mkdir -p "$contents/Helpers" "$contents/MacOS"
  printf '{"CFBundleIdentifier":"%s","CFBundleShortVersionString":"0.0.3"}' "$(value bundle_id)" >"$contents/Info.plist"
  if [[ "$build" == old ]]; then
    echo helper >"$contents/Helpers/portico-helper"
  else
    echo "service-$build" >"$contents/Helpers/portico-service"
    echo cli >"$contents/Helpers/portico"
  fi
  echo app >"$contents/MacOS/Portico"
  chmod +x "$contents"/Helpers/* "$contents/MacOS/Portico"
}
ditto() {
  log "ditto"
  cp -R "$1" "$2"
  ! has ditto_fails
}
seed_data() {
  local service="$W/real/Library/Application Support/Portico/service"
  mkdir -p "$service/guard"
  echo '{"schema":1,"generation":"0","phase":"committed","sources":{}}' >"$service/manifest.json"
  echo '{"schema":1,"source":"","files":{"installation-v4.json":{"present":false},"installation-v5.json":{"present":false}}}' \
    >"$service/guard/checkpoint.json"
}
# What the service does to v0.0.2 data.
convert_data() {
  local data service name
  data="$W/real/Library/Application Support/Portico"
  service="$data/service"
  mkdir -p "$service/guard/originals"
  cp "$data/installation-v4.json" "$service/guard/originals/"
  for name in installation-v4.json installation-v5.json; do printf '%s' "$GUARD" >"$data/$name"; done
  echo '{"schema":1,"source":"installation-v4.json","files":{}}' >"$service/guard/checkpoint.json"
  echo '{"schema":1,"generation":"0","phase":"committed","sources":{}}' >"$service/manifest.json"
  make_portal release-check enabled online private off
  ! has convert_hook || eval "$(value convert_hook)"
}
stat() { value flags; }
open() {
  local pid hash
  log open
  pid=$(next_pid)
  put proc/Portico "$pid"
  put "exe/$pid" "$app/Contents/MacOS/Portico"
  if [[ -e "$app/Contents/Helpers/portico-helper" ]]; then
    put proc/portico-helper "$(next_pid)"
    return 0
  fi
  [[ "$(value pref/BackgroundServiceTurnedOff)" != 1 ]] || return 0
  hash=$(sha_of "$app/Contents/Helpers/portico-service")
  if has keeps_service; then return 0; fi
  if ! has job || [[ "$(value pref/BackgroundServiceRegisteredIdentity)" != "$hash" ]]; then start_service; fi
  if has slow_identity; then put late_identity "$hash"; else put pref/BackgroundServiceRegisteredIdentity "$hash"; fi
  if [[ -e "$W/real/Library/Application Support/Portico/installation-v4.json" ]]; then
    [[ -e "$W/real/Library/Application Support/Portico/service/manifest.json" ]] || convert_data
  else
    seed_data
  fi
}

# --- Fake Portals and network ------------------------------------------------

portal() { mkdir -p "$W/p/$1" && put "p/$1/$2" "$3"; }
make_portal() { # make_portal <name> <desired> <state> <public> <status>
  portal "$1" desired "$2"
  portal "$1" state "$3"
  portal "$1" public "$4"
  portal "$1" status "$5"
  portal "$1" port 8787
}
portico() {
  local command=$1 name=${2:-} p
  log "portico $*"
  p="p/$name"
  case "$command" in
    list | logging) ;;
    status)
      has "$p" || return 3
      printf '{"portal":{"desiredState":"%s","publicAccess":"%s","destination":{"kind":"localApp","port":%s},' \
        "$(value "$p/desired")" "$(value "$p/public")" "$(value "$p/port")"
      printf '"connection":{"state":"%s","publicAccessStatus":"%s","freshness":"current","assignedName":"%s","portalURL":"%s"}}}\n' \
        "$(value "$p/state")" "$(value "$p/status")" "$(value "$p/assigned" || echo "$name")" \
        "$(value "$p/url" || value portal_url)"
      ;;
    create)
      make_portal "$name" enabled authenticating private off
      [[ -z "$(value launchd_key)" ]] || portal "$name" state online
      ;;
    login)
      echo "portico: sign in at https://login.tailscale.com/a/fake" >&2
      portal "$name" state online
      ;;
    start)
      portal "$name" desired enabled
      portal "$name" state "$(value start_state)"
      [[ "$(value "$p/public")" != public ]] || portal "$name" status enabled
      ;;
    stop)
      portal "$name" desired stopped
      portal "$name" state stopped
      portal "$name" status off
      ;;
    make-public)
      portal "$name" public public
      if has funnel_granted; then
        portal "$name" status enabled
        echo '{"wait":{"satisfied":true}}'
      else
        portal "$name" status blocked
        echo '{"wait":{"satisfied":false,"reason":"blocked"}}'
        return 7
      fi
      ;;
    retry-public)
      has funnel_granted || return 7
      portal "$name" status enabled
      ;;
    make-private)
      portal "$name" public private
      portal "$name" status off
      ;;
    diagnostics)
      printf '  Public Access: public\n  Public Access status: blocked\n  Public Access guidance: grant it\n'
      ;;
  esac
}
curl() {
  local url=${*: -1}
  log "curl $url"
  if [[ "$*" == *"$OBSERVER_PROXY"* ]]; then
    printf '%s\n\n%s' "$(value page)" "$(value tailnet_code)"
    return 0
  fi
  case "$url" in
    http://127.0.0.1:8787/) value page ;;
    "$CONTROL_URL")
      has offline && return 6
      if has captive; then echo "<HTML>sign in to this network</HTML>"; else echo "<BODY>Success</BODY>"; fi
      ;;
    *)
      if ! has offline && { has leak || [[ "$(value "p/release-check/status")" == enabled ]]; }; then
        printf '%s\n\n%s %s' "$PAGE" "$(value http_code)" "$(value remote_ip)"
      else
        printf '\n000 %s' "$(value down_ip)"
        return 6
      fi
      ;;
  esac
}

# --- Scenarios ---------------------------------------------------------------

count=0
failures=0

# A clean Mac with two DMGs.
fresh() {
  count=$((count + 1))
  W="$root/world$count"
  mkdir -p "$W/real/Library/Application Support" "$W/Applications" "$W/pref" "$W/proc" "$W/exe" "$W/p"
  apps="$W/Applications"
  app="$apps/Portico.app"
  export HOME="$W/real"
  unset CFFIXED_USER_HOME RELEASE_CHECK_OBSERVER GITHUB_ACTIONS RUNNER_ENVIRONMENT GITHUB_RUN_ID GITHUB_RUN_ATTEMPT
  : >"$W/log"
  put flags uchg
  put tailnet_code 200
  put start_state online
  put stopped_node nodeStopped
  put real_home "$W/real"
  put uid 501
  put clock 1000
  put last_pid 100
  put job_rc 113
  put indexing "Indexing enabled."
  put bundle_id dev.chrisbanes.Portico
  put ifconfig "inet 192.168.1.2 netmask 0xffffff00"
  put boot boot-one
  put page "$PAGE"
  put portal_url https://release-check.example.ts.net
  put http_code 200
  put remote_ip 203.0.113.5
  echo candidate >"$W/candidate.dmg"
  echo previous >"$W/previous.dmg"
}

# A Mac that register has set up, with the candidate running.
owned() {
  fresh
  local marker_dir="$W/real/Library/Application Support/portico-release-check"
  mkdir -m 700 "$marker_dir"
  sha_of "$W/candidate.dmg" >"$marker_dir/candidate"
  hdiutil attach -readonly -nobrowse -mountpoint "$apps" "$W/candidate.dmg"
  open
  : >"$W/log"
}

# The same, after portals: previous build installed, both Portals created.
with_portals() {
  owned
  make_portal release-check enabled online private off
  make_portal release-stopped stopped stopped private off
  local recorded="$W/real/Library/Application Support/portico-release-check/url"
  hash_of "$(value portal_url)" >"$recorded"
  cp "$recorded" "$recorded-stopped"
}

# A signed-in tailnet client that sees these devices, all named release-check,
# and the one for release-stopped.
observer() { # observer <node ID...>
  local id peers=""
  export RELEASE_CHECK_OBSERVER="$W/observer"
  mkdir -p "$W/observer"
  for id in "$@"; do
    peers="$peers\"nodekey:$id\":{\"ID\":\"$id\",\"HostName\":\"release-check\",\"DNSName\":\"release-check.example.ts.net.\"},"
  done
  id=$(value stopped_node)
  peers="$peers\"nodekey:$id\":{\"ID\":\"$id\",\"HostName\":\"release-stopped\",\"DNSName\":\"release-stopped.example.ts.net.\"},"
  echo "{\"Peer\":{$peers\"nodekey:x\":{\"ID\":\"nodeOther\",\"HostName\":\"other\",\"DNSName\":\"other.example.ts.net.\"}}}" >"$W/observer/status"
  # shellcheck disable=SC2016 # the written script expands them
  printf '#!/bin/sh\n[ "$1" = --socket ] && [ "$3 $4" = "status --json" ] && cat "%s/observer/status"\n' "$W" >"$W/observer/tailscale"
  chmod +x "$W/observer/tailscale"
}

# A clean GitHub-hosted runner with the published v0.0.2.
runner() {
  fresh
  export GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=github-hosted GITHUB_RUN_ID=77 GITHUB_RUN_ATTEMPT=1
  observer nodeOne
  put portal_url https://release-check.example.ts.net/
  echo old >"$W/old.dmg"
  # shellcheck disable=SC2034 # release-check.sh reads it
  old_sha256=$(sha_of "$W/old.dmg")
}

# What v0.0.2 saves when the Portal is added. The arguments replace its name
# and add a second Portal.
old_data() { # old_data [name] [more Portals]
  local data="$W/real/Library/Application Support/Portico"
  mkdir -p "$data/tsnet/id-one"
  printf '{"version":4,"portals":[{"id":"ID-ONE","name":"%s","destination":{"kind":"localApp","port":8787},"createdAt":1,"desiredState":"enabled","lifecycle":"active"}%s],"alerts":[],"operationalLogging":"disabled","launchAtLoginOffer":"notOffered"}' \
    "${1:-release-check}" "${2:-}" >"$data/installation-v4.json"
}

# The same runner with v0.0.2 running, its Portal recorded, and no key.
old_portico() {
  runner
  run upgrade-install "$W/old.dmg" "$W/candidate.dmg"
  old_data
  run upgrade-record
  : >"$W/log"
}

public_enabled() {
  with_portals
  portal release-check public public
  portal release-check status enabled
  put funnel_granted yes
}

run() {
  # Not in a condition, so that set -e works inside.
  (
    set -euo pipefail
    main "$@"
  ) >"$W/out" 2>&1
  rc=$?
}

wrong() {
  failures=$((failures + 1))
  echo "not ok: $scenario: $*" >&2
  sed 's/^/    /' "$W/out" >&2
  sed 's/^/    log: /' "$W/log" >&2
}

# Nothing private may be printed, apart from the sign-in URL. The fake
# /Applications stands in for the real one.
check_output() {
  sed "s|$apps|/Applications|g" "$W/out" | grep -E "ts\.net|$root|203\.0\.113|100\.64\.|/Users/|tskey-|node(One|Two|Other|Stopped|New)" >/dev/null &&
    wrong "printed something private"
  has ../unstubbed && wrong "$(cat "$root/unstubbed")"
}

ok() { # ok <scenario> <command...>
  scenario=$1
  shift
  run "$@"
  [[ $rc -eq 0 ]] || wrong "exit $rc, expected success"
  check_output
}

no() { # no <scenario> <expected message> <command...>
  scenario=$1
  local message=$2
  shift 2
  run "$@"
  [[ $rc -eq 1 ]] || wrong "exit $rc, expected 1"
  [[ $(grep -c '^FAIL' "$W/out") -eq 1 ]] || wrong "expected one FAIL line"
  grep -F "$message" "$W/out" >/dev/null || wrong "no \"$message\""
  check_output
}

called() { grep -E "$1" "$W/log" >/dev/null; }
logged() { called "$1" || wrong "expected: $1"; }
not_logged() { if called "$1"; then wrong "unexpected: $1"; fi; }
says() { grep -F "$1" "$W/out" >/dev/null || wrong "no \"$1\""; }

# The refusals below must happen before anything is installed, opened, stopped,
# restarted, changed or fetched.
readonly CHANGES='^(ditto|open|kill|launchctl|portico|curl)'
untouched() { not_logged "$CHANGES"; }
leftovers() { if compgen -G "$apps/.portico-release-check.*" >/dev/null; then wrong "left staging behind"; fi; }

refused_clean() { # refused_clean <scenario> <message>
  no "register: $1" "$2" register "$W/candidate.dmg"
  untouched
  [[ ! -e "$W/real/Library/Application Support/portico-release-check" ]] || wrong "wrote the marker"
}

# Who and where.
fresh
put uid 0
refused_clean root "as root"
fresh
put real_home "$W/elsewhere"
refused_clean "another HOME" "real home"
fresh
put real_home ""
refused_clean "unknown home" "real home"
fresh
export CFFIXED_USER_HOME="$W/elsewhere"
refused_clean CFFIXED_USER_HOME "real home"

# Not a clean Mac, or a probe that cannot answer.
data() { echo "$W/real/Library/Application Support/Portico"; }
fresh
mkdir "$(data)"
refused_clean "data directory" "data already exists"
fresh
ln -s "$W/nowhere" "$(data)"
refused_clean "dangling data link" "data already exists"
fresh
put prefs yes
refused_clean preferences "preferences already exist"
fresh
put defaults_broken yes
refused_clean "defaults error" "could not check for Portico preferences"
fresh
put no_gui yes
refused_clean "no GUI session" "login session"
fresh
put job 7
refused_clean "loaded job" "service is loaded"
fresh
put job_rc 5
refused_clean "launchctl error" "launchd could not say"
for name in Portico portico-helper portico-service; do
  fresh
  put "proc/$name" 7
  refused_clean "$name running" "$name is running"
done
fresh
put pgrep_broken yes
refused_clean "pgrep error" "could not be listed"
fresh
mkdir "$app"
refused_clean "installed app" "already exists"
fresh
ln -s "$W/nowhere" "$app"
refused_clean "dangling app link" "already exists"
fresh
put indexing "Indexing disabled."
refused_clean "no Spotlight" "indexing is off"
fresh
put copies /Users/x/Portico.app
refused_clean "another copy" "another copy"
fresh
chmod 000 "$W/real/Library/Application Support"
refused_clean "unreadable support" "Application Support"
chmod 700 "$W/real/Library/Application Support"
fresh
put prefs yes
refused_clean "points at step 6" "step 6"

fresh
put missing_message "Error: Domain 'dev.chrisbanes.Portico' not found."
ok "macOS 27 wording" register "$W/candidate.dmg"
fresh
put missing_message "Error: Domain 'com.example.Other' not found."
refused_clean "another domain not found" "could not check for Portico preferences"
fresh
put mdfind_broken yes
refused_clean "Spotlight error" "could not be searched"

# A DMG that cannot be trusted is never copied, and sets nothing up.
fresh
rm "$W/candidate.dmg"
refused_clean "no DMG" "does not exist"
fresh
put mount_fails yes
refused_clean "bad DMG" "could not mount"
fresh
put bundle_id com.example.Other
refused_clean "other app" "is not Portico"
fresh
put codesign_rejects yes
refused_clean "bad signature" "codesign rejects"
fresh
put spctl_rejects yes
refused_clean "not notarized" "Gatekeeper rejects"
logged detach

# register: success, a safe rerun, and an interrupted first run.
fresh
ok "register" register "$W/candidate.dmg"
logged '^ditto'
logged '^portico logging disabled'
logged '^kill'
[[ -d "$app" ]] || wrong "not installed"
leftovers
not_logged '^launchctl kickstart'
: >"$W/log"
ok "register rerun" register "$W/candidate.dmg"
says "continuing an earlier register"
not_logged '^(ditto|launchctl kickstart)'
echo changed >"$app/Contents/MacOS/Portico"
ok "register over another build with the same service" register "$W/candidate.dmg"
logged '^ditto'
logged '^launchctl kickstart'
put "exe/$(value job)" /removed
: >"$W/log"
ok "register with the service running a removed file" register "$W/candidate.dmg"
not_logged '^ditto'
logged '^launchctl kickstart'

fresh
mkdir -m 700 "$W/real/Library/Application Support/portico-release-check"
sha_of "$W/candidate.dmg" >"$W/real/Library/Application Support/portico-release-check/candidate"
put prefs yes
ok "register resumes before the service ran" register "$W/candidate.dmg"
no "register with another DMG" "different DMG" register "$W/previous.dmg"
rm "$(data)/service/manifest.json"
: >"$W/log"
no "register over unfinished data" "Start over" register "$W/candidate.dmg"
untouched
rm -rf "$(data)"
put proc/portico-helper 7
: >"$W/log"
no "register resume with an old helper" "older Portico" register "$W/candidate.dmg"
untouched

# Every later command refuses unless register set the Mac up and the candidate
# created the data.
later_commands() { # later_commands <scenario> <message>
  local command
  for command in turned-off turned-on "portals previous.dmg" "update candidate.dmg" \
    "update-turned-off previous.dmg candidate.dmg" \
    "update-without-portals previous.dmg candidate.dmg" public-blocked public-enable public-restart \
    public-after-reboot public-stop-start public-private "login-item on"; do
    : >"$W/log"
    # shellcheck disable=SC2086
    (
      cd "$W" || exit
      run $command
      exit "$rc"
    )
    rc=$?
    scenario="$command: $1"
    [[ $rc -ne 0 ]] || wrong "succeeded, expected a refusal"
    grep -F "$2" "$W/out" >/dev/null || wrong "no \"$2\""
    untouched
    check_output
  done
}
checkpoint() { echo "$(data)/service/guard/checkpoint.json"; }

with_portals
rm -rf "$W/real/Library/Application Support/portico-release-check"
later_commands "no marker" "register has not run"
with_portals
mv "$W/real/Library/Application Support/portico-release-check" "$W/marker"
ln -s "$W/marker" "$W/real/Library/Application Support/portico-release-check"
later_commands "marker link" "register has not run"
with_portals
echo '{"schema":1,"source":"installation-v4.json","files":{"installation-v4.json":{"present":true},"installation-v5.json":{"present":false}}}' >"$(checkpoint)"
later_commands "converted data" "not data that a candidate created"
with_portals
echo '{"schema":1,"source":"","files":{"installation-v4.json":{"present":true},"installation-v5.json":{"present":false}}}' >"$(checkpoint)"
later_commands "an original record" "not data that a candidate created"
with_portals
echo '{"schema":1,"source":"","files":{"installation-v4.json":{"present":false},"installation-v5.json":{"present":true}}}' >"$(checkpoint)"
later_commands "an original v5 record" "not data that a candidate created"
with_portals
echo '{"schema":2,"source":"","files":{"installation-v4.json":{"present":false},"installation-v5.json":{"present":false}}}' >"$(checkpoint)"
later_commands "unknown checkpoint schema" "not data that a candidate created"
with_portals
echo '{"schema":2,"phase":"committed"}' >"$(data)/service/manifest.json"
later_commands "unknown manifest schema" "not data that a candidate created"
with_portals
command mv "$(data)" "$W/linked"
ln -s "$W/linked" "$(data)"
later_commands "data link" "not data that a candidate created"
with_portals
rm "$(checkpoint)"
later_commands "no checkpoint" "not data that a candidate created"
with_portals
rm "$(data)/service/manifest.json"
later_commands "no manifest" "not data that a candidate created"
with_portals
echo '{"schema":1,"phase":"staged"}' >"$(data)/service/manifest.json"
later_commands "uncommitted manifest" "not data that a candidate created"
with_portals
echo '{"schema":1}' >"$(data)/service/migration-failed.json"
later_commands "failed migration" "not data that a candidate created"
with_portals
rm -rf "$(data)"
later_commands "no data" "not data that a candidate created"

# Only the installed app is ever signalled.
with_portals
put "exe/$(value proc/Portico)" /Volumes/Portico/Portico.app/Contents/MacOS/Portico
put pref/BackgroundServiceTurnedOff 1
stop_service
no "another Portico is running" "other than" turned-off
not_logged '^(kill|open)'

# A failed copy leaves the installed app alone.
with_portals
put ditto_fails yes
before=$(sha_of "$app/Contents/Helpers/portico-service")
no "copy fails" "installed app is unchanged" portals "$W/previous.dmg"
[[ "$(sha_of "$app/Contents/Helpers/portico-service")" == "$before" ]] || wrong "the installed app changed"
leftovers
not_logged '^open'

# portals and update.
with_portals
rm -rf "$W/p"
ok "portals" portals "$W/previous.dmg"
logged '^portico create release-check 8787'
logged '^portico login release-stopped --wait'
logged '^portico stop release-stopped'
says "login.tailscale.com"
: >"$W/log"
ok "portals rerun" portals "$W/previous.dmg"
not_logged '^(ditto|launchctl kickstart)'
no "update with the wrong DMG" "not the candidate DMG" update "$W/previous.dmg"
ok "update" update "$W/candidate.dmg"
says "same Portal URL"
not_logged '^launchctl kickstart'
no "update again" "already installed" update "$W/candidate.dmg"

with_portals
no "portals with the candidate" "give the previous build" portals "$W/candidate.dmg"
untouched
put page "something else"
no "portals without the test page" "test page" portals "$W/previous.dmg"
not_logged '^(ditto|open|kill|portico)'

with_portals
ok "portals before a URL change" portals "$W/previous.dmg"
put portal_url https://release-check-1.example.ts.net
no "update changes the URL" "URL changed" update "$W/candidate.dmg"

# An update interrupted after the copy: the new build is installed, but the old
# service still runs and is still the recorded one.
with_portals
echo service-previous >"$W/old-service"
put pref/BackgroundServiceRegisteredIdentity "$(sha_of "$W/old-service")"
put "exe/$(value job)" /removed
no "update after an interrupted one" "run portals again" update "$W/candidate.dmg"
ok "portals after an interrupted update" portals "$W/previous.dmg"
logged '^launchctl kickstart'

with_portals
ok "portals" portals "$W/previous.dmg"
put slow_identity yes
ok "identity recorded late" update "$W/candidate.dmg"

with_portals
put app_locked_once yes
before=$(sha_of "$app/Contents/Helpers/portico-service")
no "the new app cannot be moved in" "could not move Portico" portals "$W/previous.dmg"
[[ "$(sha_of "$app/Contents/Helpers/portico-service")" == "$before" ]] || wrong "the old app is not back"
leftovers
with_portals
put app_locked yes
no "nothing can be moved in" "Your previous app is at $apps/.portico-release-check." portals "$W/previous.dmg"
compgen -G "$apps/.portico-release-check.*/old.app" >/dev/null || wrong "deleted the old app"

# The running service alone, with no Portals.
owned
ok "update without Portals" update-without-portals "$W/previous.dmg" "$W/candidate.dmg"
says "the service was replaced (new process)"
says "NOT CHECKED: Portals, sign-ins and Portal URLs"
[[ "$(cat "$app/Contents/Helpers/portico-service")" == service-candidate ]] || wrong "the candidate is not installed"
not_logged '^(curl|launchctl)|^portico [^l]|^portico lo'
ok "update without Portals again" update-without-portals "$W/previous.dmg" "$W/candidate.dmg"
: >"$W/log"
no "update without Portals, DMGs swapped" "give the previous build" update-without-portals "$W/candidate.dmg" "$W/previous.dmg"
untouched
no "update without Portals to another DMG" "not the candidate DMG" update-without-portals "$W/previous.dmg" "$W/previous.dmg"
untouched
stop_service
no "update without Portals while turned off" "not running" update-without-portals "$W/previous.dmg" "$W/candidate.dmg"
untouched
owned
put slow_identity yes
ok "update without Portals, identity recorded late" update-without-portals "$W/previous.dmg" "$W/candidate.dmg"
owned
put keeps_service yes
no "the update leaves the old service" "timed out" update-without-portals "$W/previous.dmg" "$W/candidate.dmg"

# With an observer: a key instead of a person, and the node ID and HTTPS.
observed_portals() {
  owned
  observer nodeOne
  put launchd_key tskey-auth-fake
}
observed_portals
ok "portals with a key" portals "$W/previous.dmg"
not_logged '^portico login'
says "the tailnet gets HTTPS 200"
no "update while launchd holds the key" "still holds a sign-in key" update "$W/candidate.dmg"
rm "$W/launchd_key"
put getenv_broken yes
no "launchd cannot say" "could not say whether" update "$W/candidate.dmg"
rm "$W/getenv_broken"
ok "update with an observer" update "$W/candidate.dmg"
says "same node ID"
put pref/BackgroundServiceTurnedOff 0
put launchd_key tskey-auth-fake
no "turned on while launchd holds the key" "still holds a sign-in key" turned-on
rm "$W/launchd_key"
ok "turned on with an observer" turned-on
says "release-stopped came online without signing in"
[[ "$(value p/release-stopped/desired)" == stopped ]] || wrong "release-stopped was left running"
put start_state authenticating
no "the stopped Portal lost its sign-in" "release-stopped to be online without signing in" turned-on
portico stop release-stopped
put start_state online
ok "portals again" portals "$W/previous.dmg"
portal release-stopped url https://release-stopped-1.example.ts.net
no "the stopped Portal has another URL" "URL changed" turned-on
portico stop release-stopped
rm "$W/p/release-stopped/url"
put stopped_node nodeNew
observer nodeOne
no "the stopped Portal has another node" "node ID changed" turned-on
portico stop release-stopped
rm -rf "$W/p/release-check"
no "a Portal is gone after Turn On" "timed out" turned-on
observed_portals
rm "$W/launchd_key"
no "no key reached the service" "to sign in with the key" portals "$W/previous.dmg"
not_logged '^portico login'
observed_portals
observer
no "the tailnet does not see the Portal" "timed out" portals "$W/previous.dmg"
observed_portals
put tailnet_code 502
no "the tailnet gets an error" "timed out" portals "$W/previous.dmg"
for nodes in "nodeTwo:node ID changed" "nodeOne nodeTwo:more than one device"; do
  observed_portals
  run portals "$W/previous.dmg"
  rm "$W/launchd_key"
  # shellcheck disable=SC2086
  observer ${nodes%%:*}
  no "update, tailnet sees ${nodes%%:*}" "${nodes#*:}" update "$W/candidate.dmg"
done
with_portals
ok "portals without an observer" portals "$W/previous.dmg"
ok "update without an observer" update "$W/candidate.dmg"
says "NOT CHECKED: the node ID and the HTTPS status"

# Turn Off and Turn On.
turn_off() {
  put pref/BackgroundServiceTurnedOff 1
  stop_service
}
with_portals
turn_off
ok "turned off" turned-off
logged '^open'
ok "update while turned off" update-turned-off "$W/previous.dmg" "$W/candidate.dmg"
not_logged '^launchctl'
put pref/BackgroundServiceTurnedOff 0 && open
ok "turned on" turned-on
says "stayed stopped"
portal release-stopped state online
no "a stopped Portal connected" "did not stay stopped" turned-on

with_portals
put pref/BackgroundServiceTurnedOff 1
no "Turn Off left the service loaded" "still loaded" turned-off
with_portals
stop_service
no "Turn Off was not saved" "no saved choice" turned-off

# Public Access.
with_portals
put ifconfig "inet 100.101.2.3 netmask 0xffffffff"
for command in public-blocked public-enable public-restart public-after-reboot public-stop-start public-private; do
  : >"$W/log"
  no "$command on a tailnet" "on a tailnet" "$command"
  untouched
done
with_portals
put ifconfig "inet6 fd7a:115c:a1e0::1 prefixlen 48"
no "on a tailnet over IPv6" "on a tailnet" public-blocked
untouched
with_portals
put ifconfig "inet 100.128.0.1 netmask 0xffffffff"
ok "100.128 is not a tailnet" public-blocked

with_portals
portal release-check port 3000
no "another destination" "does not point at" public-blocked
not_logged '^portico make-public'
with_portals
put page "my home directory"
no "another page" "test page" public-blocked
not_logged '^portico make-public'

with_portals
ok "blocked" public-blocked
says "not reachable from the internet while Blocked"
logged '^portico make-public release-check --yes --wait --json'

with_portals
put leak yes
no "reachable while private" "reachable from the internet while private" public-blocked
says "make-private release-check"
not_logged '^portico make-public'

# Reachable only once it is Blocked.
with_portals
eval "real_$(declare -f portico)"
portico() {
  [[ "$1" != make-public ]] || put leak yes
  real_portico "$@"
}
no "reachable while Blocked" "reachable from the internet while Blocked" public-blocked
says "make-private release-check"
put http_code 502 && portal release-check public private && portal release-check status off && rm "$W/leak"
no "an error page while Blocked" "http 502" public-blocked
eval "$(declare -f real_portico | sed 's/^real_portico/portico/')"

with_portals
put offline yes
no "offline is not private" "cannot reach the internet" public-blocked
not_logged '^portico make-public'

with_portals
put captive yes
no "a captive portal is not the internet" "cannot reach the internet" public-blocked
not_logged '^portico make-public'

# Stale split DNS, with and without curl reporting an address.
with_portals
put down_ip 100.64.0.9
no "tailnet address without a response" "tailnet address" public-blocked
with_portals
put resolved "ip_address: 100.101.2.3"
no "name resolves to the tailnet" "tailnet address" public-blocked
with_portals
put resolved "ipv6_address: fd7a:115c:a1e0::9"
no "name resolves to the tailnet over IPv6" "tailnet address" public-blocked
not_logged '^portico make-public'

with_portals
put funnel_granted yes
no "policy already grants Funnel" "already grants Funnel" public-blocked
says "make-private release-check"

with_portals
portal release-check public public
portal release-check status blocked
no "still blocked" "wait a minute" public-enable
put funnel_granted yes
ok "enable" public-enable
says "the internet gets the test page"

public_enabled
put http_code 404
no "never gets the page" "within 30 minutes" public-enable
public_enabled
put remote_ip 100.64.0.9
no "answered over the tailnet" "tailnet address" public-enable
public_enabled
put portal_url https://release-check-1.example.ts.net
no "URL changes when public" "URL changed" public-enable

public_enabled
ok "service restart" public-restart
logged '^launchctl kickstart'
no "not rebooted" "has not restarted" public-after-reboot
put boot boot-two && put proc/Portico 7
no "opened after reboot" "Portico is open" public-after-reboot
rm "$W/proc/Portico" && : >"$W/log"
ok "after reboot" public-after-reboot
not_logged '^(open|portico (start|retry-public|make-public))'

public_enabled
ok "stop and start" public-stop-start
says "not reachable from the internet after Stop"
public_enabled
put leak yes
no "reachable after Stop" "still reachable from the internet 60s after Stop" public-stop-start
says "make-private release-check"
not_logged '^portico start'

public_enabled
ok "make private" public-private
says "stayed private"
logged '^launchctl kickstart'
public_enabled
put leak yes
no "reachable after make-private" "still reachable from the internet 60s after make-private" public-private
says "make-private release-check"
public_enabled
put page ""
ok "make private without the test page" public-private

# Launch at Login: once before logging out, once after.
login_again() {
  rm -f "$W/proc/Portico"
  start_service
}
owned
put copies "$app"
ok "login-item on, before" login-item on
logged '^kill'
no "not logged out" "not logged out" login-item on
login_again && open
ok "login-item on, after" login-item on
says "opened at login"
ok "login-item on, a new run" login-item on
login_again
no "did not open at login" "timed out" login-item on

ok "login-item off, before" login-item off
login_again
ok "login-item off, after" login-item off
ok "login-item off again, before" login-item off
login_again && open
no "opened although disabled" "although" login-item off

owned
put copies "$(printf '%s\n%s' "$app" /Users/x/Portico.app)"
no "two copies" "exactly one copy" login-item on
untouched
no "bad argument" "login-item on" login-item maybe

# The v0.0.2 upgrade, only on a runner that upgrade-install set up in this run.
runner
ok "upgrade-install" upgrade-install "$W/old.dmg" "$W/candidate.dmg"
[[ -e "$app/Contents/Helpers/portico-helper" ]] || wrong "v0.0.2 is not installed"
old_data
command mv "$(data)/tsnet" "$W/late_tsnet"
ok "upgrade-record, identity written late" upgrade-record
put launchd_key tskey-auth-fake
: >"$W/log"
no "upgrade while launchd holds the key" "still holds a sign-in key" upgrade "$W/candidate.dmg"
not_logged '^(ditto|open|kill)'
rm "$W/launchd_key"
ok "upgrade" upgrade "$W/candidate.dmg"
says "immutable"
says "same Portal URL"
says "same node ID"
says "stays up after Portico quit"
: >"$W/log"
no "upgrade again" "not v0.0.2 data" upgrade "$W/candidate.dmg"
untouched
later_commands "an upgraded Mac" "register has not run"
no "register on an upgraded Mac" "already exists" register "$W/candidate.dmg"
untouched

refused_install() { # refused_install <scenario> <message>
  : >"$W/log"
  no "upgrade-install: $1" "$2" upgrade-install "$W/old.dmg" "$W/candidate.dmg"
  untouched
  [[ ! -e "$W/real/Library/Application Support/portico-release-upgrade" ]] || wrong "wrote the marker"
}
runner
unset GITHUB_ACTIONS
refused_install "not in GitHub Actions" "only works on a GitHub-hosted runner"
runner
export RUNNER_ENVIRONMENT=self-hosted
refused_install "self-hosted" "only works on a GitHub-hosted runner"
runner
unset RELEASE_CHECK_OBSERVER
refused_install "no observer" "needs a tailnet observer"
runner
old_data
refused_install "existing data" "data already exists"
runner
mkdir "$app"
refused_install "installed app" "already exists"
runner
put prefs yes
refused_install preferences "preferences already exist"
runner
put proc/portico-helper 7
refused_install "running helper" "portico-helper is running"
runner
echo other >"$W/old.dmg"
refused_install "another DMG" "not the published v0.0.2"
runner
mkdir "$W/real/Library/Application Support/portico-release-check"
refused_install "a Mac that register set up" "already set this Mac up"

refused_upgrade() { # refused_upgrade <scenario> <message>
  local command before
  before=$(cat "$(data)/installation-v4.json" 2>/dev/null)
  for command in upgrade-record "upgrade $W/candidate.dmg"; do
    : >"$W/log"
    # shellcheck disable=SC2086
    no "${command%% *}: $1" "$2" $command
    untouched
    [[ "$(cat "$(data)/installation-v4.json" 2>/dev/null)" == "$before" ]] || wrong "changed the data"
  done
}
old_portico
unset GITHUB_ACTIONS
refused_upgrade "not in GitHub Actions" "only works on a GitHub-hosted runner"
old_portico
export RUNNER_ENVIRONMENT=self-hosted
refused_upgrade "self-hosted" "only works on a GitHub-hosted runner"
old_portico
export GITHUB_RUN_ID=78
refused_upgrade "another run" "has not set this Mac up in this run"
old_portico
rm -rf "$W/real/Library/Application Support/portico-release-upgrade"
refused_upgrade "no marker" "has not set this Mac up in this run"
old_portico
mkdir "$W/real/Library/Application Support/portico-release-check"
refused_upgrade "a Mac that register set up" "register ran on this Mac"
old_portico
old_data hermes
refused_upgrade "another Portal" "only this run's test Portal"
old_portico
old_data release-check ',{"name":"hermes"}'
refused_upgrade "a second Portal" "only this run's test Portal"
old_portico
mkdir "$(data)/tsnet/id-two"
refused_upgrade "a second identity" "only this run's test Portal"
old_portico
command mv "$(data)/tsnet/id-one" "$W/linked"
ln -s "$W/linked" "$(data)/tsnet/id-one"
refused_upgrade "a linked identity" "only this run's test Portal"
old_portico
mkdir "$(data)/service"
refused_upgrade "service data" "only this run's test Portal"
old_portico
echo '{}' >"$(data)/installation-v5.json"
refused_upgrade "a newer record" "only this run's test Portal"
old_portico
command mv "$(data)" "$W/linked"
ln -s "$W/linked" "$(data)"
refused_upgrade "data link" "only this run's test Portal"
old_portico
rm -rf "$(data)"
no "upgrade: no data" "only this run's test Portal" upgrade "$W/candidate.dmg"
untouched
no "upgrade-record: no data" "to write the Portal's identity" upgrade-record
untouched

old_portico
no "upgrade to another DMG" "not the candidate DMG" upgrade "$W/previous.dmg"
untouched
old_portico
rm "$W/real/Library/Application Support/portico-release-upgrade/url"
no "upgrade before upgrade-record" "run upgrade-record first" upgrade "$W/candidate.dmg"
not_logged '^(ditto|open|kill)'
old_portico
put helper_stays yes
no "the old helper keeps running" "portico-helper to quit" upgrade "$W/candidate.dmg"
not_logged '^(ditto|open)'

# Each way in which the conversion can be wrong is a failure.
bad_upgrade() { # bad_upgrade <scenario> <message> <what goes wrong, in convert_data>
  old_portico
  echo "$3" >"$W/convert_hook"
  no "upgrade: $1" "$2" upgrade "$W/candidate.dmg"
}
# shellcheck disable=SC2016 # evaluated in convert_data
{
  bad_upgrade "not immutable" "is not immutable" 'put flags -'
  bad_upgrade "no guard" "does not hold the guard" 'echo {} >"$data/installation-v5.json"'
  bad_upgrade "failed migration" "the conversion failed" 'echo {} >"$service/migration-failed.json"'
  bad_upgrade "never committed" "conversion to be committed" 'rm "$service/manifest.json"'
  bad_upgrade "a damaged copy" "differs from the original" 'echo {} >"$service/guard/originals/installation-v4.json"'
  bad_upgrade "another source" "did not come from" 'echo "{\"source\":\"\"}" >"$service/guard/checkpoint.json"'
  bad_upgrade "signed out" "without signing in" 'portal release-check state authenticating'
  bad_upgrade "another URL" "URL changed" 'put portal_url https://release-check-1.example.ts.net/'
  bad_upgrade "another Assigned Name" "Assigned Name changed" 'portal release-check assigned release-check-1'
  bad_upgrade "no Assigned Name" "Assigned Name changed" 'portal release-check assigned ""'
  bad_upgrade "another node" "node ID changed" 'observer nodeTwo'
  bad_upgrade "a second node" "more than one device" 'observer nodeOne nodeTwo'
  bad_upgrade "HTTPS fails" "timed out" 'put tailnet_code 502'
  bad_upgrade "public" "is not private" 'portal release-check public public'
}

[[ ! -e "$root/unstubbed" ]] || {
  cat "$root/unstubbed" >&2
  failures=$((failures + 1))
}
if ((failures > 0)); then
  echo "$failures release-check expectations failed" >&2
  exit 1
fi
echo "release-check tests passed"
