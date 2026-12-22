# `portico` command line client

`portico` manages Portals that already exist, through the running
[`portico-service`](service-lifecycle.md). It does not create Portals, sign in
to Tailscale or change settings, and it is not packaged yet:

```shell
cd helper && go build ./cmd/portico
```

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

`<portal>` is a UUID, or a Portal Name that only one Portal has.

`remove` deletes only local state. The Tailscale device may remain in your
tailnet. It asks you to type `yes`; without a terminal, or with `--json`, pass
`--yes`.

## Flags

- `--json` prints one JSON document.
- `--wait` (`start`, `stop`, `edit`, `remove`) waits for the runtime to follow.
  Ctrl-C stops waiting; the accepted change stays.
- `--variant production|dev|test` selects the service; `production` is the
  default. `test` also needs `--runtime-dir` with an absolute path.

Without `--wait`, success means only that the service saved the change.

## JSON

Every document has `version` (1) and `command`, plus what applies of
`portals`, `portal`, `url`, `report`, `receipt`, `wait`
(`satisfied`, `reason`) and `error` (`code`, `field`, `portalID`, `retryable`,
`requestID`). Portal objects are the service's snapshot records. Errors are
also printed to stdout.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | The service refused or could not do it |
| 2 | Usage |
| 3 | No such Portal, or the name is ambiguous |
| 4 | The service is unreachable or incompatible |
| 5 | Removal not confirmed |
| 6 | The outcome is uncertain: check the Portal before running it again |
| 7 | Accepted, but `--wait` could not see it done |
| 130 | Interrupted |

If a reply is lost, `portico` asks the service what happened to that request
and resends it, unchanged, only if the service never accepted it. It keeps no
record after it exits.
