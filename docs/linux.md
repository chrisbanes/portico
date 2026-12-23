# Portico on Linux

Portico provides static Linux `amd64` (x86_64) and `arm64` (aarch64) archives
containing the `portico-service` background service, the `portico` command line
client, the `systemd --user` unit (`portico-service.service`), and `LICENSE`.
There are no `.deb` or `.rpm` packages; installation is per-user under your own
account with no root or `sudo` required.

## Requirements

- Linux on `amd64` or `arm64` with a `systemd --user` manager. Hosts without a
  systemd user manager (non-systemd distributions, many containers, and
  sessions without a user bus) are not supported for managed lifecycle; see
  [Service lifecycle](service-lifecycle.md#linux-systemd---user).
- A Tailscale tailnet with MagicDNS and HTTPS certificates enabled.
- A web service reachable from the host.

## Download and verify

Download the archive for your architecture and its `.sha256` checksum from the
[GitHub Releases](https://github.com/chrisbanes/portico/releases) page:

- `portico-<version>-linux-amd64.tar.gz` and `.sha256`
- `portico-<version>-linux-arm64.tar.gz` and `.sha256`

Verify the download before extracting it:

```sh
sha256sum -c portico-<version>-linux-<arch>.tar.gz.sha256
```

## Install

Extract the archive, install the binaries into `~/.local/bin` and the user unit
into `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user`, then reload and start
the service:

```sh
tar -xzf portico-<version>-linux-<arch>.tar.gz
cd portico-<version>-linux-<arch>
mkdir -p ~/.local/bin "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
install -m 0755 portico portico-service ~/.local/bin/
install -m 0644 portico-service.service "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now portico-service
```

Make sure `~/.local/bin` is on your `PATH`. Check that the service is running
and reachable:

```sh
systemctl --user status portico-service
portico list
```

## Creating Portals and signing in

Before creating your first Portal, set your Tailscale operational support
logging preference once:

```sh
portico logging disabled   # or enabled
```

### Automatic discovery is unavailable

Automatic Local App discovery (`portico discover`) is not available on Linux:
`portico discover` reports that discovery is unavailable. Creating Portals with
an explicit local port or remote URL works as usual:

```sh
portico create web 3000
portico create api http://192.168.1.20:8080
```

### Signing in without a desktop

`portico login <portal>` (or `portico create <name> <destination> --wait`)
prints the Tailscale sign-in URL. On a desktop session (`DISPLAY` or
`WAYLAND_DISPLAY` set and not in an SSH session), it also opens the URL with
`xdg-open`.

On a headless host, over SSH (`SSH_CONNECTION` set), or with `--no-browser`,
`portico` does not try to open a browser — it prints the `https://` sign-in URL
so you can open it in a browser on another device:

```sh
portico login web --wait --no-browser
```

See [the `portico` CLI guide](cli.md) for all commands, flags, JSON output, and
exit codes.

## Upgrade

Upgrading stops the service, replaces the binaries and unit file, and starts
the service again. Your existing Portals, their UUIDs, desired states, and
Tailscale identities are preserved.

Download and verify the new archive, extract it, and run:

```sh
tar -xzf portico-<new-version>-linux-<arch>.tar.gz
cd portico-<new-version>-linux-<arch>
systemctl --user stop portico-service
install -m 0755 portico portico-service ~/.local/bin/
install -m 0644 portico-service.service "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/"
systemctl --user daemon-reload
systemctl --user start portico-service
```

Verify with `systemctl --user status portico-service` and `portico list`.

## Remove

Stop and disable the service, remove the binaries and unit file, and reload
systemd:

```sh
systemctl --user disable --now portico-service
rm -f ~/.local/bin/portico ~/.local/bin/portico-service
rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/portico-service.service"
systemctl --user daemon-reload
systemctl --user reset-failed portico-service 2>/dev/null || true
```

Removing the binaries and unit keeps your local state and leaves existing
Tailscale devices in your tailnet for manual cleanup in the Tailscale admin
console. To delete local state as well:

```sh
rm -rf "${XDG_STATE_HOME:-$HOME/.local/state}/portico"
```

## State ownership and permissions

- `portico-service` runs as your logged-in user under `systemd --user` with
  `NoNewPrivileges=yes` and `UMask=0077`. It refuses to run as root.
- State is stored in `${XDG_STATE_HOME:-$HOME/.local/state}/portico` with
  directory mode `0700` and file mode `0600`. The service creates a missing
  state directory as `0700`, tightens an existing user-owned directory that
  others can only read or search, and refuses a symlink, a directory owned by
  another user, or a directory writable by group or others.
- The management socket lives at `$XDG_RUNTIME_DIR/portico/management.sock`
  (directory `0700`, socket `0600`, with no `/tmp` fallback). Both client and
  service verify the peer's kernel-reported UID: any process running as your
  user can control your Portals, while other local users and root are refused.

## Session-only lifetime

`portico-service.service` is wanted by your user's `default.target`, so it
starts when you log in and stops when your last login session ends.

Portico does not enable lingering and does not promise to run before login or
after logout. Running before login or after logout is outside Portico's
supported scope; if you choose to enable lingering yourself
(`loginctl enable-linger "$USER"`), you manage that host setting directly.

For restart limits, failure states, and inspecting logs with
`journalctl --user -u portico-service`, see
[Service lifecycle](service-lifecycle.md#linux-systemd---user).
