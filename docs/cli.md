# `portico` command line client

`portico` creates, signs in and manages Portals through the running
[`portico-service`](service-lifecycle.md).

## Getting `portico`

- **Homebrew (macOS, Apple Silicon):** `brew install --cask chrisbanes/tap/portico`
  installs `Portico.app` and links `portico` onto your `PATH`.
- **Direct download (macOS, Apple Silicon):** the release DMG bundles `portico`
  inside the app at `/Applications/Portico.app/Contents/Helpers/portico`. Run it
  by full path or symlink it onto your `PATH`, for example:

  ```shell
  ln -s /Applications/Portico.app/Contents/Helpers/portico /usr/local/bin/portico
  ```

- **Linux (`amd64` and `arm64`):** download the `.tar.gz` archive and `.sha256`
  checksum from GitHub Releases and install `portico`, `portico-service`, and
  the `systemd --user` unit by hand; see [Portico on Linux](linux.md).
- **From source:** building the Xcode app embeds `Contents/Helpers/portico`, or
  build the binary directly:

  ```shell
  cd helper && go build ./cmd/portico
  ```

`portico` is a client of `portico-service`; on macOS, open `Portico.app` once to
register and start the background service, and on Linux enable the
`systemd --user` unit as described in [Portico on Linux](linux.md).

## Access and security

`portico` connects to `portico-service` over a private Unix domain socket
(`portico/management.sock`, mode `0600` in a `0700` directory) in the user's
Darwin temporary directory (`_CS_DARWIN_USER_TEMP_DIR`, not `TMPDIR`) on macOS,
or `$XDG_RUNTIME_DIR` on Linux. Both client and service refuse to run as root
and verify that the peer's kernel-reported UID matches their own effective UID
(`getpeereid` on macOS) before exchanging any frames.

Because access is same-user, any process running as your user can control your
Portals through `portico` or the management socket, while other local users and
root are rejected.

## Commands

| Command | Does |
| --- | --- |
| `list` | Lists Portals |
| `status <portal>` | Shows one Portal |
| `url <portal>` | Prints only the Portal URL; warns on stderr if it is last known |
| `diagnostics [<portal>]` | Prints the service's diagnostics report |
| `start <portal>`, `stop <portal>` | Sets whether the Portal should run |
| `edit <portal> <port \| http(s)://host:port>` | Changes the destination; a bare port is a Local App |
| `remove <portal>` | Removes the Portal, or retries a removal that failed |
| `make-public <portal>` | Serves the Local App on [the internet](#public-access) too |
| `make-private <portal>` | Serves it only inside your tailnet again |
| `retry-public <portal>` | Tries again after a public Portal was blocked |
| `logging [enabled\|disabled]` | Shows or sets the [logging choice](#logging-choice) |
| `discover` | Lists Local Apps: port, process and suggested name |
| `create <name> <port \| http(s)://host:port>` | Creates a private Portal; a bare port is a Local App |
| `login <portal>` | [Signs the Portal in](#signing-in) to Tailscale |

`<portal>` is a UUID, or a Portal Name that only one Portal has.

`remove` deletes only local state. The Tailscale device may remain in your
tailnet and must be removed manually in your Tailscale admin console if you no
longer want it. `remove` asks you to type `yes`; without a terminal, or with
`--json`, pass `--yes`.

## Public access

`make-public` serves a Local App Portal on the internet through
[Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel), at the
same URL, while your tailnet keeps using it. **Anyone who has the URL can use
the Portal.** Your tailnet policy does not protect public traffic, so the Local
App needs its own security. The command always says so, then asks you to type
`yes`; without a terminal, or with `--json`, pass `--yes`. A Remote App cannot
be public.

`status` shows the saved mode as `Public access` and the listener as
`Public status`:

| Status | Meaning |
| --- | --- |
| `off` | The Portal is private or stopped |
| `publishing` | It is saved as public; there is no outcome yet |
| `enabled` | The public listener is set up. This does not prove that the internet can reach it: public DNS for a new name can take a while |
| `blocked` | It is saved as public, but only your tailnet can use it |

If it is `blocked`, a tailnet administrator must allow Funnel for the device and
turn on MagicDNS and HTTPS certificates; Portico does not administer any of
them. Then run `retry-public`. Portico does not retry by itself, except when the
Portal or the service starts again. A public Portal stays public across `stop`,
`start` and restarts until you run `make-private`.

## Logging choice

One setting for all Portals: whether Tailscale's standard
[operational support logging](https://tailscale.com/docs/features/logging) is
on, so their logs are sent to Tailscale. Changing it restarts active Portals.
It is `undecided` until you set it, and nothing chooses it for you; `create`
fails with `loggingChoiceRequired` until then.

## Creating a Portal

```shell
portico logging disabled      # or enabled, once
portico discover
portico create web 3000       # prints the new Portal ID
portico login web --wait
```

The service validates the name and destination. `create` returns once the
Portal is saved; sign it in with `login`, or pass `--wait` to do both.

Where automatic discovery is not available, `discover` says so and `create`
with an explicit port still works.

If `create` ends uncertain, check `portico list` before running it again: a
second `create` makes a second Portal.

## Signing in

`login` waits until the Portal can sign in, asks the service for a Tailscale
sign-in URL, prints it and opens it. Without `--wait` it exits once the URL is
shown, or at once if the Portal is already online. With `--wait`, and in
`create --wait`, it continues until the Portal is online.

The URL is shown only by the run that asked for it, and is not saved or logged.
Run `login` again for a new one; that ends the earlier run's sign-in.

| Run | URL goes to |
| --- | --- |
| `login` | stdout |
| `login --json` | the `authenticationURL` field |
| with `--wait`, with or without `--json` | stderr |

The browser is opened with `open` on macOS, or `xdg-open` on Linux when
`DISPLAY` or `WAYLAND_DISPLAY` is set, and only for an `https` URL. It is not
opened in an SSH session (`SSH_CONNECTION` set) or with `--no-browser`.

## Flags

- `--json` prints one JSON document.
- `--wait` (`start`, `stop`, `edit`, `remove`, `make-public`, `make-private`,
  `retry-public`, `create`, `login`) waits after the change is accepted. See [Waiting](#waiting).
- `--no-browser` (`login`, `create --wait`) only prints the sign-in URL.
- `--variant production|dev|test` selects the service; `production` is the
  default. `test` also needs `--runtime-dir` with an absolute path.

Without `--wait`, success means only that the service saved the change.

## Waiting

| Command | Done when | Stops unsatisfied with `reason` |
| --- | --- | --- |
| `start` | the Portal is online | `startFailed`, `error`, `awaitingApproval`, `authenticating`, `superseded`, `portalRemoved`, `pendingRemoval`, `pendingTailnetRejection`, `unavailable`, `loggingChoiceRequired` |
| `stop` | it is set to stopped and reports no connection, or a stopped one | `closeFailed`, `superseded`, `portalRemoved`, `pendingRemoval`, `pendingTailnetRejection`, `unavailable`, `loggingChoiceRequired` |
| `edit` | the new destination is saved | `superseded`, `portalRemoved` |
| `remove` | the Portal is gone | `removalFailed`, `unavailable`, `loggingChoiceRequired` |
| `make-public`, `retry-public` | the public status is `enabled` | `blocked`, `stopped`, `startFailed`, `error`, `awaitingApproval`, `authenticating`, `superseded`, `portalRemoved`, `pendingRemoval`, `pendingTailnetRejection`, `unavailable`, `loggingChoiceRequired` |
| `make-private` | the public status is `off`, or there is no connection | `closeFailed`, `superseded`, `portalRemoved`, `pendingRemoval`, `pendingTailnetRejection`, `unavailable`, `loggingChoiceRequired` |
| `create`, `login` | the Portal is online | `pendingTailnetRejection`, `pendingRemoval`, `portalRemoved`, `superseded`, `loginFailed`, `awaitingApproval`, `error`, `startFailed`, `unavailable`, `loggingChoiceRequired` |

`superseded` means the setting was changed again before the wait ended. For
`create` and `login` it means the Portal was stopped, or its sign-in was ended,
for example by another `login`. If the service refuses the sign-in request, the
reason is its error code. `login` without `--wait` stops with the same reasons
if it cannot show a URL.
`unavailable` is the service's runtime. Any wait also stops with `disconnected`
if the service connection is lost. These exit 7. Ctrl-C stops waiting with
reason `detached` and exit 130; the accepted change stays. There is no timeout.

`edit --wait` confirms only the saved destination, not that the Portal serves
it. `stop --wait` can finish before the runtime has closed the node: a Portal
that has not reported a status yet has no connection, so a later `closeFailed`
is missed.

## JSON

Every document has `version` (1) and `command`, plus what applies of
`portals`, `portal`, `url`, `report`, `logging`, `candidates`,
`authenticationURL`, `receipt`, `wait` (`satisfied`, `reason`) and `error` (`code`, `field`, `portalID`, `retryable`,
`requestID`). Portal objects are the service's snapshot records. Errors are
also printed to stdout.

For `create`, `receipt.portalID` is the new Portal. For `login`, `receipt` is
the sign-in request's, absent if none was made; `wait` is absent when a `login`
without `--wait` delivered a URL.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | The service refused or could not do it |
| 2 | Usage |
| 3 | No such Portal, or the name is ambiguous |
| 4 | The service is unreachable or incompatible |
| 5 | Removal or public access not confirmed |
| 6 | The outcome is uncertain: check the Portal before running it again |
| 7 | Accepted, but `--wait` could not see it done |
| 130 | Interrupted |

If a reply is lost, `portico` asks the service what happened to that request
and resends it, unchanged, only if the service never accepted it. It keeps no
record after it exits.

A `persistenceUnavailable` error from a change does not prove it was lost: it
may have been saved, so check the Portal before assuming it failed. Interrupting
while the outcome is uncertain exits 130, and the JSON error code is still
`uncertain`.

## Upgrading and uninstalling (macOS)

- **`brew uninstall --cask portico`** quits `Portico.app`, removes the `portico`
  symlink, and boots out `dev.chrisbanes.Portico.Service`.
- **`brew upgrade --cask portico`** also runs the cask's `uninstall` stanza,
  which stops `dev.chrisbanes.Portico.Service` and quits `Portico.app`
  (Homebrew reopens `Portico.app` only if it was running). Open Portico
  afterwards; if your Portals are still offline, log in again.
- **Direct download:** turn off **Background Service** in Portico's Settings (or
  run `launchctl bootout gui/$(id -u)/dev.chrisbanes.Portico.Service`), quit
  Portico, and remove `Portico.app` along with any `portico` symlink you created.
- **Deleting local state and tailnet devices:** uninstalling leaves
  `~/Library/Application Support/Portico` on disk and leaves existing Tailscale
  devices in your tailnet for manual cleanup. Because `portico-service` sets the
  user immutable flag (`uchg`) on its legacy-writer guard files, deleting that
  folder fails with `Operation not permitted` until you clear the flag first:

  ```shell
  chflags -R nouchg ~/Library/Application\ Support/Portico
  rm -rf ~/Library/Application\ Support/Portico
  ```
