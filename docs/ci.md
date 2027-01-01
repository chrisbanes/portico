# Which CI jobs a pull request runs

macOS runners are slow to get, so a pull request runs a macOS job only when its
changes can affect it. `Scripts/select-ci.py` decides from the changed paths,
and `Scripts/test-select-ci.py` checks the rules. Pushes to `main` and manual
runs run every job, so a break the rules missed shows there.

Ubuntu `Go`, service lifecycle, and Linux package (`amd64` and `arm64`) always
run. The required checks `Swift` and `Go` report on every pull request: they
pass when their macOS work is correctly skipped, and fail when a needed job or
change detection fails or is cancelled.

The jobs a change selects are the union over its paths. A path takes the first
row it matches:

| Changed path | macOS jobs |
| --- | --- |
| `.github/workflows/**`, `Scripts/select-ci.py`, `Scripts/test-select-ci.py` | all |
| `docs/**`, `website/**`, `Brand/**`, root `*.md`, `LICENSE`, `Scripts/test-release.py`, `Scripts/test-homebrew-tap.rb`, `Scripts/verify-website.py`, `Scripts/test-ui-in-vm.sh`, `Scripts/package-linux.sh`, `Scripts/test-linux-package.sh` | none |
| `helper/cmd/portico/**/*_test.go`, `helper/packaging/linux/**`, `helper/**/*_linux.go`, `*_other.go` and their tests | none |
| `Portico/**`, `PorticoLauncher/**`, `project.yml`, `fastlane/**`, `Gemfile`, `Gemfile.lock`, `Scripts/generate-xcode-project.sh`, `Scripts/verify-xcode-project-generation.sh`, `Scripts/build-helper.sh` | Swift, Service registration |
| `helper/cmd/portico/**` | Swift (smoke only), Service registration |
| `PorticoTests/**`, `PorticoUITests/**`, `Scripts/smoke-test-local-app.sh`, `Scripts/release-check.sh`, `Scripts/test-release-check.sh`, `.gitignore` | Swift |
| `Scripts/test-service-lifecycle.sh` | Service lifecycle |
| `Scripts/verify-legacy-guard.sh`, `Scripts/test-legacy-exclusion-in-vm.sh`, `Scripts/legacy-guard-probe/**` | Legacy guard, Legacy exclusion, Go |
| other `helper/**/*_test.go` | Go |
| other `helper/cmd/**` and `helper/internal/**`, `helper/go.mod`, `helper/go.sum` | Swift (smoke only), Service registration, Go, Service lifecycle |
| other `helper/**` | Swift, Service registration, Go, Service lifecycle |
| any other path | all |

**Swift (smoke only)** runs the Swift job with just
`Scripts/smoke-test-local-app.sh`, which builds the app and runs it against a
real service. The unit and UI suites use fakes, so a Go source change cannot
affect them. The job also skips the project generation and release check steps.
A path that selects the whole job wins.

The legacy-writer guard and the storage it protects additionally select Legacy
guard and Legacy exclusion (their `_test.go` files select only Legacy guard):

- `helper/internal/installation/**`
- `helper/internal/servicehost/**`
- `helper/internal/service/{guard,store,migrate,lock,legacy,recovery}*`
- `helper/cmd/portico-service/main.go` and `runtime_fake.go`
- `helper/packaging/macos/dev.chrisbanes.Portico.ServiceTest.plist`

When a CI job starts to read a new file, check that its path selects that job.
