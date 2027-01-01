## Agent skills

### Issue tracker

Issues are tracked in GitHub Issues for this repository. See
`docs/agents/issue-tracker.md`.

### Triage labels

Use the five canonical triage labels without translation. See
`docs/agents/triage-labels.md`.

### GitHub Project

Orchestration facts and the Project binding are in
`docs/agents/orchestrate.md`.

### UI tests

Leave native UI tests to CI: the Swift job in `.github/workflows/ci.yml` runs
`PorticoUITests`. Never run them on the host, where they terminate a running
Portico Dev and take over the keyboard and mouse, and don't pull the Tart image
(about 81 GB) to run them in a VM.

CI runs them on every push to `main`, and on a pull request only when its changed
paths select the whole Swift job (see `docs/ci.md`). It uses macOS 26 only, not macOS
14 or 27, and the tests run against a fake service boundary.

### Domain docs

This is a single-context repository with `CONTEXT.md` and `docs/adr/` at the
root. See `docs/agents/domain.md`.
