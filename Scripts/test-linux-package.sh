#!/usr/bin/env bash
# End-to-end check of the Linux release archive on a Linux CI runner under
# this user's systemd --user manager. Follows the exact install, upgrade and
# removal steps in docs/linux.md against the real HOME and production unit.
#
# Refuses to run unless GITHUB_ACTIONS=true and no existing Portico install
# or state is present.
#
# Usage: Scripts/test-linux-package.sh INITIAL_ARCHIVE UPGRADE_ARCHIVE
set -euo pipefail

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

step() {
  echo "PASS $1: $2"
}

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 INITIAL_ARCHIVE UPGRADE_ARCHIVE" >&2
  exit 64
fi

initial_archive="$1"
upgrade_archive="$2"

[[ "$(uname -s)" == Linux ]] || fail "this script runs only on Linux"
[[ "${GITHUB_ACTIONS:-}" == "true" ]] || fail "refusing to touch real HOME and production unit outside GitHub Actions (GITHUB_ACTIONS=true)"
[[ "$(id -u)" != 0 ]] || fail "must not run as root"
[[ -n "${XDG_RUNTIME_DIR:-}" ]] || fail "XDG_RUNTIME_DIR must be set"

for cmd in systemctl sha256sum tar install python3; do
  command -v "$cmd" >/dev/null 2>&1 || fail "$cmd is required"
done

for archive in "$initial_archive" "$upgrade_archive"; do
  [[ -f "$archive" ]] || fail "archive not found: $archive"
  [[ -f "${archive}.sha256" ]] || fail "checksum file not found: ${archive}.sha256"
done

bin_dir="$HOME/.local/bin"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
unit_file="$unit_dir/portico-service.service"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/portico"
runtime_dir="$XDG_RUNTIME_DIR/portico"

# Refuse if any Portico installation or state already exists.
for path in \
  "$bin_dir/portico" \
  "$bin_dir/portico-service" \
  "$unit_file" \
  "$state_dir" \
  "$runtime_dir"; do
  [[ ! -e "$path" && ! -L "$path" ]] || fail "existing Portico path found: $path"
done

if systemctl --user cat portico-service.service >/dev/null 2>&1; then
  fail "portico-service.service is already present in systemd --user"
fi

work_dir="$(mktemp -d)"
cleanup() {
  local status=$?
  set +e
  if [[ "$status" -ne 0 ]]; then
    systemctl --user status --no-pager portico-service 2>&1 || true
    journalctl --user -u portico-service --no-pager -n 50 2>&1 || true
    systemctl --user disable --now portico-service 2>/dev/null || true
  fi
  rm -rf "$work_dir"
  exit "$status"
}
trap cleanup EXIT

wait_for() {
  local what="$1"
  local cond="$2"
  local deadline=$((SECONDS + ${3:-60}))
  until eval "$cond"; do
    ((SECONDS < deadline)) || fail "timed out waiting for $what"
    sleep 0.5
  done
}

verify_and_extract() {
  local archive="$1"
  local dest="$2"
  local archive_dir archive_base
  archive_dir="$(cd -- "$(dirname -- "$archive")" && pwd)"
  archive_base="$(basename -- "$archive")"

  (cd "$archive_dir" && sha256sum -c "${archive_base}.sha256") >&2 || fail "checksum verification failed for $archive"

  mkdir -p "$dest"
  tar -xzf "$archive" -C "$dest" || fail "failed to extract $archive"

  local entries=("$dest"/*)
  [[ ${#entries[@]} -eq 1 && -d "${entries[0]}" ]] || fail "expected one top-level directory in $archive"
  local top="${entries[0]}"

  for required in portico portico-service portico-service.service LICENSE; do
    [[ -f "$top/$required" ]] || fail "missing $required in $archive"
  done
  [[ -x "$top/portico" && -x "$top/portico-service" ]] || fail "binaries in $archive are not executable"

  printf '%s\n' "$top"
}

service_pid() {
  local pid
  pid="$(systemctl --user show -p MainPID --value portico-service)"
  if [[ "$pid" != "0" && -n "$pid" ]]; then
    printf '%s\n' "$pid"
  fi
}

portal_ids() {
  "$bin_dir/portico" list --json | python3 -c '
import json, sys
doc = json.load(sys.stdin)
for p in sorted(doc.get("portals") or [], key=lambda x: x["id"]):
    print(p["id"], p["name"], p["desiredState"])
'
}

# 1. Verify checksum and install from the initial archive (matches docs/linux.md).
dir1="$(verify_and_extract "$initial_archive" "$work_dir/extract1")"
mkdir -p "$bin_dir" "$unit_dir"
install -m 0755 "$dir1/portico" "$dir1/portico-service" "$bin_dir/"
install -m 0644 "$dir1/portico-service.service" "$unit_dir/"
systemctl --user daemon-reload
systemctl --user enable --now portico-service

wait_for "portico-service IPC" '"$bin_dir/portico" list --json >/dev/null 2>&1'
systemctl --user is-active --quiet portico-service || fail "portico-service is not active"
pid1="$(service_pid)"
[[ -n "$pid1" ]] || fail "no MainPID for portico-service"
[[ "$(stat -c '%a' "$state_dir")" == "700" ]] || fail "unexpected state dir mode: $(stat -c '%a' "$state_dir")"
step 1 "verified checksum, installed archive, started portico-service (pid $pid1) and proved CLI-to-service IPC"

# 2. Configure logging, create a Portal, and stop it right away so CI does not
# keep a tailnet node running longer than needed.
"$bin_dir/portico" logging disabled >/dev/null
create_json="$("$bin_dir/portico" create ci-portal 18080 --json)"
portal_id="$(printf '%s' "$create_json" | python3 -c 'import json, sys; print(json.load(sys.stdin)["receipt"]["portalID"])')"
[[ -n "$portal_id" ]] || fail "create did not return a portalID: $create_json"
"$bin_dir/portico" stop "$portal_id" >/dev/null

before_upgrade="$(portal_ids)"
[[ "$before_upgrade" == "$portal_id ci-portal stopped" ]] || fail "unexpected portal state before upgrade: $before_upgrade"
step 2 "created Portal $portal_id (logging disabled) and stopped it immediately"

# 3. Upgrade from the second archive (matches docs/linux.md) and verify Portal
# UUIDs are preserved.
dir2="$(verify_and_extract "$upgrade_archive" "$work_dir/extract2")"
systemctl --user stop portico-service
install -m 0755 "$dir2/portico" "$dir2/portico-service" "$bin_dir/"
install -m 0644 "$dir2/portico-service.service" "$unit_dir/"
systemctl --user daemon-reload
systemctl --user start portico-service

wait_for "upgraded portico-service IPC" '"$bin_dir/portico" list --json >/dev/null 2>&1'
systemctl --user is-active --quiet portico-service || fail "portico-service is not active after upgrade"
pid2="$(service_pid)"
[[ -n "$pid2" && "$pid2" != "$pid1" ]] || fail "expected new MainPID after upgrade (was $pid1, now $pid2)"

after_upgrade="$(portal_ids)"
[[ "$after_upgrade" == "$before_upgrade" ]] || fail "Portal state changed across upgrade: $before_upgrade -> $after_upgrade"
step 3 "upgraded from second archive (pid $pid1 -> $pid2) with Portal UUID $portal_id unchanged"

# 4. Remove by the documented steps (matches docs/linux.md) and verify binaries,
# unit, service and socket are gone.
systemctl --user disable --now portico-service
rm -f "$bin_dir/portico" "$bin_dir/portico-service"
rm -f "$unit_file"
systemctl --user daemon-reload
systemctl --user reset-failed portico-service 2>/dev/null || true

[[ ! -e "$bin_dir/portico" && ! -e "$bin_dir/portico-service" ]] || fail "binaries still exist after removal"
[[ ! -e "$unit_file" ]] || fail "unit file still exists after removal"
if systemctl --user is-active --quiet portico-service; then
  fail "portico-service is still active after removal"
fi
if systemctl --user is-enabled --quiet portico-service 2>/dev/null; then
  fail "portico-service is still enabled after removal"
fi
[[ ! -e "$runtime_dir/management.sock" ]] || fail "management socket still exists after removal"
[[ -d "$state_dir" ]] || fail "state directory should remain until explicitly deleted"

rm -rf "$state_dir"
[[ ! -e "$state_dir" ]] || fail "state directory still exists after explicit deletion"
step 4 "removed binaries, unit, service, socket and state cleanly"

echo "PASS: Linux package install, upgrade and removal verified"
