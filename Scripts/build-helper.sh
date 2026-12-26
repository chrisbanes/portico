#!/bin/bash

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: $0 <output-path> [go-package]" >&2
  exit 64
fi

output_path="$1"
go_package="${2:-./cmd/portico-service}"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
helper_root="$repo_root/helper"
architectures="${ARCHS:-${CURRENT_ARCH:-$(uname -m)}}"
work_dir="$(mktemp -d)"
macos_sdk="$(xcrun --sdk macosx --show-sdk-path)"
clang="$(xcrun --sdk macosx --find clang)"
macos_deployment_target="14.0"
# Keyed by deployment target and kept out of GOCACHE: Go's cache key ignores MACOSX_DEPLOYMENT_TARGET.
go_build_cache="${PORTICO_GO_BUILD_CACHE:-$HOME/Library/Caches/dev.chrisbanes.Portico-build/go-build/macos-${macos_deployment_target%.0}}"

cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

mkdir -p "$(dirname -- "$output_path")" "$go_build_cache"
if [[ -n "${PORTICO_GO_MOD_CACHE:-}" ]]; then
  mkdir -p "$PORTICO_GO_MOD_CACHE"
  export GOMODCACHE="$PORTICO_GO_MOD_CACHE"
fi

helper_architectures=()
for architecture in $architectures; do
  case "$architecture" in
    arm64)
      go_architecture="arm64"
      ;;
    x86_64)
      go_architecture="amd64"
      ;;
    *)
      echo "Unsupported helper architecture: $architecture" >&2
      exit 1
      ;;
  esac

  helper_architectures+=("$architecture")
  helper_slice="$work_dir/helper-$architecture"
  (
    cd "$helper_root"
    CC="$clang -arch $architecture -isysroot $macos_sdk" \
      CGO_ENABLED=1 \
      GOOS=darwin \
      GOARCH="$go_architecture" \
      MACOSX_DEPLOYMENT_TARGET="$macos_deployment_target" \
      GOCACHE="$go_build_cache" \
      go build -trimpath -o "$helper_slice" "$go_package"
  )
done

if [[ ${#helper_architectures[@]} -eq 1 ]]; then
  cp "$work_dir/helper-${helper_architectures[0]}" "$output_path"
else
  lipo -create "$work_dir"/helper-* -output "$output_path"
fi

chmod 755 "$output_path"
