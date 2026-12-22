#!/bin/bash

# Runs the Debug app as a client of a real service process, a porticofake
# portico-service under launchd with the test label and temporary roots, and
# checks that the app's exit leaves the service and its Enabled Portal alone.
# It never registers a service and never touches the production or Dev roots.

set -euo pipefail

readonly LABEL=dev.chrisbanes.Portico.ServiceTest
readonly HERMES="portal 9f55ca93-d7b3-4eab-a871-310ea576005a hermes enabled"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
derived_data="$repo_root/.build/xcode"
products_directory="$derived_data/Build/Products/Debug"
job="gui/$(id -u)/$LABEL"
app_pid=""
smoke_root=""
owns_job=""

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

wait_for() {
  local what=$1 deadline=$((SECONDS + 30))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || fail "timed out waiting for $what"
    sleep 0.2
  done
}

job_loaded() { launchctl print "$job" >/dev/null 2>&1; }
job_unloaded() { ! job_loaded; }
app_exited() { ! kill -0 "$app_pid" 2>/dev/null; }

cleanup() {
  local status=$?
  set +e
  if [[ -n "$app_pid" ]] && kill -0 "$app_pid" 2>/dev/null; then
    kill "$app_pid"
    wait "$app_pid" 2>/dev/null
  fi
  if [[ -n "$owns_job" ]]; then
    launchctl bootout "$job" 2>/dev/null
    for _ in {1..100}; do
      job_unloaded && break
      sleep 0.1
    done
    if job_loaded; then
      echo "$LABEL is still loaded; preserving $smoke_root" >&2
      exit 1
    fi
  fi
  [[ "$smoke_root" == /private/tmp/PorticoSmoke.* ]] && rm -rf "$smoke_root"
  exit "$status"
}
trap cleanup EXIT

job_unloaded || fail "$LABEL is already loaded; another run may be using it"

cd "$repo_root"
./Scripts/generate-xcode-project.sh
xcodebuild \
  -project Portico.xcodeproj \
  -scheme Portico \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$derived_data" \
  ONLY_ACTIVE_ARCH=YES \
  ARCHS=arm64 \
  build

app="$products_directory/Portico Dev.app"
[[ -d "$app" ]] || fail "expected the Debug Portico Dev app product"
info_plist="$app/Contents/Info.plist"
info() { /usr/libexec/PlistBuddy -c "Print :$1" "$info_plist"; }
[[ "$(info CFBundleDisplayName)" == "Portico Dev" ]] || fail "Debug display identity is invalid"
[[ "$(info CFBundleIdentifier)" == "dev.chrisbanes.Portico.Debug" ]] || fail "Debug bundle identity is invalid"
[[ "$(info PorticoSupportDirectory)" == "Portico Dev" ]] || fail "Debug support identity is invalid"
[[ "$(info PorticoLaunchAtLoginAvailable)" == "NO" ]] || fail "Debug Launch at Login capability is invalid"
[[ "$(info LSUIElement)" == "true" ]] || fail "the app is not configured as a menu-bar-only application"
app_executable="$app/Contents/MacOS/$(info CFBundleExecutable)"
[[ -x "$app_executable" ]] || fail "the app executable is missing"
[[ -x "$app/Contents/Helpers/portico-service" ]] || fail "the bundled service is missing or not executable"

smoke_root="$(mktemp -d /private/tmp/PorticoSmoke.XXXXXX)"
mkdir -m 700 "$smoke_root"/{home,state,run,fake}
printf 'Smoke temporary root: %s\n' "$smoke_root"

(cd helper &&
  go build -tags porticofake -o "$smoke_root/portico-service" ./cmd/portico-service &&
  go build -o "$smoke_root/lifecycleclient" ./internal/servicehost/internal/lifecycleclient)
# One Enabled Portal, imported from the released format.
install -m 600 helper/internal/installation/testdata/v5-public-local-app.json "$smoke_root/state/installation-v5.json"
sed -e "s|@PROGRAM@|$smoke_root/portico-service|" -e "s|@STATE_ROOT@|$smoke_root/state|" \
  -e "s|@RUNTIME_DIR@|$smoke_root/run|" -e "s|@FAKE_RUNTIME@|$smoke_root/fake|" \
  -e "s|@STDERR@|$smoke_root/service.stderr|" \
  "helper/packaging/macos/$LABEL.plist" >"$smoke_root/$LABEL.plist"

client_state() { "$smoke_root/lifecycleclient" -runtime-dir "$smoke_root/run" state 2>/dev/null; }
service_pid() { launchctl print "$job" | awk '$1 == "pid" && $2 == "=" { print $3 }'; }
runtime_log() { cat "$smoke_root/fake/runtime.log"; }
reconciled() { [[ "$(runtime_log 2>/dev/null)" == *'"call":"reconcile","enabled":["9f55ca93'* ]]; }
hermes_enabled() { [[ $'\n'"$(client_state)" == *$'\n'"$HERMES "* ]]; }

owns_job=yes
launchctl bootstrap "gui/$(id -u)" "$smoke_root/$LABEL.plist"
wait_for "the service to reconcile its Enabled Portal" reconciled
hermes_enabled || fail "the seeded Portal is not Enabled"
pid_before="$(service_pid)"
log_before="$(runtime_log)"
[[ -n "$pid_before" ]] || fail "no service PID"
printf 'Test service PID: %s\n' "$pid_before"

CFFIXED_USER_HOME="$smoke_root/home" \
PORTICO_SMOKE_SERVICE="accepted-management-v1" \
PORTICO_SMOKE_ROOT="$smoke_root" \
"$app_executable" &
app_pid=$!
printf 'Owned app PID: %s\n' "$app_pid"

wait_for "the app's first snapshot" test -f "$smoke_root/smoke-snapshot-witness"
[[ "$(cat "$smoke_root/smoke-snapshot-witness")" == "$HERMES" ]] || fail "the app saw other Portals than the service's"
kill -0 "$app_pid" 2>/dev/null || fail "the app exited after its first snapshot"
[[ -z "$(pgrep -P "$app_pid" || true)" ]] || fail "the app started a child process"

kill "$app_pid"
wait_for "the app to quit" app_exited
app_pid=""

# Long enough for a disconnect to have reached the runtime.
sleep 2
[[ "$(service_pid)" == "$pid_before" ]] || fail "the service did not survive the app's exit"
hermes_enabled || fail "the Portal is not Enabled after the app's exit"
[[ "$(runtime_log)" == "$log_before" ]] || fail "the app's launch or exit reached the Portal nodes"
for name in "Portico" "Portico Dev"; do
  [[ ! -e "$smoke_root/home/Library/Application Support/$name" ]] || fail "the app wrote to a $name state root"
done

echo "Portico local app smoke test passed"
