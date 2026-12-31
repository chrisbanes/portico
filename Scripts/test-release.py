#!/usr/bin/env python3

"""Credential-free checks for the externally visible release contract."""

from pathlib import Path
import subprocess


ROOT = Path(__file__).parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
RELEASE = (WORKFLOWS / "release.yml").read_text(encoding="utf-8")
PROJECT_YML = (ROOT / "project.yml").read_text(encoding="utf-8")
FASTFILE = (ROOT / "fastlane" / "Fastfile").read_text(encoding="utf-8")
HOMEBREW_TAP = (ROOT / "fastlane" / "homebrew_tap.rb").read_text(encoding="utf-8")
LOCAL_SMOKE_TEST = (ROOT / "Scripts" / "smoke-test-local-app.sh").read_text(encoding="utf-8")
INSTALLED_SMOKE_TEST = (ROOT / "Scripts" / "smoke-test-installed-app.sh").read_text(encoding="utf-8")
ARTIFACT_VERIFIER = (ROOT / "Scripts" / "verify-release-artifact.sh").read_text(encoding="utf-8")
HELPER_VERIFIER = (ROOT / "Scripts" / "verify-helper-architectures.sh").read_text(encoding="utf-8")

assert "workflow_dispatch:" in RELEASE
assert not any(f"  {trigger}:" in RELEASE for trigger in ("pull_request", "push"))
assert "environment: public-release" in RELEASE
assert "github.ref == 'refs/heads/main'" in RELEASE
assert "ref: main" in RELEASE
assert "timeout-minutes: 180" in RELEASE
assert "source_commit:" not in RELEASE
assert "SOURCE_COMMIT" not in RELEASE
assert "bundle exec fastlane mac release" in RELEASE
VERSION_CHECK = r'[[ "$VERSION" =~ ^0\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]'
assert VERSION_CHECK in RELEASE
assert "      - name: Validate release version\n" in RELEASE
assert RELEASE.index("Validate release version") < RELEASE.index("actions/checkout")
assert RELEASE.index(VERSION_CHECK) < RELEASE.index("bundle exec fastlane mac test")
assert all(
    "HOMEBREW_TAP_TOKEN" not in workflow.read_text(encoding="utf-8")
    for workflow in WORKFLOWS.glob("*.yml")
    if workflow.name != "release.yml"
)

for required in (
    r"/\A0\.(0|[1-9]\d*)\.(0|[1-9]\d*)\z/",
    'source_commit = sh("git", "rev-parse", "HEAD").strip',
    "app_store_connect_api_key(",
    "build_mac_app(",
    "notarize(package:",
    "run_tests(",
    "set_github_release(",
    'script("verify-release-artifact.sh")',
    'script("smoke-test-local-app.sh")',
    '"Contents/Helpers/portico-service"',
    '"Contents/Helpers/portico"',
    "[app_executable, service_path, cli_path]",
    'sh("codesign", "--force", "--options", "runtime", "--timestamp", "--identifier", "dev.chrisbanes.Portico.CLI", "--sign", signing_identity, cli_path)',
    'ARCHITECTURES = %w[arm64].freeze',
    'LINUX_ARCHITECTURES = %w[amd64 arm64].freeze',
    '"Portico-#{version}-#{architecture}.dmg"',
    '"portico-#{version}-linux-#{architecture}.tar.gz"',
    'script("package-linux.sh")',
    '"--clobber"',
    'Checksum mismatch for',
    "architectures: missing_architectures",
):
    assert required in FASTFILE, required

assert FASTFILE.index("dev.chrisbanes.Portico.CLI") < FASTFILE.index(
    'sh("codesign", "--force", "--options", "runtime", "--timestamp", "--sign", signing_identity, app_path)'
)

for required in (
    '"$(BUILT_PRODUCTS_DIR)/$(CONTENTS_FOLDER_PATH)/Helpers/portico"',
    "./cmd/portico",
    "${PRODUCT_BUNDLE_IDENTIFIER}.CLI",
):
    assert required in PROJECT_YML, required

assert '"repos/#{REPOSITORY}/releases?per_page=100"' in FASTFILE
assert "tag_name" in FASTFILE
assert "releases/tags/" not in FASTFILE

ordered = (
    "build(version: version",
    'script("package-linux.sh")',
    "set_github_release(",
    '"--clobber"',
    "verify-release-artifact.sh",
    "Checksum mismatch for",
    "update_homebrew_tap(",
    'body: { draft: false }',
)
positions = [FASTFILE.index(marker, FASTFILE.index('lane :release')) for marker in ordered]
assert positions == sorted(positions)

for required in (
    'sha256 "#{arm64_checksum}"',
    "https://github.com/chrisbanes/portico/releases/download/v\\#{version}/Portico-\\#{version}-arm64.dmg",
    "depends_on arch: :arm64",
    'binary "\\#{appdir}/Portico.app/Contents/Helpers/portico"',
    'uninstall launchctl: "dev.chrisbanes.Portico.Service", quit: "dev.chrisbanes.Portico"',
    '"brew", "audit", "--cask", "--strict"',
    '"operationalLogging":"disabled"',
    '"push", "origin", "HEAD:main"',
):
    assert required in HOMEBREW_TAP, required

tap_ordered = (
    '"brew", "audit", "--cask", "--strict"',
    "publish_release.call",
    'File.join(state_root, "installation-v4.json")',
    '"Scripts/smoke-test-installed-app.sh"',
    '"push", "origin", "HEAD:main"',
)
tap_positions = [HOMEBREW_TAP.index(marker) for marker in tap_ordered]
assert tap_positions == sorted(tap_positions)
assert '"Scripts/smoke-test-local-app.sh"' not in HOMEBREW_TAP
# Every removal of the state root clears the service's immutable guards first.
assert HOMEBREW_TAP.count("rm_rf(state_root)") == 1
assert HOMEBREW_TAP.index('"chflags", "-R", "nouchg", state_root') < HOMEBREW_TAP.index("rm_rf(state_root)")
assert '"PORTICO_APP_PATH" => File.join(app_directory, "Portico.app")' in HOMEBREW_TAP

assert 'app="$products_directory/Portico Dev.app"' in LOCAL_SMOKE_TEST
assert "*.app" not in LOCAL_SMOKE_TEST
assert "PORTICO_APP_PATH" not in LOCAL_SMOKE_TEST
assert "-configuration Debug" in LOCAL_SMOKE_TEST
assert "CFFIXED_USER_HOME" in LOCAL_SMOKE_TEST
assert "PORTICO_SMOKE_SERVICE" in LOCAL_SMOKE_TEST
assert "PORTICO_SMOKE_ROOT" in LOCAL_SMOKE_TEST
assert "LABEL=dev.chrisbanes.Portico.ServiceTest\n" in LOCAL_SMOKE_TEST
assert "-tags porticofake" in LOCAL_SMOKE_TEST
assert "CFBundleExecutable" in LOCAL_SMOKE_TEST
assert "CFBundleIdentifier" in LOCAL_SMOKE_TEST
assert 'kill "$app_pid"' in LOCAL_SMOKE_TEST
assert "osascript" not in LOCAL_SMOKE_TEST
assert "Portico.app" not in LOCAL_SMOKE_TEST
assert "\nHOME=" not in LOCAL_SMOKE_TEST

assert "PORTICO_APP_PATH is required" in INSTALLED_SMOKE_TEST
assert "CFBundleExecutable" in INSTALLED_SMOKE_TEST
assert "CFBundleDisplayName" in INSTALLED_SMOKE_TEST
assert "CFBundleIdentifier" in INSTALLED_SMOKE_TEST
assert "PorticoSupportDirectory" in INSTALLED_SMOKE_TEST
assert "PorticoLaunchAtLoginAvailable" in INSTALLED_SMOKE_TEST
assert '"Portico"' in INSTALLED_SMOKE_TEST
assert '"dev.chrisbanes.Portico"' in INSTALLED_SMOKE_TEST
assert '"YES"' in INSTALLED_SMOKE_TEST
assert "LABEL=dev.chrisbanes.Portico.Service\n" in INSTALLED_SMOKE_TEST
assert '"$service_file" -ef "$service"' in INSTALLED_SMOKE_TEST
assert 'cli="$app/Contents/Helpers/portico"' in INSTALLED_SMOKE_TEST
assert '[[ -x "$cli" ]]' in INSTALLED_SMOKE_TEST
assert '"$cli" list' in INSTALLED_SMOKE_TEST
assert '[[ "$(service_pid)" == "$pid" ]]' in INSTALLED_SMOKE_TEST
assert 'launchctl bootout "$job"' in INSTALLED_SMOKE_TEST
assert "sleep 3.5" in INSTALLED_SMOKE_TEST
assert 'kill "$app_pid"' in INSTALLED_SMOKE_TEST
assert "xcodebuild" not in INSTALLED_SMOKE_TEST
assert "CFFIXED_USER_HOME" not in INSTALLED_SMOKE_TEST
assert "PORTICO_SMOKE_" not in INSTALLED_SMOKE_TEST
assert "*.app" not in INSTALLED_SMOKE_TEST
assert "osascript" not in INSTALLED_SMOKE_TEST
assert "-configuration Debug" in (ROOT / "README.md").read_text(encoding="utf-8")
assert "Portico Dev.app" in (ROOT / "README.md").read_text(encoding="utf-8")
assert "Usage: $0 <version> <architecture> <dmg-path>" in ARTIFACT_VERIFIER
assert '[[ "$architectures" == "$architecture" ]]' in ARTIFACT_VERIFIER
assert 'cli_path="$app_path/Contents/Helpers/portico"' in ARTIFACT_VERIFIER
assert '[[ -x "$cli_path" ]]' in ARTIFACT_VERIFIER
assert 'for binary in "$app_executable" "$service_path" "$cli_path"; do' in ARTIFACT_VERIFIER
assert "Identifier=dev.chrisbanes.Portico.CLI" in ARTIFACT_VERIFIER
assert 'ARCHS="$architecture"' in HELPER_VERIFIER
assert '[[ "$architectures" == "$architecture" ]]' in HELPER_VERIFIER

subprocess.run(["ruby", str(ROOT / "Scripts" / "test-homebrew-tap.rb")], check=True)

print("Portico release contract passed")
