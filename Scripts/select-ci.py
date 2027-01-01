#!/usr/bin/env python3

"""Picks the CI jobs a change can affect. The rules are explained in docs/ci.md.

Reads changed paths on stdin (--all selects everything) and prints GitHub
outputs: booleans, and the runners for the Go and service lifecycle matrices.
"""

import json
import re
import sys

EVERYTHING = {"swift", "guard", "exclusion", "registration", "go", "lifecycle"}

# First match wins. "go" and "lifecycle" mean their macOS legs. "swift" is the
# whole Swift job; "smoke" is that job running only the real-service smoke test.
RULES = (
    (r"\.github/workflows/.*|Scripts/(test-)?select-ci\.py", EVERYTHING),
    # No macOS job: Linux covers it, or no CI job reads it.
    (
        r"(docs|website|Brand)/.*|[^/]*\.md|LICENSE"
        r"|Scripts/(test-release\.py|test-homebrew-tap\.rb|verify-website\.py|test-ui-in-vm\.sh|package-linux\.sh|test-linux-package\.sh)"
        r"|helper/cmd/portico/.*_test\.go|helper/packaging/linux/.*"
        r"|helper/.*_(linux|other)(_test)?\.go",
        set(),
    ),
    (
        r"(Portico|PorticoLauncher|fastlane)/.*|project\.yml|Gemfile(\.lock)?"
        r"|Scripts/(generate-xcode-project|verify-xcode-project-generation|build-helper)\.sh",
        {"swift", "registration"},
    ),
    # The Swift suites use fakes, so only the smoke test sees a Go source change.
    (r"helper/cmd/portico/.*", {"smoke", "registration"}),
    # The project generation check requires .gitignore to cover the project.
    (
        r"(PorticoTests|PorticoUITests)/.*|Scripts/(smoke-test-local-app|release-check|test-release-check)\.sh"
        r"|\.gitignore",
        {"swift"},
    ),
    (r"Scripts/test-service-lifecycle\.sh", {"lifecycle"}),
    (
        r"Scripts/(verify-legacy-guard\.sh|test-legacy-exclusion-in-vm\.sh|legacy-guard-probe/.*)",
        {"guard", "exclusion", "go"},
    ),
    (r"helper/.*_test\.go", {"go"}),
    (r"helper/((cmd|internal)/.*|go\.(mod|sum))", {"smoke", "registration", "go", "lifecycle"}),
    (r"helper/.*", {"swift", "registration", "go", "lifecycle"}),
)

# The legacy-writer guard, its wiring and the storage it protects.
GUARDED = (
    r"helper/internal/(installation|servicehost)/.*"
    r"|helper/internal/service/(guard|store|migrate|lock|legacy|recovery)[^/]*"
    r"|helper/cmd/portico-service/(main|runtime_fake)\.go"
    r"|helper/packaging/macos/dev\.chrisbanes\.Portico\.ServiceTest\.plist"
)


def jobs(path):
    for pattern, selected in RULES:
        if re.fullmatch(pattern, path):
            break
    else:
        return EVERYTHING
    if selected and re.fullmatch(GUARDED, path):
        # Tests are not part of what the released apps run against.
        return selected | ({"guard"} if path.endswith("_test.go") else {"guard", "exclusion"})
    return selected


def outputs(paths):
    selected = set().union(*map(jobs, paths))
    result = {name: json.dumps(name in selected) for name in ("guard", "exclusion", "registration")}
    # "swift" runs the Swift job; "suites" runs all of it, not just the smoke test.
    result["swift"] = json.dumps(bool(selected & {"swift", "smoke"}))
    result["suites"] = json.dumps("swift" in selected)
    for name in ("go", "lifecycle"):
        result[name] = json.dumps(["ubuntu-24.04"] + (["macos-26"] if name in selected else []))
    return result


if __name__ == "__main__":
    # An unrecognised path selects everything, so it stands for --all.
    paths = ["--all"] if sys.argv[1:] == ["--all"] else sys.stdin.read().splitlines()
    for key, value in outputs(paths).items():
        print(f"{key}={value}")
