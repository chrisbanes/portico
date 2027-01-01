# Portico

> Your local apps, through a private door.

Portico is a native macOS menu-bar app for giving web services reachable from
your Mac stable HTTPS addresses on a [Tailscale](https://tailscale.com/) tailnet.
Portals are private by default.

It creates an independent **Portal** for each service. A Portal keeps its own
Tailscale identity and URL, so you can share a durable private address without
routing it through your Mac's existing Tailscale node. Nothing is on the public
internet unless you turn on [Public Access](#public-access) for a Local App
Portal.

![Portico private doorway](website/assets/og.png)

## What the app provides

- Stable HTTPS URLs for services running on the Mac, such as
  `http://127.0.0.1:8787` becoming `https://hermes.<tailnet>.ts.net`.
- Multiple independent Portals, each with an immutable Portal Name and a
  Tailscale-assigned identity.
- Local App destinations on the Mac and Remote App destinations reachable over
  the Mac's normal network.
- Browser authentication for each Portal, without asking you to manage auth
  keys.
- Opt-in Public Access for a Local App Portal through Tailscale Funnel, off by
  default.
- A menu-bar control and focused management window for daily work.
- Clear, separate state for the desired state, Tailscale connection, and
  destination reachability.
- Start, stop, repoint, copy, open, diagnose, and remove controls for each
  Portal.

## See it in action

The management window keeps the important facts together: the Portal's
identity, assigned name, connection state, destination reachability, and
private URL.

![Portico Portal detail showing identity, state, and URL](website/assets/portal-detail.png)

Creating a Portal starts with a detected Local App or an explicitly configured
Local App or Remote App destination.

![Portico Add Portal sheet](website/assets/add-portal.png)

The screenshots use example data from the native UI test fixture; they do not
represent a released build or a live tailnet.

The menu-bar popover is the everyday control surface: check Portal state,
open a private URL, or jump to settings, diagnostics, and the full management
window without leaving the menu bar.

![Portico menu-bar popover](website/assets/menu-bar.png)

## How it works

1. **Choose a destination.** Select a detected Local App or enter a Local App
   or Remote App destination.
2. **Create a Portal.** Choose a durable Portal Name and complete browser
   authentication for its independent Tailscale node.
3. **Use the private URL.** Copy or open the Portal URL from the menu bar or
   management window wherever your tailnet can reach it.

Your Tailscale tailnet policy governs access to a private Portal. Portico
provides the doorway; it does not add a second application-level authorization
layer.

### Public Access

Public Access serves a Local App Portal on the internet through
[Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel), at the
same Portal URL, while your tailnet keeps using it. It is off by default. Turn it
on per Portal with **Make Public…** on the Portal's page, or with
[`portico make-public`](docs/cli.md#public-access).

**Anyone who has the URL can use a public Portal.** Your tailnet policy does not
protect public traffic, so the Local App needs its own security. A Remote App
cannot be public.

A tailnet administrator must allow Funnel for the Portal device and turn on
MagicDNS and HTTPS certificates. Portico does not administer any of them. Until
they do, the Portal stays private and reports **Blocked**; choose **Retry Public
Access** once it is set up. **Make Private** removes public access; **Stop**
takes the whole Portal offline.

The public status is Off, Publishing, Enabled or Blocked. Enabled means the
public listener is set up, not that the internet can reach it: public DNS for a
new name can take a while.

Public Access is not in a release yet; v0.0.2 does not have it.

### The background service

Your Portals run in `portico-service`, a per-user background service bundled
with the app. The app registers it with macOS, which starts it when you log in
and restarts it after a failure. The app and the
[`portico` command line client](docs/cli.md) are only its clients:

- Quitting Portico does not stop your Portals. Logging out or shutting down
  does.
- macOS may ask you to approve the service in Login Items first. The app shows
  this, with a button that opens those settings.
- **Turn Off…** under **Background Service** in Settings stops the service and
  takes every Portal offline until you turn it on again.
- **Launch at Login** is separate and only opens the app.

Releases up to v0.0.2 predate the service: their Portals stop when you quit the
app. Once the service has taken over their data, those versions can no longer
use it, and there is no automatic downgrade. [Service
lifecycle](docs/service-lifecycle.md) covers the takeover, updates, recovery and
uninstalling.

## Current status

Portico is in active development. The repository is the source of truth for
the current app and service behaviour. For current product terminology
and direction, see the [domain language](CONTEXT.md), [roadmap](docs/roadmap.md),
[architectural decisions](docs/adr/), and [ADR 0007: Route destination
connections through the Mac](docs/adr/0007-route-destination-connections-through-the-mac.md).
The [Phase 1 MVP baseline](docs/portico-mvp-spec.md) records the historical
Local App scope.

You will need:

- A Mac running macOS 14 or later.
- A Tailscale tailnet with MagicDNS and HTTPS certificates enabled.
- A web service reachable from the Mac.
- For Public Access only, Funnel permission for the Portal device.

A tailnet administrator controls MagicDNS, HTTPS certificates and Funnel
permission; Portico does not administer them.

Portico is a selected working name and has not yet been legally cleared.

## Install with Homebrew

Install Portico on Apple Silicon Macs running macOS 14 or later with:

```shell
brew install --cask chrisbanes/tap/portico
```

This installs `Portico.app` and links the [`portico` command line client](docs/cli.md)
onto your `PATH`. If you install from the GitHub release DMG directly, the CLI is
bundled at `/Applications/Portico.app/Contents/Helpers/portico` and can be run
there or symlinked onto your `PATH`.

`portico` talks to `portico-service` over a private same-user Unix socket: any
process running as your macOS user can control your Portals, while other users
and root are refused. Before creating your first Portal from the CLI, set your
Tailscale operational support logging preference (`portico logging enabled` or
`portico logging disabled`). `portico login <portal>` (or `portico create … --wait`)
prints and opens the Tailscale sign-in URL in your browser. Removing a Portal
deletes only local state; delete the Tailscale device manually in your tailnet
admin console if you no longer want it. See [the `portico` CLI guide](docs/cli.md)
for commands, flags, and exit codes.

### Upgrading and uninstalling

- `brew uninstall --cask portico` quits `Portico.app`, removes the `portico`
  symlink, and boots out `dev.chrisbanes.Portico.Service`.
- `brew upgrade --cask portico` also runs the cask's uninstall step, which
  stops `dev.chrisbanes.Portico.Service` and quits `Portico.app` (Homebrew
  reopens `Portico.app` only if it was running). Open Portico afterwards; if
  your Portals are still offline, log in again.
- For a direct-download uninstall, turn off **Background Service** in Settings
  (or run `launchctl bootout gui/$(id -u)/dev.chrisbanes.Portico.Service`), quit
  Portico, and remove `Portico.app` and any `portico` symlink you created.
- Uninstalling leaves local state in `~/Library/Application Support/Portico` and
  leaves existing Tailscale devices in your tailnet for manual cleanup. Because
  the service sets the user immutable flag (`uchg`) on its legacy-writer guard
  files, clear that flag before deleting the state directory:

  ```shell
  chflags -R nouchg ~/Library/Application\ Support/Portico
  rm -rf ~/Library/Application\ Support/Portico
  ```

## Linux

Linux `amd64` and `arm64` `.tar.gz` downloads include `portico-service`, the
`portico` CLI, and a `systemd --user` unit for per-user installation under
`~/.local/bin`. See [Portico on Linux](docs/linux.md) for download
verification, install, upgrade, removal, permissions, and session-only
lifetime details.

## Build from source

Prerequisites:

- Xcode 26.3 selected with `xcode-select`
- Go 1.26.5
- XcodeGen (`brew install xcodegen`)

Generate the local Xcode project, build, and launch:

```shell
./Scripts/generate-xcode-project.sh
xcodebuild \
  -project Portico.xcodeproj \
  -scheme Portico \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/xcode \
  build
open ".build/xcode/Build/Products/Debug/Portico Dev.app"
```

Opening Portico Dev registers its own background service, which keeps running
after you quit. It has separate state from the production app and no Launch at
Login. After a rebuild, launching Portico Dev detects the updated bundled
service and restarts it automatically, leaving your Portals untouched (unless
the background service is turned off).

Run the Swift unit tests and the Go tests:

```shell
xcodebuild \
  -project Portico.xcodeproj \
  -scheme Portico \
  -destination 'platform=macOS' \
  -derivedDataPath .build/xcode \
  test
(cd helper && go test ./...)
```

Leave the native UI tests to CI; you don't need a VM image to verify a change. Do
not run them on your own Mac, where they close a running Portico Dev and take
over the keyboard and mouse. CI runs them with `bundle exec fastlane mac test`,
together with the unit tests and the local app smoke test, so do not use that
lane on a Mac you are working on either. That happens on every push to `main`,
and on a pull request only when its changed paths select the whole Swift job
([CI job selection](docs/ci.md)). CI uses macOS 26 only, not macOS 14 or 27, and the UI
tests run against a fake service boundary.

For the generated-project check, the local app smoke test, and the service
lifecycle check, see the scripts in [`Scripts/`](Scripts/). [CI job
selection](docs/ci.md) says which jobs a pull request runs.

The [`portico` command line client](docs/cli.md) creates, signs in and manages
Portals through `portico-service`. It is bundled at `Contents/Helpers/portico`
inside the built app, and can also be built directly with
`cd helper && go build ./cmd/portico`.

## Releases

Each release has one macOS 14+ DMG, `Portico-<version>-arm64.dmg`, for Apple
Silicon Macs, and Linux `amd64` and `arm64` `.tar.gz` archives with `.sha256`
checksums ([Portico on Linux](docs/linux.md)). The DMG contains an arm64 app with the embedded `portico-service`,
`portico` CLI, and service LaunchAgent, signed, notarized, and stapled. Releases
up to v0.0.2 contain the older helper instead, and registering the service from
a Developer ID build is untested. Intel Macs are not supported from 0.0.3 onward
([ADR 0008](docs/adr/0008-ship-arm64-only-releases.md)). The Homebrew cask
installs the DMG on Apple Silicon only, links `portico` onto `PATH`, and stops
the app and background service on uninstall or upgrade; Portico does not check
for, download, or install updates itself.

The **Publish release** workflow is the only publishing path. It runs the
Fastlane `mac release` lane and must be dispatched from `main` manually with a
`0.x.y` version. It always releases `main`'s current commit. Before it creates a
public GitHub Release or changes the tap, the workflow runs the Swift and Go
suites, builds, signs, notarizes, staples, mounts, and verifies the DMG. It
then verifies the uploaded draft assets and audits the generated cask before
publishing the normal GitHub Release. It clean-installs the cask before
committing its version, architecture-specific URL, and SHA-256 value to
`chrisbanes/homebrew-tap`; a retry for the same version and `main` commit
resumes a release whose asset or tap update did not complete.

Keep these repository secrets outside the repository. The `public-release`
environment still protects the manual publishing job:

- `APPLE_SIGNING_CERTIFICATE_BASE64`
- `APPLE_SIGNING_CERTIFICATE_PASSWORD`
- `APPLE_NOTARY_KEY_BASE64`
- `APPLE_NOTARY_KEY_ID`
- `APPLE_NOTARY_ISSUER_ID`
- `HOMEBREW_TAP_TOKEN` — an expiring fine-grained token with Contents write
  access only to `chrisbanes/homebrew-tap`

The Fastlane `mac build` lane can create the same credentialed release material
locally without publishing it:

```shell
bundle install
APPLE_NOTARY_KEY_BASE64="$(base64 < /path/to/AuthKey_….p8)" \
APPLE_NOTARY_KEY_ID=… \
APPLE_NOTARY_ISSUER_ID=… \
bundle exec fastlane mac build version:0.1.0
```

Keep the Developer ID certificate and App Store Connect team API key outside
the repository. Before configuring credentials, the arm64
service build can be verified locally with:

```shell
./Scripts/verify-helper-architectures.sh
```

## Learn more

- [Release checklist](docs/release-checklist.md)
- [Domain language](CONTEXT.md)
- [Phase 1 MVP baseline](docs/portico-mvp-spec.md)
- [Architectural decisions](docs/adr/)
- [Preliminary naming check](docs/naming.md)
- [Roadmap](docs/roadmap.md)
- [Marketing site](website/)

## Local service design

The app and the command line client manage Portals through the Go service. Its
design and tests are described in the
[management contract](docs/local-service-contract.md),
[service lifecycle](docs/service-lifecycle.md),
[native UI coverage migration](docs/ui-coverage-migration.md), and
[architecture decision](docs/adr/0009-local-go-management-service.md).
