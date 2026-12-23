#!/bin/bash

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
project_path="$repo_root/Portico.xcodeproj"
snapshot_dir="$(mktemp -d)"

cleanup() {
  rm -rf "$snapshot_dir"
}
trap cleanup EXIT

cd "$repo_root"

if [[ -n "$(git ls-files -- Portico.xcodeproj)" ]]; then
  echo "Portico.xcodeproj must be untracked" >&2
  exit 1
fi

if ! git check-ignore --quiet --no-index Portico.xcodeproj/; then
  echo "Portico.xcodeproj must be ignored" >&2
  exit 1
fi

if [[ -e "$project_path" && ! -d "$project_path" ]]; then
  echo "Portico.xcodeproj is not a directory" >&2
  exit 1
fi

rm -rf "$project_path"
./Scripts/generate-xcode-project.sh
cp -R "$project_path" "$snapshot_dir/Portico.xcodeproj"
./Scripts/generate-xcode-project.sh
diff -ru "$snapshot_dir/Portico.xcodeproj" "$project_path"

project_listing="$(xcodebuild -list -project "$project_path")"
printf '%s\n' "$project_listing"

for target in PorticoApplication Portico PorticoTests PorticoUITests; do
  if ! awk -v target="$target" '/^[[:space:]]*Targets:/ { in_targets = 1; next } in_targets && /^[[:space:]]*Schemes:/ { exit } in_targets && $0 ~ "^[[:space:]]*" target "[[:space:]]*$" { found = 1 } END { exit !found }' <<<"$project_listing"; then
    echo "Generated project is missing the $target target" >&2
    exit 1
  fi
done

application_settings="$(xcodebuild -showBuildSettings -project "$project_path" -target PorticoApplication -configuration Debug)"
if ! awk '/^[[:space:]]*PRODUCT_TYPE[[:space:]]*=[[:space:]]*com\.apple\.product-type\.library\.static$/ { found = 1 } END { exit !found }' <<<"$application_settings"; then
  echo "PorticoApplication must be a static library" >&2
  exit 1
fi

app_settings="$(xcodebuild -showBuildSettings -project "$project_path" -target Portico -configuration Debug)"
release_app_settings="$(xcodebuild -showBuildSettings -project "$project_path" -target Portico -configuration Release)"
for expected in \
  'PRODUCT_NAME = Portico Dev' \
  'PRODUCT_BUNDLE_IDENTIFIER = dev.chrisbanes.Portico.Debug' \
  'PORTICO_SUPPORT_DIRECTORY = Portico Dev' \
  'PORTICO_LAUNCH_AT_LOGIN_AVAILABLE = NO'; do
  grep -Fq "$expected" <<<"$app_settings" || { echo "Debug app setting is missing: $expected" >&2; exit 1; }
done
for expected in \
  'PRODUCT_NAME = Portico' \
  'PRODUCT_BUNDLE_IDENTIFIER = dev.chrisbanes.Portico' \
  'PORTICO_SUPPORT_DIRECTORY = Portico' \
  'PORTICO_LAUNCH_AT_LOGIN_AVAILABLE = YES'; do
  grep -Fq "$expected" <<<"$release_app_settings" || { echo "Release app setting is missing: $expected" >&2; exit 1; }
done

derived_data="$repo_root/.build/project-generation"
for configuration in Debug Release; do
  xcodebuild -project "$project_path" -scheme Portico -configuration "$configuration" -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived_data" build
done
assert_info_value() {
  local actual
  actual="$(/usr/libexec/PlistBuddy -c "Print :$2" "$1")"
  [[ "$actual" == "$3" ]] || { echo "Info.plist $2 must be $3, got $actual" >&2; exit 1; }
}
debug_info="$derived_data/Build/Products/Debug/Portico Dev.app/Contents/Info.plist"
release_info="$derived_data/Build/Products/Release/Portico.app/Contents/Info.plist"
for info in "$debug_info" "$release_info"; do
  [[ -f "$info" ]] || { echo "Expected emitted Info.plist is missing: $info" >&2; exit 1; }
  assert_info_value "$info" CFBundleShortVersionString 0.0.0
  assert_info_value "$info" CFBundleVersion 1
  assert_info_value "$info" LSUIElement true
done
assert_info_value "$debug_info" CFBundleExecutable "Portico Dev"
assert_info_value "$debug_info" CFBundleDisplayName "Portico Dev"
assert_info_value "$debug_info" CFBundleIdentifier dev.chrisbanes.Portico.Debug
assert_info_value "$debug_info" PorticoSupportDirectory "Portico Dev"
assert_info_value "$debug_info" PorticoLaunchAtLoginAvailable NO
assert_info_value "$release_info" CFBundleExecutable Portico
assert_info_value "$release_info" CFBundleDisplayName Portico
assert_info_value "$release_info" CFBundleIdentifier dev.chrisbanes.Portico
assert_info_value "$release_info" PorticoSupportDirectory Portico
assert_info_value "$release_info" PorticoLaunchAtLoginAvailable YES
for info in "$debug_info" "$release_info"; do
  contents="$(dirname -- "$info")"
  bundle_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$info")"
  agent="${bundle_id}.Service.plist"
  [[ -x "$contents/Helpers/portico-service" ]] || { echo "$contents is missing its portico-service" >&2; exit 1; }
  [[ -x "$contents/Helpers/portico" ]] || { echo "$contents is missing its portico CLI" >&2; exit 1; }
  # Exactly this variant's LaunchAgent, never another variant's or the test template.
  [[ "$(ls "$contents/Library/LaunchAgents")" == "$agent" ]] || { echo "$contents must embed only $agent" >&2; exit 1; }
  cmp "$repo_root/helper/packaging/macos/$agent" "$contents/Library/LaunchAgents/$agent"
  [[ "$(/usr/libexec/PlistBuddy -c "Print :BundleProgram" "$contents/Library/LaunchAgents/$agent")" == Contents/Helpers/portico-service ]] || {
    echo "$agent does not start the embedded service" >&2
    exit 1
  }
  signature="$(codesign --display --verbose=4 "$contents/Helpers/portico-service" 2>&1)"
  if ! grep -Fxq "Identifier=${agent%.plist}" <<<"$signature" || grep -Fq linker-signed <<<"$signature"; then
    echo "The service in $contents must be signed as ${agent%.plist}, not by the linker" >&2
    exit 1
  fi
  cli_signature="$(codesign --display --verbose=4 "$contents/Helpers/portico" 2>&1)"
  if ! grep -Fxq "Identifier=${bundle_id}.CLI" <<<"$cli_signature" || grep -Fq linker-signed <<<"$cli_signature"; then
    echo "The CLI in $contents must be signed as ${bundle_id}.CLI, not by the linker" >&2
    exit 1
  fi
  codesign --verify --deep --strict "$(dirname -- "$contents")"
done
if ! awk '/^[[:space:]]*ASSETCATALOG_COMPILER_APPICON_NAME[[:space:]]*=[[:space:]]*AppIcon$/ { found = 1 } END { exit !found }' <<<"$app_settings"; then
  echo "Portico must compile the AppIcon layered icon" >&2
  exit 1
fi

app_icon="$repo_root/PorticoLauncher/AppIcon.icon"
if [[ ! -f "$app_icon/icon.json" ]]; then
  echo "Portico is missing its layered AppIcon.icon" >&2
  exit 1
fi

icon_layers="$(python3 -c 'import json, pathlib, sys; data = json.loads(pathlib.Path(sys.argv[1]).read_text()); print(*(layer["image-name"] for group in data["groups"] for layer in group["layers"]), sep="\n")' "$app_icon/icon.json")"
if [[ -z "$icon_layers" ]]; then
  echo "AppIcon does not declare any layers" >&2
  exit 1
fi

while IFS= read -r layer; do
  if [[ ! -f "$app_icon/Assets/$layer" ]]; then
    echo "AppIcon is missing $layer" >&2
    exit 1
  fi
done <<<"$icon_layers"

project_metadata="$project_path/project.pbxproj"
if ! grep -Fq 'AppIcon.icon' "$project_metadata"; then
  echo "Generated project is missing AppIcon.icon" >&2
  exit 1
fi
library_target_id="$(awk '
  /\/\* PorticoApplication \*\/ = \{$/ { candidate = $1; in_target = 1; next }
  in_target && /isa = PBXNativeTarget;/ { native_target = 1 }
  in_target && native_target && /name = PorticoApplication;/ { print candidate; exit }
  in_target && /^\t\t};$/ { in_target = 0; native_target = 0 }
' "$project_metadata")"
library_dependency_id="$(awk -v target="$library_target_id" '
  /\/\* PBXTargetDependency \*\/ = \{$/ { candidate = $1; in_dependency = 1; next }
  in_dependency && $0 ~ "target = " target " /\\* PorticoApplication \\*/;" { print candidate; exit }
  in_dependency && /^\t\t};$/ { in_dependency = 0 }
' "$project_metadata")"
if [[ -z "$library_target_id" || -z "$library_dependency_id" ]] || ! awk -v dependency="$library_dependency_id" '
  /\/\* PorticoTests \*\/ = \{$/ { in_target = 1; next }
  in_target && $1 == dependency { found = 1; next }
  in_target && /name = PorticoTests;/ { exit }
  END { exit !found }
' "$project_metadata"; then
  echo "PorticoTests must directly depend on PorticoApplication" >&2
  exit 1
fi

unit_test_settings="$(xcodebuild -showBuildSettings -project "$project_path" -target PorticoTests -configuration Debug)"
if awk '/^[[:space:]]*(TEST_HOST|BUNDLE_LOADER)[[:space:]]*=/ { found = 1 } END { exit !found }' <<<"$unit_test_settings"; then
  echo "PorticoTests must not use an application host or bundle loader" >&2
  exit 1
fi

ui_test_settings="$(xcodebuild -showBuildSettings -project "$project_path" -target PorticoUITests -configuration Debug)"
if ! awk '/^[[:space:]]*TEST_TARGET_NAME[[:space:]]*=[[:space:]]*Portico$/ { found = 1 } END { exit !found }' <<<"$ui_test_settings"; then
  echo "PorticoUITests must target the Portico application" >&2
  exit 1
fi

for scheme in Portico "Portico UI Tests"; do
  if ! awk -v scheme="$scheme" '/^[[:space:]]*Schemes:/ { in_schemes = 1; next } in_schemes && $0 ~ "^[[:space:]]*" scheme "[[:space:]]*$" { found = 1 } END { exit !found }' <<<"$project_listing"; then
    echo "Generated project is missing the $scheme scheme" >&2
    exit 1
  fi
done

scheme_dir="$project_path/xcshareddata/xcschemes"
scheme_test_action() {
  awk 'index($0, "<TestAction") { in_test_action = 1 } in_test_action { print } index($0, "</TestAction>") { exit }' "$1"
}

headless_test_action="$(scheme_test_action "$scheme_dir/Portico.xcscheme")"
ui_test_action="$(scheme_test_action "$scheme_dir/Portico UI Tests.xcscheme")"
headless_testable_count="$(awk 'index($0, "<TestableReference") { count++ } END { print count + 0 }' <<<"$headless_test_action")"
ui_testable_count="$(awk 'index($0, "<TestableReference") { count++ } END { print count + 0 }' <<<"$ui_test_action")"

if [[ "$headless_testable_count" != 1 ]] || ! grep -Fq 'BlueprintName = "PorticoTests"' <<<"$headless_test_action"; then
  echo "Portico scheme must select only PorticoTests" >&2
  exit 1
fi

if [[ "$ui_testable_count" != 1 ]] || ! grep -Fq 'BlueprintName = "PorticoUITests"' <<<"$ui_test_action"; then
  echo "Portico UI Tests scheme must select only PorticoUITests" >&2
  exit 1
fi
