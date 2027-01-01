#!/usr/bin/env python3

"""Checks the CI path rules in select-ci.py."""

import subprocess
import sys
from pathlib import Path

SCRIPT = str(Path(__file__).with_name("select-ci.py"))
EVERYTHING = {"swift", "suites", "guard", "exclusion", "registration", "go", "lifecycle"}


def select(*paths, args=()):
    run = subprocess.run(
        [sys.executable, SCRIPT, *args], input="\n".join(paths), capture_output=True, text=True, check=True
    )
    values = dict(line.split("=", 1) for line in run.stdout.splitlines())
    assert set(values) == EVERYTHING, values
    # Ubuntu always runs.
    assert all("ubuntu-24.04" in values[name] for name in ("go", "lifecycle")), values
    return {name for name, value in values.items() if value == "true" or "macos-26" in value}


SMOKE = {"swift", "registration"}
APP = SMOKE | {"suites"}
SHARED = SMOKE | {"go", "lifecycle"}
GUARDED = SHARED | {"guard", "exclusion"}

for paths, expected in (
    (["helper/cmd/portico/main.go"], SMOKE),
    (["helper/cmd/portico/main_test.go"], set()),
    (["README.md", "docs/ci.md", "website/index.html", "LICENSE"], set()),
    (["Scripts/package-linux.sh", "Scripts/test-linux-package.sh", "helper/packaging/linux/portico-service.service"], set()),
    (["Scripts/test-homebrew-tap.rb"], set()),
    (["helper/internal/ipc/endpoint_linux.go", "helper/internal/service/guard_other_test.go"], set()),
    (["Portico/PorticoApp.swift"], APP),
    (["PorticoTests/TestSupport.swift"], {"swift", "suites"}),
    ([".gitignore"], {"swift", "suites"}),
    (["Scripts/release-check.sh"], {"swift", "suites"}),
    (["Scripts/test-release-check.sh"], {"swift", "suites"}),
    (["helper/internal/portal/proxy.go"], SHARED),
    (["helper/internal/portal/proxy_test.go"], {"go"}),
    (["helper/go.mod", "helper/go.sum"], SHARED),
    (["helper/packaging/macos/dev.chrisbanes.Portico.Service.plist"], SHARED | {"suites"}),
    (["helper/internal/portal/proxy.go", "Portico/PorticoApp.swift"], SHARED | {"suites"}),
    (["helper/internal/service/store.go"], GUARDED),
    (["helper/internal/installation/testdata/v3.json"], GUARDED),
    (["helper/cmd/portico-service/main.go"], GUARDED),
    (["helper/internal/service/migrate_test.go"], {"go", "guard"}),
    (["Scripts/legacy-guard-probe/main.swift"], {"guard", "exclusion", "go"}),
    (["Scripts/test-service-lifecycle.sh"], {"lifecycle"}),
    ([".github/workflows/ci.yml"], EVERYTHING),
    (["Scripts/select-ci.py"], EVERYTHING),
    (["something/new"], EVERYTHING),
    # The union over all paths.
    (["docs/ci.md", "Portico/PorticoApp.swift", "Scripts/test-service-lifecycle.sh"], APP | {"lifecycle"}),
    ([], set()),
):
    actual = select(*paths)
    assert actual == expected, (paths, actual)

assert select(args=["--all"]) == EVERYTHING

print("CI selection rules passed")
