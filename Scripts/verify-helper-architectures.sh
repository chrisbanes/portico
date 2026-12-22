#!/bin/bash

# Verifies the service binaries shipped in the release.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
temporary_directory="$(mktemp -d)"

cleanup() {
  rm -rf "$temporary_directory"
}
trap cleanup EXIT

cd "$repo_root"
for architecture in arm64; do
  service_path="$temporary_directory/portico-service-$architecture"
  PORTICO_GO_BUILD_CACHE="$repo_root/.build/verify-go-build-cache/macos-14" \
    ARCHS="$architecture" \
    ./Scripts/build-helper.sh "$service_path"

  architectures="$(lipo -archs "$service_path")"
  [[ "$architectures" == "$architecture" ]] || {
    echo "Expected $architecture service, found: $architectures" >&2
    exit 1
  }
  if ! vtool -arch "$architecture" -show-build "$service_path" | awk '
    /minos/ { found = 1; if ($2 != "14.0") exit 1 }
    END { exit !found }
  '; then
    echo "Expected $architecture service slice to support macOS 14.0" >&2
    exit 1
  fi
done

if ARCHS='arm64 unsupported' ./Scripts/build-helper.sh "$temporary_directory/invalid-service"; then
  echo "Unsupported service architectures must fail" >&2
  exit 1
fi

echo "Portico architecture-specific service verification passed"
