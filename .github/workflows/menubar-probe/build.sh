#!/bin/bash
# build.sh <out>: label variants, the AX reader, and Portico Dev before and after.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); out=$1; mkdir -p "$out"
swiftc -parse-as-library -target arm64-apple-macos14.0 "$here/probe.swift" -o "$out/probe"
swiftc -target arm64-apple-macos14.0 "$here/drive.swift" -o "$out/drive"
for mode in label label-modifier image-modifier nsimage title-init; do
  c="$out/Probe-$mode.app/Contents"; mkdir -p "$c/MacOS"; cp "$out/probe" "$c/MacOS/Probe-$mode"
  cat >"$c/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Probe-$mode</string><key>CFBundleIdentifier</key><string>example.probe.$mode</string>
<key>CFBundleName</key><string>Probe-$mode</string><key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/><key>ProbeMode</key><string>$mode</string></dict></plist>
P
  codesign -s - --force "$out/Probe-$mode.app"
done
rm "$out/probe"
git worktree add "$RUNNER_TEMP/base" fb0a515fb1372e5aac72cb12a2ce80b10090d720
for side in before after; do
  dir=$PWD; [[ $side == before ]] && dir=$RUNNER_TEMP/base
  (cd "$dir" && ./Scripts/generate-xcode-project.sh &&
    xcodebuild -quiet -project Portico.xcodeproj -scheme Portico -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode ONLY_ACTIVE_ARCH=YES ARCHS=arm64 build)
  mkdir -p "$out/$side"; cp -R "$dir/.build/xcode/Build/Products/Debug/Portico Dev.app" "$out/$side/"
done
