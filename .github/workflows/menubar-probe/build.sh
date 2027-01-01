#!/bin/bash
# build.sh <out>: the probes, the driver and Portico Dev, all ad-hoc signed.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); out=$1; mkdir -p "$out"
flags=(); [[ $(xcrun --sdk macosx --show-sdk-version) == 27* ]] && flags=(-D SDK27)
swiftc -parse-as-library ${flags[@]+"${flags[@]}"} -target arm64-apple-macos14.0 "$here/probe.swift" -o "$out/probe"
swiftc -target arm64-apple-macos14.0 "$here/drive.swift" -o "$out/drive"
for mode in appkit-menu appkit-action appkit-expanded swiftui-window swiftui-menu; do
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
[[ -n "${PROBES_ONLY:-}" ]] && exit 0
./Scripts/generate-xcode-project.sh
xcodebuild -quiet -project Portico.xcodeproj -scheme Portico -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/xcode ONLY_ACTIVE_ARCH=YES ARCHS=arm64 build
cp -R ".build/xcode/Build/Products/Debug/Portico Dev.app" "$out/"
