# Require exact helper protocol versions

**Status:** historical. Since #105 no shipped app uses the helper protocol; it
still describes v0.0.1 and v0.0.2. The app and service use management v1 from
the [service contract](../local-service-contract.md).

The macOS app and bundled helper support only exact-matching protocol versions.
Full desired-set reconciliation introduces protocol version 2 because it
replaces imperative lifecycle commands and a new app must not pass a version-1
handshake with a helper that cannot fulfil that contract; version 2 has no
version-1 command fallback. Guarded Portal removal introduces protocol version
3 because `removePortal` is a new required command; version 3 retains the
version-2 reconciliation contract and accepts neither version 1 nor version 2
peers. Compatible optional fields may evolve within a
version only when older peers remain correct, while any new required command,
field, outcome, or semantic change bumps the version and ships in the same app
bundle as its helper.

Remote App support introduces protocol version 4 because full reconciliation
now requires the tagged `destination` field: `PortalDestination` in Swift and
`portal.Destination` in Go. This replaces the version-3 Local App port shape.
A version-4 app and helper must exact-match, and reject version-1, version-2,
and version-3 peers.

Bounded Local App discovery introduces protocol version 5. The helper gives
discovery a four-second budget, including time waiting for an earlier discovery
to finish, and cancels probing with `discoveryFailure` when it expires. The app allows five
seconds for that request before treating the generation as unresponsive. An
older helper does not provide this timing contract, so a version-5 app and
helper reject version-4 and earlier peers during the exact-version handshake.
The version-4 destination shape and commands are retained.

Bounded shutdown cancellation introduces protocol version 6. Cancellation of
active and staged work, and the shared close deadline, are semantic lifecycle
contracts that a version-5 helper cannot certify. A version-6 app and helper
therefore exact-match and reject version-5 and earlier peers. Version 6 retains
the version-5 JSONL command names, payloads, fields, results, and errors.

Public Access mode and listener status introduce protocol version 7. Every
reconciliation entry now requires a closed `publicAccess` mode, and every
Portal status event requires a closed `publicAccessStatus` fact. A version-7
app and helper exact-match and reject version-6 and earlier peers. The helper
still runs only its private listener in version 7 and reports `off`; public
listener lifecycle belongs to the later Funnel work.

Persistence record version 4 introduced Remote App records and is now
historical; version 5 (`InstallationRecord.currentVersion` and
`installation-v5.json`) adds the current Public Access mode. Persistence and
helper-protocol versions have independent migration and compatibility rules
even when a feature changes both.
