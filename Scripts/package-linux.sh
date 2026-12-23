#!/usr/bin/env bash
# Builds static Linux portico and portico-service binaries and packs each
# architecture with the systemd --user unit and LICENSE into a .tar.gz archive
# with a sibling .sha256 checksum file usable with `sha256sum -c`.
#
# Usage: Scripts/package-linux.sh VERSION OUTDIR [arch...]
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 VERSION OUTDIR [arch...]" >&2
  exit 64
fi

version="$1"
out_dir_arg="$2"
shift 2

if [[ ! "$version" =~ ^[A-Za-z0-9._-]+$ || "$version" == "." || "$version" == ".." ]]; then
  echo "Invalid version: $version" >&2
  exit 64
fi

if [[ $# -gt 0 ]]; then
  arches=("$@")
else
  arches=(amd64 arm64)
fi

for arch in "${arches[@]}"; do
  case "$arch" in
    amd64|arm64) ;;
    *)
      echo "Unsupported Linux architecture: $arch (expected amd64 or arm64)" >&2
      exit 64
      ;;
  esac
done

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
helper_root="$repo_root/helper"
unit_file="$repo_root/helper/packaging/linux/portico-service.service"
license_file="$repo_root/LICENSE"

mkdir -p "$out_dir_arg"
out_dir="$(cd -- "$out_dir_arg" && pwd)"

work_dir="$(mktemp -d)"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

write_sha256() {
  local dir="$1"
  local file="$2"
  (
    cd "$dir"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "$file" > "$file.sha256"
    elif command -v shasum >/dev/null 2>&1; then
      shasum -a 256 "$file" > "$file.sha256"
    else
      echo "Neither sha256sum nor shasum is available" >&2
      exit 1
    fi
  )
}

for arch in "${arches[@]}"; do
  top_dir="portico-${version}-linux-${arch}"
  stage_dir="$work_dir/$top_dir"
  archive_name="${top_dir}.tar.gz"
  staged_archive="$work_dir/$archive_name"

  rm -rf "$stage_dir" "$staged_archive"
  mkdir -p "$stage_dir"

  (
    cd "$helper_root"
    CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -o "$stage_dir/portico-service" ./cmd/portico-service
    CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -o "$stage_dir/portico" ./cmd/portico
  )

  chmod 0755 "$stage_dir/portico-service" "$stage_dir/portico"
  cp "$unit_file" "$stage_dir/portico-service.service"
  cp "$license_file" "$stage_dir/LICENSE"
  chmod 0644 "$stage_dir/portico-service.service" "$stage_dir/LICENSE"

  COPYFILE_DISABLE=1 tar --no-xattrs -czf "$staged_archive" -C "$work_dir" "$top_dir"
  mv -f "$staged_archive" "$out_dir/$archive_name"
  write_sha256 "$out_dir" "$archive_name"
done
