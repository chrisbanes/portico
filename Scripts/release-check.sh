#!/bin/bash

# Runs the unattended steps of docs/release-checklist.md on a disposable Mac.
#
# Copy this one file to that Mac: it needs no repository or Homebrew. Only a
# tailnet observer and the upgrade commands need jq, which the runners have.
# Opening a candidate where v0.0.2 data exists converts that data for good, so
# every command refuses unless this script set the Mac up itself. Nothing
# bypasses those checks. There is deliberately no command for upgrading a real
# install: the upgrade commands work only on a GitHub-hosted runner, on a v0.0.2
# that upgrade-install put on a clean Mac.
#
# The Release check workflow sets RELEASE_CHECK_SUFFIX, which makes Portal names
# unique to a run, and RELEASE_CHECK_OBSERVER, a directory with a tailscale
# client and the socket of a signed-in tailscaled. With an observer, Portals
# sign in with a key that the workflow gives to launchd, and the observer checks
# their node IDs and HTTPS status.
#
# Output is meant to be shared: it never prints tailnet names, URLs, addresses,
# IDs, user names or home paths. The one exception is the sign-in URL that
# `portico login` prints, which never runs with an observer.

set -euo pipefail

apps=/Applications
app="$apps/Portico.app"
# The published v0.0.2 DMG.
old_sha256=254de987bc3f6d6a2869cc59d5982f6738f87a4124a64ec7ad0a674d6762f50b

readonly BUNDLE_ID=dev.chrisbanes.Portico
readonly LABEL=dev.chrisbanes.Portico.Service
readonly SUFFIX=${RELEASE_CHECK_SUFFIX:-}
readonly PORTAL="release-check$SUFFIX"
readonly STOPPED_PORTAL="release-stopped$SUFFIX"
readonly PORT=8787
readonly PAGE=portico-release-check
# Reached to tell "the Portal is private" from "this Mac is offline".
readonly CONTROL_URL=https://www.apple.com/library/test/success.html
# The observer's SOCKS proxy.
readonly OBSERVER_PROXY=socks5h://127.0.0.1:1055
# What the service leaves in place of the records that v0.0.2 reads.
readonly GUARD='{"version":2147483647,"porticoServiceGuard":1}'

work="" mounted="" staging="" public_phase=""

pass() { echo "PASS: $*"; }
info() { echo "INFO: $*"; }
# To stderr, so that a FAIL inside $(...) is still seen. Status 70 tells cleanup
# that the FAIL line is already out, even from a subshell; it then exits 1.
fail() {
  echo "FAIL: $*" >&2
  exit 70
}

cleanup() {
  local status=$?
  set +e
  if [[ -n "$staging" ]]; then
    if [[ -e "$staging/old.app" && ! -e "$app" ]] && ! mv "$staging/old.app" "$app" 2>/dev/null; then
      echo "Your previous app is at $staging/old.app; move it back to $app" >&2
    else
      rm -rf "$staging"
    fi
  fi
  [[ -n "$mounted" ]] && hdiutil detach "$mounted" >/dev/null 2>&1
  [[ -n "$work" ]] && rm -rf "$work"
  if ((status != 0)); then
    ((status == 70)) || echo "FAIL: the command stopped before it finished" >&2
    if [[ -n "$public_phase" ]]; then
      echo "The Portal may be public. To make it private: \"$app/Contents/Helpers/portico\" make-private $PORTAL" >&2
    fi
  fi
  ((status != 70)) || exit 1
}

# --- Who and where -----------------------------------------------------------

# Sets the paths from the account's real home, which is where the app keeps its
# data whatever $HOME says.
require_account() {
  local user real
  uid=$(id -u)
  [[ "$uid" != 0 ]] || fail "refused: do not run this as root or with sudo"
  user=$(id -un)
  real=$(dscacheutil -q user -a name "$user" | sed -n 's/^dir: //p') || real=""
  [[ -n "$real" && "$HOME" == "$real" && -z "${CFFIXED_USER_HOME:-}" ]] ||
    fail "refused: \$HOME is not this account's real home directory"
  data="$real/Library/Application Support/Portico"
  marker="$real/Library/Application Support/portico-release-check"
  upgrade_marker="$real/Library/Application Support/portico-release-upgrade"
  job="gui/$uid/$LABEL"
}

# A probe that cannot answer must not read as "clean".
no_process() {
  local rc=0
  pgrep -x "$1" >/dev/null 2>&1 || rc=$?
  ((rc == 1))
}

job_absent() {
  local rc=0
  launchctl print "$job" >/dev/null 2>&1 || rc=$?
  ((rc == 113)) # "Could not find service"
}

require_gui_session() {
  launchctl print "gui/$uid" >/dev/null 2>&1 ||
    fail "refused: cannot inspect the login session; run this in Terminal while logged in on the Mac"
}

# The only copies of Portico that Spotlight knows of, one per line.
copies() {
  local status
  status=$(mdutil -s /System/Volumes/Data 2>&1) || status=""
  [[ "$status" == *"Indexing enabled"* ]] ||
    fail "refused: Spotlight indexing is off, so other copies of Portico cannot be found"
  mdfind "kMDItemCFBundleIdentifier == '$BUNDLE_ID'" || fail "refused: Spotlight could not be searched"
}

readonly NOT_HERE="Nothing was changed. This script only works on a disposable Mac that it set up itself. To upgrade a real install, follow step 6 of the checklist by hand."

require_clean_mac() {
  local out rc found name
  ls "$HOME/Library/Application Support" >/dev/null 2>&1 || fail "refused: cannot read Application Support. $NOT_HERE"
  [[ ! -e "$data" && ! -L "$data" ]] || fail "refused: Portico data already exists. $NOT_HERE"
  rc=0
  out=$(defaults read "$BUNDLE_ID" 2>&1) || rc=$?
  ((rc != 0)) || fail "refused: Portico preferences already exist. $NOT_HERE"
  # macOS 27 changed the wording.
  [[ "$out" == *"Domain $BUNDLE_ID does not exist"* || "$out" == *"Domain '$BUNDLE_ID' not found."* ]] ||
    fail "refused: could not check for Portico preferences. $NOT_HERE"
  require_gui_session
  job_absent || fail "refused: the Portico service is loaded, or launchd could not say. $NOT_HERE"
  for name in Portico portico-helper portico-service; do
    no_process "$name" || fail "refused: $name is running, or processes could not be listed. $NOT_HERE"
  done
  [[ ! -e "$app" && ! -L "$app" ]] || fail "refused: $apps/Portico.app already exists. $NOT_HERE"
  found=$(copies)
  [[ -z "$found" ]] || fail "refused: another copy of Portico is on this Mac. $NOT_HERE"
}

require_marker() {
  [[ -d "$marker" && ! -L "$marker" && -O "$marker" ]] ||
    fail "refused: register has not run on this Mac. $NOT_HERE"
}

# plist_is <file> <key path> <value>: the key exists and holds exactly value.
plist_is() {
  local value
  value=$(plutil -extract "$2" raw -o - "$1" 2>/dev/null) && [[ "$value" == "$3" ]]
}

# The service's first import records what it found. Data that the candidate
# created, and did not convert from an older Portico, had no record at all.
born_from_candidate() {
  local manifest="$data/service/manifest.json" checkpoint="$data/service/guard/checkpoint.json"
  [[ -d "$data" && ! -L "$data" && ! -e "$data/service/migration-failed.json" ]] &&
    [[ -f "$manifest" && -f "$checkpoint" ]] &&
    plist_is "$manifest" schema 1 &&
    plist_is "$manifest" phase committed &&
    plist_is "$checkpoint" schema 1 &&
    plist_is "$checkpoint" source "" &&
    plist_is "$checkpoint" 'files.installation-v4\.json.present' false &&
    plist_is "$checkpoint" 'files.installation-v5\.json.present' false
}

# Required before every command that installs, opens, stops, restarts or
# changes a Portal. A marker alone proves nothing: v0.0.2 could be installed later.
require_owned() {
  require_account
  require_marker
  born_from_candidate ||
    fail "refused: the Portico data here is not data that a candidate created. $NOT_HERE"
}

# --- The v0.0.2 upgrade ------------------------------------------------------

require_hosted_runner() {
  [[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted && -n "${GITHUB_RUN_ID:-}" ]] ||
    fail "refused: this converts v0.0.2 data for good, so it only works on a GitHub-hosted runner. $NOT_HERE"
  observed || fail "refused: the upgrade needs a tailnet observer. $NOT_HERE"
}

run_id() { echo "$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}"; }

# The v0.0.2 data is unconverted and holds one Portal, the one this run made.
only_test_portal() {
  local record="$data/installation-v4.json" name identities
  [[ -d "$data" && ! -L "$data" && -f "$record" && ! -L "$record" ]] || return 1
  for name in installation-v5.json installation-v3.json installation-v2.json portal-v1.json service; do
    [[ ! -e "$data/$name" && ! -L "$data/$name" ]] || return 1
  done
  identities=("$data"/tsnet/*)
  [[ ${#identities[@]} -eq 1 && -d "${identities[0]}" && ! -L "${identities[0]}" ]] || return 1
  jq -e --arg name "$PORTAL" --argjson port "$PORT" '
    .version == 4 and .alerts == [] and (.portals | length) == 1 and (.portals[0] |
      .name == $name and .destination == {kind: "localApp", port: $port} and
      .desiredState == "enabled" and .lifecycle == "active")' "$record" >/dev/null 2>&1
}

# v0.0.2 writes it some time after the Portal is added.
identity_exists() { compgen -G "$data/tsnet/*" >/dev/null; }

require_only_test_portal() {
  only_test_portal ||
    fail "refused: the data here is not v0.0.2 data with only this run's test Portal. $NOT_HERE"
}

# Required before upgrading, with require_only_test_portal. Points marker at the
# upgrade's own directory, so that no other command takes this Mac for one that
# register set up.
require_upgrade_mac() {
  require_hosted_runner
  require_account
  [[ ! -e "$marker" && ! -L "$marker" ]] || fail "refused: register ran on this Mac. $NOT_HERE"
  marker=$upgrade_marker
  [[ -d "$marker" && ! -L "$marker" && -O "$marker" && "$(cat "$marker/run" 2>/dev/null)" == "$(run_id)" ]] ||
    fail "refused: upgrade-install has not set this Mac up in this run. $NOT_HERE"
}

conversion_committed() { plist_is "$data/service/manifest.json" phase committed; }

require_converted() { # require_converted <SHA-256 of the v0.0.2 record>
  local name checkpoint="$data/service/guard/checkpoint.json"
  [[ ! -e "$data/service/migration-failed.json" ]] || fail "the conversion failed"
  for name in installation-v4.json installation-v5.json; do
    [[ "$(cat "$data/$name" 2>/dev/null)" == "$GUARD" ]] || fail "$name does not hold the guard"
    [[ ",$(stat -f %Sf "$data/$name" 2>/dev/null)," == *,uchg,* ]] || fail "$name is not immutable"
  done
  pass "v0.0.2 can no longer load or save: both records hold the guard and are immutable"
  plist_is "$checkpoint" source installation-v4.json || fail "the conversion did not come from the v0.0.2 record"
  [[ "$(sha_of "$data/service/guard/originals/installation-v4.json")" == "$1" ]] ||
    fail "the kept copy of the v0.0.2 record differs from the original"
  pass "the conversion is committed and keeps a copy of the v0.0.2 record"
}

# --- Processes ---------------------------------------------------------------

wait_for() { # wait_for <seconds> <what> <command...>
  local limit=$1 what=$2 deadline
  shift 2
  deadline=$(($(date +%s) + limit))
  until "$@"; do
    (($(date +%s) < deadline)) || fail "timed out after ${limit}s waiting for $what"
    sleep 2
  done
}

exe_is() { # exe_is <pid> <executable>
  local line
  while IFS= read -r line; do
    [[ "$line" == n* && "${line#n}" -ef "$2" ]] && return 0
  done < <(lsof -a -p "$1" -d txt -Fn 2>/dev/null)
  return 1
}

service_pid() { launchctl print "$job" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3 }' || true; }

service_running() {
  local pid
  pid=$(service_pid)
  [[ -n "$pid" ]] && exe_is "$pid" "$app/Contents/Helpers/portico-service"
}

# A new service process that runs the installed executable.
service_replaced() { [[ "$(service_pid)" != "$1" ]] && service_running; }

app_pids() {
  local rc=0 out
  out=$(pgrep -x Portico) || rc=$?
  ((rc < 2)) || fail "could not list processes"
  echo "$out"
}

app_running() {
  local pid pids
  pids=$(app_pids)
  for pid in $pids; do exe_is "$pid" "$app/Contents/MacOS/Portico" && return 0; done
  return 1
}

# SIGTERM, only to a process proven to be the installed app.
quit_app() {
  local pid pids
  pids=$(app_pids)
  [[ -n "$pids" ]] || return 0
  for pid in $pids; do
    exe_is "$pid" "$app/Contents/MacOS/Portico" ||
      fail "a Portico other than $apps/Portico.app is running; quit it and run again"
  done
  for pid in $pids; do kill "$pid" 2>/dev/null || true; done
  wait_for 30 "Portico to quit" no_process Portico
}

open_app() {
  open "$app" || fail "could not open Portico"
  wait_for 30 "Portico to open" app_running
}

wait_for_service() { # wait_for_service [old pid]
  info "if Portico says Approval required, allow it in Login Items; note that macOS asked"
  wait_for 300 "the service to run from $apps/Portico.app" service_replaced "${1:-none}"
}

# --- Installing --------------------------------------------------------------

# Errors are dropped because they would print the path.
sha_of() { shasum -a 256 "$1" 2>/dev/null | awk '{ print $1 }'; }
recorded_candidate() { cat "$marker/candidate" 2>/dev/null || true; }

# The executables that verify_app expects. v0.0.2 had another one.
helpers=(portico-service portico)

verify_app() { # verify_app <app> <where>
  local id helper
  [[ -d "$1" && ! -L "$1" ]] || fail "there is no Portico.app $2"
  id=$(plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist" 2>/dev/null) || id=""
  [[ "$id" == "$BUNDLE_ID" ]] || fail "the app $2 is not Portico"
  for helper in "${helpers[@]}"; do
    [[ -x "$1/Contents/Helpers/$helper" ]] || fail "the app $2 lacks $helper"
  done
  codesign --verify --deep --strict "$1" >/dev/null 2>&1 || fail "codesign rejects the app $2"
  spctl --assess --type execute "$1" >/dev/null 2>&1 || fail "Gatekeeper rejects the app $2"
}

# Mounts privately and verifies. The app is never opened from the mount.
mount_dmg() { # mount_dmg <dmg>
  work=$(mktemp -d)
  mkdir "$work/mount"
  hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$1" >/dev/null 2>&1 || fail "could not mount the DMG"
  mounted="$work/mount"
  verify_app "$mounted/Portico.app" "in the DMG"
}

mounted_service() { sha_of "$mounted/Portico.app/Contents/Helpers/portico-service"; }

same_build() { [[ ! -L "$app" ]] && diff -rq "$mounted/Portico.app" "$app" >/dev/null 2>&1; }

# The app leaves a service alone while the recorded identity matches, even if its
# process still runs a file that an interrupted install removed.
restart_stale_service() {
  [[ -n "$(service_pid)" ]] || return 0
  ! service_running || return 0
  [[ "$(registered_identity)" == "$(sha_of "$app/Contents/Helpers/portico-service")" ]] || return 0
  launchctl kickstart -k "$job" || fail "could not restart the service"
}

copy_mounted() {
  staging=$(mktemp -d "$apps/.portico-release-check.XXXXXX")
  ditto "$mounted/Portico.app" "$staging/Portico.app" >/dev/null 2>&1 ||
    fail "could not copy Portico to $apps; the installed app is unchanged"
  verify_app "$staging/Portico.app" "that was copied"
  local blocked="if macOS blocked Terminal, allow it under Privacy & Security > App Management and run this again"
  if [[ -e "$app" ]]; then mv "$app" "$staging/old.app" 2>/dev/null || fail "could not replace Portico; $blocked"; fi
  mv "$staging/Portico.app" "$app" 2>/dev/null || fail "could not move Portico into $apps; $blocked"
  rm -rf "$staging"
  staging=""
}

# Replaces the installed app with the mounted one, or leaves it as it was.
install_mounted() {
  quit_app
  # Copying the same build again would leave the service running a removed file.
  if same_build; then
    verify_app "$app" "that is installed"
  else
    copy_mounted
  fi
  hdiutil detach "$mounted" >/dev/null 2>&1 || info "the DMG stayed mounted; eject it in Finder"
  mounted=""
  rm -rf "$work"
  work=""
  restart_stale_service
}

require_dmg() { [[ -f "$1" ]] || fail "that DMG file does not exist"; }

require_candidate() { # require_candidate <dmg>
  require_dmg "$1"
  [[ "$(sha_of "$1")" == "$(recorded_candidate)" ]] ||
    fail "refused: this is not the candidate DMG that register set this Mac up with"
}

require_previous() { # require_previous <dmg>
  require_dmg "$1"
  [[ "$(sha_of "$1")" != "$(recorded_candidate)" ]] ||
    fail "refused: this is the candidate; give the previous build"
}

# --- Portals -----------------------------------------------------------------

portico() { "$app/Contents/Helpers/portico" "$@"; }

cli_ready() { portico list >/dev/null 2>&1; }

# Sets doc to the Portal's JSON. try_portal is for waits, where the service may
# not be answering yet.
try_portal() { doc=$(portico status "$1" --json 2>/dev/null); }
read_portal() { try_portal "$1" || fail "portico could not read Portal $1"; }

# The value at a key path in doc, or nothing. plutil reports errors on stdout.
field() {
  local value
  if value=$(printf '%s' "$doc" | plutil -extract "$1" raw -o - - 2>/dev/null); then echo "$value"; fi
}

portal_exists() {
  local rc=0
  portico status "$1" >/dev/null 2>&1 || rc=$?
  ((rc == 0 || rc == 3)) || fail "portico could not look for Portal $1"
  ((rc == 0))
}

portal_online() {
  try_portal "$1" &&
    [[ "$(field portal.connection.state)" == online && "$(field portal.connection.freshness)" == current ]]
}

require_stayed_stopped() {
  read_portal "$STOPPED_PORTAL"
  [[ "$(field portal.desiredState)" == stopped && "$(field portal.connection.state)" != online ]] ||
    fail "$STOPPED_PORTAL did not stay stopped"
}

portal_public_is() { # portal_public_is <mode> <status>
  try_portal "$PORTAL" &&
    [[ "$(field portal.publicAccess)" == "$1" && "$(field portal.connection.publicAccessStatus)" == "$2" &&
    "$(field portal.connection.freshness)" == current ]]
}

require_local_page() {
  local body
  body=$(curl -q -sS --noproxy '*' -m 5 "http://127.0.0.1:$PORT/" 2>/dev/null) || body=""
  [[ "$body" == "$PAGE" ]] || fail "port $PORT on this Mac does not serve the test page; start the Local App as the checklist says"
}

require_test_portal() {
  read_portal "$PORTAL"
  [[ "$(field portal.destination.kind)" == localApp && "$(field portal.destination.port)" == "$PORT" ]] ||
    fail "refused: Portal $PORTAL does not point at 127.0.0.1:$PORT"
}

hash_of() { printf '%s' "$1" | shasum -a 256 | awk '{ print $1 }'; }

# The file that holds the hash of a Portal's url or node.
saved() { # saved <url|node> <Portal>
  if [[ "$2" == "$STOPPED_PORTAL" ]]; then echo "$marker/$1-stopped"; else echo "$marker/$1"; fi
}

url_hash() {
  local url
  url=$(field portal.connection.portalURL)
  [[ -n "$url" ]] || fail "the Portal has no URL"
  hash_of "$url"
}

# Of the Portal in doc, which is $PORTAL unless named.
require_same_url() { # require_same_url [Portal]
  local now file
  file=$(saved url "${1:-$PORTAL}")
  [[ -f "$file" ]] || fail "no Portal URL is recorded; run portals first"
  now=$(url_hash)
  [[ "$now" == "$(cat "$file")" ]] || fail "the Portal URL changed"
  pass "same Portal URL"
}

# --- What the tailnet sees ----------------------------------------------------

observed() { [[ -n "${RELEASE_CHECK_OBSERVER:-}" ]]; }

# A Portal that comes back while launchd holds a key may just have signed in
# again. The value is never printed.
require_no_sign_in_key() {
  local key
  key=$(launchctl getenv TS_AUTHKEY 2>/dev/null) || fail "launchd could not say whether it holds a sign-in key"
  [[ -z "$key" ]] || fail "launchd still holds a sign-in key, so this could not tell a kept sign-in from a new one"
}

# Sets host and node to the one device that asked for the Portal's name.
find_node() { # find_node <Portal>
  local status found
  status=$("$RELEASE_CHECK_OBSERVER/tailscale" --socket "$RELEASE_CHECK_OBSERVER/tailscaled.sock" status --json 2>/dev/null) || return 1
  found=$(jq -r --arg name "$1" '.Peer // {} | .[] | select(.HostName == $name) | "\(.ID) \(.DNSName)"' <<<"$status" 2>/dev/null) || return 1
  [[ -n "$found" ]] || return 1
  [[ "$found" != *$'\n'* ]] || fail "the tailnet has more than one device for $1, so it signed in again"
  node=${found%% *}
  host=${found#* }
  host=${host%.}
}

tailnet_gets_page() { # tailnet_gets_page <Portal>
  local out
  find_node "$1" || return 1
  out=$(curl -q -sS --proxy "$OBSERVER_PROXY" -m 30 -w '\n%{http_code}' "https://$host/" 2>/dev/null) || return 1
  [[ "$out" == "$PAGE"$'\n\n200' ]]
}

# The first HTTPS request also waits for a certificate.
record_node() { # record_node <Portal>
  wait_for 300 "the tailnet to get the test page from $1" tailnet_gets_page "$1"
  hash_of "$node" >"$(saved node "$1")"
  pass "the tailnet gets HTTPS 200 and the test page from $1"
}

require_same_node() { # require_same_node [Portal]
  local name=${1:-$PORTAL} file
  file=$(saved node "$name")
  [[ -f "$file" ]] || fail "no node ID is recorded"
  wait_for 180 "the tailnet to get the test page from $name" tailnet_gets_page "$name"
  [[ "$(hash_of "$node")" == "$(cat "$file")" ]] || fail "the node ID changed"
  pass "same node ID, and the tailnet still gets HTTPS 200 and the test page"
}

require_same_identity() { # require_same_identity [Portal]
  require_same_url "$@"
  if observed; then require_same_node "$@"; else info "NOT CHECKED: the node ID and the HTTPS status, which need a tailnet observer"; fi
}

# --- Reachability from off the tailnet ---------------------------------------

# 100.64.0.0/10 and Tailscale's IPv6 range.
readonly TAILNET_ADDRESS='100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|fd7a:115c:a1e0:'

# This Mac stands for the internet, so it must not be on a tailnet.
require_off_tailnet() {
  local interfaces
  interfaces=$(ifconfig 2>/dev/null) || fail "refused: could not list network interfaces"
  if grep -E "inet6? ($TAILNET_ADDRESS)" <<<"$interfaces" >/dev/null; then
    fail "refused: this Mac is on a tailnet, so it cannot test public reachability; turn Tailscale off"
  fi
}

# Sets probe to "page", "none" (no HTTP response) or "http <code>".
probe_portal() {
  local url host resolved out last code address
  read_portal "$PORTAL"
  url=$(field portal.connection.portalURL)
  [[ "$url" == https://* ]] || fail "the Portal has no URL"
  # Asked of the system as well: curl reports no address when it cannot connect.
  host=${url#https://}
  resolved=$(dscacheutil -q host -a name "${host%%/*}" 2>/dev/null) || fail "could not look up the Portal's address"
  resolved=$(awk '$1 == "ip_address:" || $1 == "ipv6_address:" { print $2 }' <<<"$resolved")
  # The last line is curl's status code and the address it reached, if any.
  out=$(curl -q -sS --noproxy '*' -m 20 -w '\n%{http_code} %{remote_ip}' "$url" 2>/dev/null) || true
  last=${out##*$'\n'}
  out=${out%$'\n'*}
  code=${last%% *}
  address=${last#* }
  case "$code" in
    000 | "") probe=none ;;
    200) if [[ "${out%$'\n'}" == "$PAGE" ]]; then probe=page; else probe="http 200 without the test page"; fi ;;
    *) probe="http $code" ;;
  esac
  if grep -E "^($TAILNET_ADDRESS)" <<<"$address"$'\n'"$resolved" >/dev/null; then
    fail "the Portal resolved to a tailnet address, so this Mac is not testing public access"
  fi
}

# The page itself: an error page or a captive portal is not the internet.
control_works() {
  local body
  body=$(curl -q -fsS --noproxy '*' -m 20 "$CONTROL_URL" 2>/dev/null) && [[ "$body" == *"<BODY>Success</BODY>"* ]]
}

# "Cannot connect" proves nothing on a Mac that cannot reach anything.
unreachable_now() {
  probe_portal
  [[ "$probe" == none ]] || return 1
  control_works || fail "this Mac cannot reach the internet, so the Portal being unreachable proves nothing"
}

require_unreachable() { # require_unreachable <when>
  unreachable_now || fail "the Portal is reachable from the internet $1 ($probe)"
  pass "not reachable from the internet $1"
}

# Funnel may take a moment to close.
wait_until_unreachable() { # wait_until_unreachable <when>
  local start deadline
  start=$(date +%s)
  deadline=$((start + 60))
  until unreachable_now; do
    (($(date +%s) < deadline)) || fail "the Portal is still reachable from the internet 60s $1 ($probe)"
    sleep 5
  done
  pass "not reachable from the internet $1 (after $(($(date +%s) - start))s)"
}

# Public DNS for a new name can take a while.
wait_until_reachable() { # wait_until_reachable <when>
  local start deadline
  start=$(date +%s)
  deadline=$((start + 1800))
  while true; do
    probe_portal
    [[ "$probe" == page ]] && break
    (($(date +%s) < deadline)) || fail "the internet did not get the test page within 30 minutes $1 (last: $probe)"
    sleep 15
  done
  pass "the internet gets the test page $1 (after $(($(date +%s) - start))s)"
}

stamp() { info "$(date -u +%H:%M:%S) UTC $*"; }

# --- Commands ----------------------------------------------------------------

cmd_register() { # <candidate.dmg>
  local resume="" sha version
  require_account
  require_dmg "$1"
  sha=$(sha_of "$1")
  if [[ -e "$marker" || -L "$marker" ]]; then
    # An earlier run started. Continue only if nothing can be converted.
    resume=yes
    require_marker
    [[ "$(recorded_candidate)" == "$sha" ]] ||
      fail "refused: this Mac was set up with a different DMG; see Start over in the checklist"
    require_gui_session
    if [[ -e "$data" || -L "$data" ]]; then
      born_from_candidate ||
        fail "refused: Portico data exists that an earlier run did not finish, or did not create; on a disposable Mac see Start over in the checklist. $NOT_HERE"
    else
      no_process portico-helper || fail "refused: an older Portico is running, or processes could not be listed. $NOT_HERE"
    fi
    info "continuing an earlier register"
  else
    require_clean_mac
    pass "no Portico on this Mac"
  fi

  mount_dmg "$1"
  version=$(plutil -extract CFBundleShortVersionString raw -o - "$mounted/Portico.app/Contents/Info.plist" 2>/dev/null) || version=unknown
  info "candidate $version, DMG SHA-256 $sha"
  if [[ -z "$resume" ]]; then
    mkdir -m 700 "$marker" 2>/dev/null || fail "could not create the marker directory"
    echo "$sha" >"$marker/candidate"
  fi
  install_mounted
  pass "verified and installed the candidate"

  open_app
  wait_for_service
  pass "the service runs from $apps/Portico.app"
  wait_for 60 "the service to commit its data" born_from_candidate
  wait_for 60 "portico to reach the service" cli_ready
  portico logging disabled >/dev/null || fail "could not set the logging choice"
  pass "operational-support logging set to disabled"

  local pid
  pid=$(service_pid)
  quit_app
  sleep 30
  no_process Portico || fail "Portico is running again after it was quit"
  [[ "$(service_pid)" == "$pid" ]] || fail "the service did not survive Portico quitting"
  cli_ready || fail "portico cannot reach the service after Portico quit"
  pass "the service and portico work after Portico quit (same process)"
  open_app
  info "now open Settings from the menu bar item, click Turn Off and confirm, then run: turned-off"
}

require_turned_off() { # require_turned_off <when>
  local off
  off=$(defaults read "$BUNDLE_ID" BackgroundServiceTurnedOff 2>/dev/null) || off=""
  [[ "$off" == 1 ]] || fail "the service is not turned off $1 (no saved choice)"
  # Unregistering takes a moment.
  wait_for 30 "the service to unload; it is still loaded $1" job_absent
  no_process portico-service || fail "portico-service is still running $1"
  pass "turned off $1"
}

cmd_turned_off() {
  require_owned
  require_turned_off "after Turn Off"
  quit_app
  open_app
  sleep 10
  require_turned_off "after reopening Portico"
  info "now click Turn On in Settings, then run: turned-on"
}

cmd_turned_on() {
  require_owned
  local off
  off=$(defaults read "$BUNDLE_ID" BackgroundServiceTurnedOff 2>/dev/null) || off=""
  [[ "$off" == 0 ]] || fail "Turn On was not saved"
  wait_for_service
  wait_for 60 "portico to reach the service" cli_ready
  pass "turned on: the service runs from $apps/Portico.app"
  # Once portals has run, a missing Portal is a failure.
  if [[ -f "$marker/url" ]] || portal_exists "$PORTAL"; then
    require_no_sign_in_key
    wait_for 120 "$PORTAL to be online" portal_online "$PORTAL"
    require_same_identity
    require_stayed_stopped
    pass "$PORTAL is online and $STOPPED_PORTAL stayed stopped"
    # After every update, so that this covers them all.
    portico start "$STOPPED_PORTAL" >/dev/null || fail "could not start $STOPPED_PORTAL"
    wait_for 120 "$STOPPED_PORTAL to be online without signing in" portal_online "$STOPPED_PORTAL"
    require_same_identity "$STOPPED_PORTAL"
    portico stop "$STOPPED_PORTAL" --wait >/dev/null || fail "could not stop $STOPPED_PORTAL again"
    pass "$STOPPED_PORTAL came online without signing in, and is stopped again"
  fi
}

install_previous() { # install_previous <previous.dmg>
  local pid
  pid=$(service_pid)
  mount_dmg "$1"
  # On a rerun the previous build is already in, so nothing replaces the service.
  ! same_build || pid=""
  install_mounted
  open_app
  wait_for_service "$pid"
  wait_for 60 "portico to reach the service" cli_ready
  pass "installed the previous build; its service runs"
}

cmd_portals() { # <previous.dmg>
  require_owned
  require_previous "$1"
  require_local_page
  local name
  install_previous "$1"
  for name in "$PORTAL" "$STOPPED_PORTAL"; do
    portal_exists "$name" || portico create "$name" "$PORT" >/dev/null || fail "could not create Portal $name"
  done
  require_test_portal
  observed || info "approve each sign-in URL below in a browser; do not share the URLs"
  for name in "$PORTAL" "$STOPPED_PORTAL"; do
    portal_online "$name" && continue
    read_portal "$name"
    if [[ "$(field portal.desiredState)" == stopped ]]; then
      portico start "$name" >/dev/null || fail "could not start Portal $name"
    fi
    if observed; then
      wait_for 180 "$name to sign in with the key" portal_online "$name"
      continue
    fi
    portico login "$name" --wait >/dev/null ||
      fail "Portal $name did not sign in (approve the device if your tailnet asks); run this again"
  done
  for name in "$PORTAL" "$STOPPED_PORTAL"; do
    read_portal "$name"
    url_hash >"$(saved url "$name")"
    ! observed || record_node "$name"
  done
  portico stop "$STOPPED_PORTAL" --wait >/dev/null || fail "could not stop $STOPPED_PORTAL"
  pass "$PORTAL is online and $STOPPED_PORTAL is stopped"
}

registered_identity() { defaults read "$BUNDLE_ID" BackgroundServiceRegisteredIdentity 2>/dev/null || true; }
identity_is() { [[ "$(registered_identity)" == "$1" ]]; }

# An update is two halves, so that Portals can be checked before and after it.
# Sets pid and hash, which the caller declares, to the service that must go.
record_running_service() {
  pid=$(service_pid)
  [[ -n "$pid" ]] || fail "the service is not running"
  hash=$(sha_of "$app/Contents/Helpers/portico-service")
  [[ "$(registered_identity)" == "$hash" ]] || fail "the recorded service identity does not match the installed service; run portals again"
  pass "before: recorded identity matches the installed service"
}

replace_running_service() { # replace_running_service <candidate.dmg> <old pid> <old hash>
  local pid=$2 hash=$3 new
  mount_dmg "$1"
  [[ "$(mounted_service)" != "$hash" ]] ||
    fail "the candidate's service is already installed; run portals again to go back to the previous build (if it still says this, both builds have the same service)"
  quit_app
  [[ "$(service_pid)" == "$pid" ]] || fail "the service changed when Portico quit"
  install_mounted
  new=$(sha_of "$app/Contents/Helpers/portico-service")
  open_app
  wait_for_service "$pid"
  pass "the service was replaced (new process)"
  wait_for 10 "the recorded identity to be the candidate's service" identity_is "$new"
  pass "recorded identity matches the candidate's service and differs from before"
  wait_for 60 "portico to reach the service" cli_ready
}

cmd_update() { # <candidate.dmg>
  require_owned
  require_candidate "$1"
  require_local_page
  require_no_sign_in_key
  local pid hash
  record_running_service
  portal_online "$PORTAL" || fail "$PORTAL is not online; run portals first"
  require_same_identity
  read_portal "$STOPPED_PORTAL"
  [[ "$(field portal.desiredState)" == stopped ]] || fail "$STOPPED_PORTAL is not stopped; run portals first"

  replace_running_service "$1" "$pid" "$hash"
  wait_for 120 "$PORTAL to be online without signing in" portal_online "$PORTAL"
  require_same_identity
  require_stayed_stopped
  pass "$PORTAL is online without signing in and $STOPPED_PORTAL stayed stopped"
}

# For a Mac where nobody can sign in to Tailscale. It does not replace update.
cmd_update_without_portals() { # <previous.dmg> <candidate.dmg>
  require_owned
  require_previous "$1"
  require_candidate "$2"
  service_running || fail "the service is not running; click Turn On in Settings first"
  local pid hash
  install_previous "$1"
  wait_for 10 "the recorded identity to be the previous service" identity_is "$(sha_of "$app/Contents/Helpers/portico-service")"
  record_running_service
  replace_running_service "$2" "$pid" "$hash"
  info "NOT CHECKED: Portals, sign-ins and Portal URLs across the update; only portals and update check those"
}

cmd_update_turned_off() { # <previous.dmg> <candidate.dmg>
  require_owned
  require_previous "$1"
  require_candidate "$2"
  require_no_sign_in_key
  require_turned_off "before the update"
  mount_dmg "$1"
  install_mounted
  open_app
  sleep 10
  require_turned_off "with the previous build"
  mount_dmg "$2"
  install_mounted
  open_app
  sleep 10
  require_turned_off "after updating to the candidate"
  info "now click Turn On in Settings, then run: turned-on"
}

# Installs the published v0.0.2 on a clean runner. Nothing else here may open it.
cmd_upgrade_install() { # <v0.0.2.dmg> <candidate.dmg>
  require_hosted_runner
  require_account
  [[ ! -e "$marker" && ! -L "$marker" && ! -e "$upgrade_marker" && ! -L "$upgrade_marker" ]] ||
    fail "refused: this script has already set this Mac up. $NOT_HERE"
  require_dmg "$1"
  require_dmg "$2"
  [[ "$(sha_of "$1")" == "$old_sha256" ]] || fail "refused: the first DMG is not the published v0.0.2"
  require_clean_mac
  pass "no Portico on this Mac"
  helpers=(portico-helper)
  mount_dmg "$1"
  marker=$upgrade_marker
  mkdir -m 700 "$marker" 2>/dev/null || fail "could not create the marker directory"
  sha_of "$2" >"$marker/candidate"
  run_id >"$marker/run"
  install_mounted
  open_app
  pass "verified, installed and opened the published v0.0.2"
  info "now choose logging and add the Portal $PORTAL for port $PORT, then run: upgrade-record"
}

# v0.0.2 has no portico, so its Portal is seen only from the tailnet.
cmd_upgrade_record() {
  require_upgrade_mac
  wait_for 120 "v0.0.2 to write the Portal's identity" identity_exists
  require_only_test_portal
  require_local_page
  record_node "$PORTAL"
  hash_of "https://$host/" >"$marker/url"
  hash_of "${host%%.*}" >"$marker/name"
  info "now take the sign-in key from launchd, then run: upgrade"
}

cmd_upgrade() { # <candidate.dmg>
  require_upgrade_mac
  require_only_test_portal
  require_candidate "$1"
  require_local_page
  require_no_sign_in_key
  [[ -f "$marker/url" && -f "$marker/name" ]] || fail "run upgrade-record first"
  app_running || fail "v0.0.2 is not running"
  require_same_node

  local before
  quit_app
  wait_for 30 "portico-helper to quit" no_process portico-helper
  only_test_portal || fail "refused: the v0.0.2 data changed when Portico quit"
  before=$(sha_of "$data/installation-v4.json")
  mount_dmg "$1"
  install_mounted
  pass "replaced v0.0.2 with the candidate"

  open_app
  wait_for_service
  wait_for 120 "the conversion to be committed" conversion_committed
  require_converted "$before"
  wait_for 60 "portico to reach the service" cli_ready
  wait_for 120 "$PORTAL to be online without signing in" portal_online "$PORTAL"
  [[ "$(hash_of "$(field portal.connection.assignedName)")" == "$(cat "$marker/name")" ]] || fail "the Assigned Name changed"
  pass "same Assigned Name"
  require_same_identity
  portal_public_is private off || fail "$PORTAL is not private"
  pass "$PORTAL is online without signing in, and private"

  quit_app
  sleep 30
  no_process Portico || fail "Portico is running again after it was quit"
  service_running || fail "the service did not survive Portico quitting"
  require_same_node
  pass "$PORTAL stays up after Portico quit"
}

# Checks shared by every Public Access phase. public_phase makes any failure
# from here on say how to make the Portal private.
public_preconditions() {
  require_owned
  public_phase=yes
  require_off_tailnet
  require_test_portal
}

cmd_public_blocked() {
  public_preconditions
  require_local_page
  portal_public_is private off || fail "$PORTAL must be private and online first"
  portal_online "$PORTAL" || fail "$PORTAL is not online"
  require_same_url
  require_unreachable "while private"

  local rc=0 report
  doc=$(portico make-public "$PORTAL" --yes --wait --json) || rc=$?
  if ((rc == 0)); then
    fail "Public Access was enabled, so your policy already grants Funnel; remove the grant and start this step again"
  fi
  [[ "$rc" == 7 && "$(field wait.reason)" == blocked ]] || fail "make-public did not end Blocked (exit $rc, reason $(field wait.reason))"
  portal_public_is public blocked || fail "status is not public and blocked"
  pass "saved as public, listener blocked"
  portal_online "$PORTAL" || fail "the Portal is not online while blocked"
  require_unreachable "while Blocked"

  report=$(portico diagnostics "$PORTAL") || fail "could not read diagnostics"
  [[ "$report" == *"Public Access: public"* && "$report" == *"Public Access status: blocked"* &&
    "$report" == *"Public Access guidance:"* ]] || fail "diagnostics does not show public, blocked and guidance"
  [[ "$report" != *login.tailscale.com* && "$report" != *tskey-* ]] || fail "diagnostics holds a sign-in URL or key"
  pass "diagnostics shows blocked with guidance, and no sign-in URL or key"
  stamp "Blocked; the tailnet loop must still show 200"
  info "now grant Funnel to this Portal's device in the tailnet policy, then run: public-enable"
}

cmd_public_enable() {
  public_preconditions
  require_local_page
  read_portal "$PORTAL"
  [[ "$(field portal.publicAccess)" == public ]] || fail "$PORTAL is not saved as public; run public-blocked first"
  if [[ "$(field portal.connection.publicAccessStatus)" != enabled ]]; then
    portico retry-public "$PORTAL" --wait >/dev/null ||
      fail "still not enabled; a policy change can take a while, so wait a minute and run public-enable again"
  fi
  portal_public_is public enabled || fail "status is not public and enabled"
  pass "Public Access enabled"
  require_same_url
  stamp "Enabled"
  wait_until_reachable "after Enabled"
  portal_public_is public enabled || fail "status stopped being enabled"
}

cmd_public_restart() {
  public_preconditions
  require_local_page
  portal_public_is public enabled || fail "$PORTAL is not public and enabled; run public-enable first"
  local pid
  pid=$(service_pid)
  stamp "restarting the service"
  launchctl kickstart -k "$job" || fail "could not restart the service"
  wait_for 60 "a new service process" service_replaced "$pid"
  wait_for 120 "Public Access to be enabled again" portal_public_is public enabled
  pass "a restarted service enabled Public Access again by itself"
  require_same_url
  wait_until_reachable "after a service restart"
  sysctl -n kern.bootsessionuuid >"$marker/boot"
  quit_app
  info "now restart the Mac, log in, start the Local App again, do not open Portico, then run: public-after-reboot"
}

# Waits for the service before asking it about the Portal: the Mac just started.
cmd_public_after_reboot() {
  require_owned
  public_phase=yes
  require_off_tailnet
  require_local_page
  [[ -f "$marker/boot" ]] || fail "run public-restart first"
  local boot
  boot=$(sysctl -n kern.bootsessionuuid)
  [[ "$boot" != "$(cat "$marker/boot")" ]] || fail "the Mac has not restarted since public-restart"
  no_process Portico || fail "Portico is open; restart again and leave it closed"
  wait_for 120 "the service to start by itself" service_running
  wait_for 60 "portico to reach the service" cli_ready
  wait_for 120 "Public Access to be enabled" portal_public_is public enabled
  require_test_portal
  pass "after a restart, without opening Portico, Public Access is enabled"
  require_same_url
  wait_until_reachable "after restarting the Mac"
  stamp "reachable after the restart"
}

cmd_public_stop_start() {
  public_preconditions
  require_local_page
  portal_public_is public enabled || fail "$PORTAL is not public and enabled"
  wait_until_reachable "before stopping"
  portico stop "$PORTAL" --wait >/dev/null || fail "could not stop $PORTAL"
  stamp "stopped"
  wait_until_unreachable "after Stop"
  info "holding it stopped for 60s; the tailnet loop must fail during this time"
  sleep 60
  require_unreachable "while still stopped"
  stamp "starting"
  portico start "$PORTAL" --wait >/dev/null || fail "could not start $PORTAL"
  wait_for 120 "Public Access to be enabled again" portal_public_is public enabled
  pass "Start restored Public Access"
  require_same_url
  wait_until_reachable "after Start"
}

# No test page needed: making a Portal private must not wait for anything.
cmd_public_private() {
  public_preconditions
  portico make-private "$PORTAL" --wait >/dev/null || fail "make-private did not finish"
  stamp "made private"
  portal_public_is private off || fail "status is not private and off"
  wait_until_unreachable "after make-private"
  local pid
  pid=$(service_pid)
  stamp "restarting the service"
  launchctl kickstart -k "$job" || fail "could not restart the service"
  wait_for 60 "a new service process" service_replaced "$pid"
  wait_for 120 "$PORTAL to be online" portal_online "$PORTAL"
  portal_public_is private off || fail "the Portal did not stay private across a restart"
  require_unreachable "after a restart while private"
  pass "stayed private; the tailnet loop must show 200 again"
  public_phase=""
}

# Run once before logging out and again after logging in. A new service process
# proves that there was a new login session.
cmd_login_item() { # <on|off>
  local want=$1 state before found pid
  [[ "$want" == on || "$want" == off ]] || fail "use: login-item on, or login-item off"
  require_owned
  found=$(copies)
  [[ "$found" == "$app" ]] || fail "there is not exactly one copy of Portico in $apps (eject DMGs and remove other copies)"
  pass "one copy of Portico"
  state="$marker/login-$want"
  wait_for 60 "the service to run" service_running
  pid=$(service_pid)
  if [[ ! -f "$state" ]]; then
    quit_app
    echo "$pid" >"$state"
    info "Portico is quit. Log out, clear the option to reopen windows, log in, and run: login-item $want"
    return 0
  fi
  before=$(cat "$state")
  [[ "$pid" != "$before" ]] || fail "you have not logged out since the first run; log out, log in, and run it again"
  # One login, one verdict: a retry after a failure starts from the beginning.
  rm "$state"
  if [[ "$want" == on ]]; then
    wait_for 60 "Portico to open at login" app_running
    pass "Portico opened at login"
  else
    sleep 60
    no_process Portico || fail "Portico opened at login although Launch at Login is disabled"
    pass "Portico did not open at login"
  fi
}

usage() {
  cat <<'EOF'
usage: release-check.sh <command>

  register <candidate.dmg>                   first run on a clean Mac
  turned-off                                 after clicking Turn Off
  turned-on                                  after clicking Turn On
  portals <previous.dmg>                     install the previous build, create Portals
  update <candidate.dmg>                     update to the candidate
  update-without-portals <previous.dmg> <candidate.dmg>
                                             the service only, without sign-ins
  update-turned-off <previous.dmg> <candidate.dmg>
  public-blocked | public-enable | public-restart | public-after-reboot
  public-stop-start | public-private
  login-item on|off                          before logging out, and again after

only on a clean GitHub-hosted runner, with a tailnet observer:
  upgrade-install <v0.0.2.dmg> <candidate.dmg>
  upgrade-record                             after adding the Portal in v0.0.2
  upgrade <candidate.dmg>                    converts the data for good
EOF
}

main() {
  local name=${1:-} args
  [[ $# -gt 0 ]] && shift
  case "$name" in
    register | portals | update | login-item | upgrade) args=1 ;;
    update-turned-off | update-without-portals | upgrade-install) args=2 ;;
    turned-off | turned-on | public-blocked | public-enable | public-restart | \
      public-after-reboot | public-stop-start | public-private | upgrade-record) args=0 ;;
    *)
      usage >&2
      exit 64
      ;;
  esac
  trap cleanup EXIT
  [[ $# -eq $args ]] || fail "wrong number of arguments for $name"
  [[ "$SUFFIX" =~ ^(-[a-z0-9]+)*$ && ${#SUFFIX} -le 40 ]] || fail "RELEASE_CHECK_SUFFIX is not a valid end of a Portal name"
  info "release-check $name, macOS $(sw_vers -productVersion)"
  "cmd_${name//-/_}" "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # System tools only, so that nothing on PATH can stand in for a check.
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  export PATH
  main "$@"
fi
