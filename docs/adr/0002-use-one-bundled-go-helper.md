# Run tsnet in one bundled Go helper

**Status:** superseded by [ADR 0009](0009-local-go-management-service.md). Since
#105 the app starts no child process: one Go service, registered as a
LaunchAgent, owns both configuration and runtime state.

The native Swift app launches and supervises one signed bundled Go helper as a
same-user child process. It contains all active Portal servers and communicates
with Swift through versioned JSON Lines over standard input and output. It is
not a privileged helper. Swift owns product configuration while the helper owns
runtime state and opaque tsnet identity files; this avoids a Go-to-C ABI and
the lifecycle and signing overhead of one process per Portal.
