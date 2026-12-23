#!/bin/bash

# Launches the installed release on a disposable machine and checks that it
# registers its bundled service, which imports the state and outlives the app.

set -euo pipefail

if [[ -z "${PORTICO_APP_PATH:-}" ]]; then
  echo "PORTICO_APP_PATH is required" >&2
  exit 1
fi

readonly LABEL=dev.chrisbanes.Portico.Service
app="$PORTICO_APP_PATH"
state_root="$HOME/Library/Application Support/Portico"
job="gui/$(id -u)/$LABEL"
app_pid=""
owns_job=""

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

wait_for() {
  local what=$1 deadline=$((SECONDS + 60))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || fail "timed out waiting for $what"
    sleep 0.5
  done
}

job_loaded() { launchctl print "$job" >/dev/null 2>&1; }
service_pid() { launchctl print "$job" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3 }'; }
service_running() { [[ -n "$(service_pid)" ]]; }
app_exited() { ! kill -0 "$app_pid" 2>/dev/null; }
cli_ready() { "$cli" list >/dev/null 2>&1; }

cleanup() {
  local status=$?
  set +e
  if [[ -n "$app_pid" ]] && kill -0 "$app_pid" 2>/dev/null; then
    kill "$app_pid"
    wait "$app_pid" 2>/dev/null
  fi
  if [[ -n "$owns_job" ]] && job_loaded; then
    launchctl print "$job" | grep -E 'state =|pid =|last exit code' >&2
    launchctl bootout "$job"
    for _ in {1..200}; do
      job_loaded || break
      sleep 0.1
    done
    if job_loaded; then
      echo "$LABEL is still loaded" >&2
      status=1
    fi
  fi
  exit "$status"
}
trap cleanup EXIT

info_plist="$app/Contents/Info.plist"
[[ -f "$info_plist" ]] || fail "installed Portico Info.plist is missing"
info() { /usr/libexec/PlistBuddy -c "Print :$1" "$info_plist"; }
[[ "$(info CFBundleDisplayName)" == "Portico" ]] || fail "installed display identity is invalid"
[[ "$(info CFBundleIdentifier)" == "dev.chrisbanes.Portico" ]] || fail "installed bundle identity is invalid"
[[ "$(info PorticoSupportDirectory)" == "Portico" ]] || fail "installed support identity is invalid"
[[ "$(info PorticoLaunchAtLoginAvailable)" == "YES" ]] || fail "installed Launch at Login capability is invalid"
[[ "$(info LSUIElement)" == "true" ]] || fail "installed app is not configured as a menu-bar-only application"
app_executable="$app/Contents/MacOS/$(info CFBundleExecutable)"
service="$app/Contents/Helpers/portico-service"
cli="$app/Contents/Helpers/portico"
[[ -x "$app_executable" ]] || fail "installed Portico app executable is missing"
[[ -x "$service" ]] || fail "installed bundled service is missing or not executable"
[[ -x "$cli" ]] || fail "installed bundled CLI is missing or not executable"

# A loaded service belongs to a real installation, which this must not touch.
if job_loaded; then
  fail "$LABEL is already loaded"
fi

owns_job=yes
"$app_executable" &
app_pid=$!

wait_for "the registered service" service_running
pid="$(service_pid)"
service_file="$(lsof -a -p "$pid" -d txt -Fn | sed -n 's/^n//p' | grep '/portico-service$' || true)"
[[ -n "$service_file" && "$service_file" -ef "$service" ]] || fail "$LABEL does not run the installed service: $service_file"
wait_for "the service to import the installation" test -f "$state_root/service/manifest.json"
wait_for "the packaged CLI to reach the registered service" cli_ready
kill -0 "$app_pid" 2>/dev/null || fail "Portico exited while the service started"

kill "$app_pid"
wait_for "Portico to quit" app_exited
app_pid=""

sleep 3.5
[[ "$(service_pid)" == "$pid" ]] || fail "the service did not survive Portico's exit"
"$cli" list >/dev/null || fail "the packaged CLI could not list Portals after Portico exited"

echo "Portico installed app smoke test passed"
