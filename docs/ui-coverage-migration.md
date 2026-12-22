# Native UI coverage migration

Design inventory for [#102](https://github.com/chrisbanes/portico/issues/102),
against `6266f94579664ec860151bafc33f9985ca5352e9`.
[Service contract](local-service-contract.md) · [Architecture decision](adr/0009-local-go-management-service.md).

Revisions: on 15 November 2026 [#103's approved decision revision](https://github.com/chrisbanes/portico/issues/103#approved-decision-revision--15-november-2026)
replaced the Enrolment row's fresh-URL requirement with the revised AUTH-1 in the
[service contract](local-service-contract.md#interrupted-enrolment-and-transient-authentication).
The runtime-test note and the blocker line are reworded to match; every other row
and rule is unchanged. The map #102 approved at
[`2509e2e`](https://github.com/chrisbanes/portico/blob/2509e2eca9d27c2513b35c8c55d1bb43227bebbf/docs/ui-coverage-migration.md)
stays as history.

Baseline: **22 XCTest methods** in `PorticoUITests/PorticoUITests.swift`.
Several methods launch multiple scenario variants; 22 is not a count of all
states/assertions, and no execution-time measurement was taken here.
#105 replaced them with the **5 native UI scenarios** below, consolidated from
the baseline methods. The baseline table keeps the old names as history; read
them at `63a15de`. No speed claim is made.

## Layers and evidence rules

- **S**: Go service behaviour with fake runtime/persistence/clock, #103. Domain
  matrices, durable intent and crash recovery belong here.
- **C**: Swift presentation and dispatch through a fake service client, #105.
  These tests observe state/actions/effects; they require no desktop automation.
- **I**: Small real socket and installed-service suite, #104/#105. Kernel peer
  identity, paths, restart/disconnect and ownership cannot be established by S/C.
- **U1–U5**: Retained native UI scenarios, #105/#106, run by the CI `Swift` job
  on GitHub's macOS 26 runner. macOS 27 is untested. Each has a distinct
  OS/SwiftUI integration guarantee.
- **M**: Manual actual-tailnet acceptance, separate from fake tests.

S check names below are committed Go tests in `helper/internal/service`
(`TestImportVersionsOneThroughFive` also runs at the import level in
`helper/internal/installation`); they use a fake runtime, so they are service
evidence, not real-runtime evidence. The real-runtime AUTH-1 check is the
opt-in `TestRealRuntimeAuth1ResumeAcrossDisconnectAndRestart`. C names are
committed methods in `PorticoTests`, and U names in `PorticoUITests`. I names a
committed Go test or script. M is still manual. #106 adds the passing result
pointers. Splitting a compound method is allowed only
when every assertion group remains accounted for. Deleting a method because a
similarly named service test exists is insufficient.

## Complete baseline inventory

| Baseline method | Guarantees and scenario variants | Replacement / retained coverage |
| --- | --- | --- |
| `testFirstRunGuidanceAndLoggingGate` | First-run overview/status/tailnet guidance; create disabled until logging choice; first-auth guidance; empty-state creation; sheet cancel; no add form in compact menu | S `TestLoggingChoiceGatesCreate` commits preference before creation; C `testFirstRunGuidanceAndEntryPoints` checks when the first-Portal invitation shows and that either logging choice allows creation; U1 initial overview and first-Portal guidance, U2 empty-state entry and cancel. That the compact menu has no add form is not tested |
| `testOverviewToolbarOpensTheSameAddPortalSheet` | Toolbar creation opens sheet, valid manual fields enable submit; Escape cancels; reopening clears uncommitted name/port | C `testCreationDraftLifecycle` covers draft reset, and `testRemoteAppCreation` a Remote App; S `TestValidateCreate`; U2 both entry points, Escape/reopen and manual creation |
| `testCorruptInstallationShowsPersistenceFailureWithoutStartingHelper` | Corrupt fixture shows safe persistence failure, no connecting/runtime start or retry, attention routes to overview | S `TestCorruptStateFailsClosed`: `Open` fails closed, so no engine or runtime can start; I `TestStartupFailureIsServedWithTheLockHeld`; C `testPersistenceFailureRouting` checks sanitised state and no retry; U1 representative service failure route |
| `testManagementSidebarOrdersAndSelectsActivePortals` | Overview precedes ordered records; Online/Connecting labels; settings/overview routes, correct selected UUID; creation sheet entry | C `testSidebarOrderingSelectionAndRoutes` checks the order and labels of two UUIDs; selection is view state, so U3 selects each of two Portals; U1 native menu/window/sidebar route and U2 add entry |
| `testManagementSidebarRetainsDurablePortalRecords` | Active, Removing and rejected-cleanup records stay visible and ordered; correct selected detail/warning | S `TestPendingCleanupRetainsRecord`; C `testDurableRecordProjection` for the order, label and warning of all three lifecycle variants; selecting a Removing or rejected record is not tested; no desktop domain matrix |
| `testSelectedPortalDetailShowsFactsAndSafeURLActions` | Online identity/URL/addresses; stale last-known URL copy allowed/open disabled; authenticating shows action/guidance; stale-auth disables it; approval state has no auth/open; terminal failure hides unavailable actions | S `TestSnapshotFactsAndAvailability`; C `testPortalFactsFreshnessAndEffects` for all six variants, safe URL copy/open and no stale auth; M private URL usability/node identity, not proved by this fixture |
| `testSelectedPortalPublicAccessContract` | Public—Off comes from stored mode plus structured status; Remote App edit disabled; Local App port change works | S `TestPublicModeDestinationRestrictions`; C `testPublicAccessProjection` and `testInputsAndPublicAccessLimitEdits`; preserve current private-only listener fact. Future Funnel cases below |
| `testSelectedPortalDetailDailyActionsAndIsolation` | Stop then Space starts same Portal; focus remains on action; second Portal unaffected; edit draft isolated by selection; valid port commit; diagnostics window | S `TestAddressedPortalOnly` and `TestDestinationCommit`; C `testSelectionDraftIsolationAndDiagnosticsDispatch` for addressed commands and the report; U3 OS keyboard/focus, representative UUID dispatch and the second Portal’s own port field, and U1 diagnostics window |
| `testSelectedPortalDetailShowsDestinationValidationErrors` | Return submits invalid port 0; safe validation message | S `TestInvalidDestinationRejected`; C `testDestinationErrorsAndSubmit`; U2 invalid-field Return/focus representative (creation), U3 edit dispatch. Exhaustive validation stays below UI |
| `testSelectedPortalDetailTracksDestinationChangesFromManagementWindow` | Initial 8080 edit to 8081 updates displayed committed value; unchanged submit disabled | S `TestDestinationCommit`; C `testDestinationDraftRebasesOnSnapshot` with accepted versus pending snapshots and no-op availability |
| `testAddPortalSheetPreservesDiscoveryAndDiscardsOnlyUncommittedDrafts` | Discovered port 9342 ungrouped, safe label and suggested name; invalid name/port Return retains focus; Escape has no enrolment side effect; reopen clean; Back returns to discovery; manual override 4321 commits/selects Portal; authenticate focus once and hittability, not refocused on later selection | S `TestDiscoveryAndManualCreate` and `TestNoCreateBeforeSubmit`; C `testDiscoveryDraftBackCancelAndCommit` for the suggestion, manual override and discard, and `testCreationDraftLifecycle` for the created Portal the sheet opens; U2 actual field focus/Return/Escape/Back, then U3 one-time authenticate focus/hittability; I retained record after disconnect; M actual enrolment separate. That the candidate’s label shows its port ungrouped (`localhost:9342`, not `localhost:9,342`) is not tested |
| `testOpenPorticoRaisesTheManagementWindowAndClosingItKeepsTheMenuBarAppRunning` | Menu and Cmd-Shift-O raise one focused management window; no duplicate; Cmd-W leaves status item alive | U1 retains OS window activation/single window/menu lifetime. C `testManagementRouteRequestsAndSettingsRoute` checks routing intent. I additionally proves service/Portal survives **UI exit**, which this test never proved |
| `testOnlyFreshInstallationAutoOpensOverviewAndPersistenceFailureIsSanitized` | Fresh auto-opens; existing creation and migrated fixtures do not; initial-save failure shows attention without leaking overview message into compact menu | C `testStartupPresentationDecisions` for all four variants; S `TestInitialSaveFailure` and migration facts; U1 one fresh launch plus unavailable-service route. Do not infer same-root restart persistence: original test uses separate fixtures |
| `testCompactAttentionRoutesConfiguredPersistenceFailureToOverviewMessage` | Configured failure does not auto-open; menu attention shows actual safe overview message rather than No Portals | C `testConfiguredFailureRouting`; U1 representative menu attention route |
| `testCompactMenuPortalActionMatrix` | Online open-only; Stopped start; authenticating auth; stale/approval hide unsafe actions; Removing/rejected records show status without active commands; detailed controls absent | S `TestAuthoritativeOperationMatrix`; C `testCompactMenuProjection` for all six variants, the at most one action each offers (none for a failed removal) and one command’s exact UUID; the menu’s layout, so the absence of detailed controls, is not tested; U3 one compact action wiring check, no desktop state matrix |
| `testLocalAndRemoteDestinationEditorsSupportCrossKindChanges` | Local→Remote and Remote→Local fields and valid submit; start/stop remains available | S `TestDestinationKindTransitions`; C `testDestinationEditorKinds` for both directions; U3 representative destination edit only. That a change of kind keeps the Portal selected and Start/Stop available is not tested |
| `testCompactMenuAttentionAndCommands` | Terminal/recovery/removal failure attention; compact menu excludes retry-removal/login offer; Online commands/labels/order/alignment; Settings focuses management window; Cmd-W/Cmd-Shift-D opens diagnostics; Cmd-Q quits | C `testCompactCommandsAndAttention` for terminal, cleanup, removal, failed-removal and online states; the login reminder’s visibility is `LaunchAtLoginTests`; command labels are only checked natively for Open and Quit (U5); the order of the commands and the absence of Retry Removal from the compact menu are not tested; U1 actual windows/diagnostics/Quit, U3 representative compact alignment/hittability; I service survives UI quit |
| `testSettingsHasInitialAccessibilityFocusTarget` | Cmd-comma reaches settings heading; test name alone does not prove actual focus | U5 heading, its focused window and the shortcut; actual accessibility focus is manual; C `testManagementRouteRequestsAndSettingsRoute` |
| `testLoggingRestartAndTerminalFailureStates` | Logging preference changes; restarting shown in settings/menu; Settings raises focused existing window; completed restart becomes Connected in both; terminal failure offers recovery | S `TestLoggingRuntimeReconfigurationAndFailure`; C `testRuntimeRecoveryProjection` for restarting/connected/terminal states and action dispatch, and `testAFailedLoggingRestartIsAnnouncedOnceAndCanBeRetried`; U1 settings activation, not helper restart matrix; I actual service recovery |
| `testManagementPortalRemovalConfirmationRecoveryAndFocus` | Warning/manual cleanup link; Escape cancel; Space reopens via restored focus; Return confirms; completion notice/dismissal/sidebar; pending cleanup progress without retry; failed cleanup explicit retry | S `TestDurableRemovalAndRetry`; C `testRemovalPresentationAndDispatch` (cancel sends no request, correct UUID/confirmation, completion/dismissal, progress/retry variants); U4 actual destructive dialog, keyboard/default button/focus; I crash-safe cleanup; M remote device removal remains manual |
| `testOverviewRecoveryAndResetTailnet` | Terminal retry in overview not compact menu; pending/completed rejection warnings and dismiss; reset only empty bound install; Escape cancels and confirm clears binding; nonempty install no reset | S `TestRejectionCleanupAlertsAndReset` covers durable ordering, empty-only and explicit confirmation; C `testOverviewRecoveryAndResetDispatch` covers completed warnings, dismissal, confirmation and the nonempty install, `testDurableRecordProjection` pending rejection and `testRuntimeRecoveryProjection` terminal retry; U4 confirmation family including reset cancel/confirm; I cleanup restart. That the compact menu has no Retry is not tested |
| `testDebugAppHasDevIdentityAndNoLaunchAtLoginUI` | Dev display name; menu excludes login reminder; settings excludes all production launch-at-login/offer controls | C `testVariantStartupPresentation`: Dev has no launch-at-login capability and never asks for the offer; `testUnavailableCompositionNeverConsultsServiceOrController`: so it has no offer, reminder or settings to show; U5 Dev identity and absence of production startup controls in Settings. I proves dev/test service roots/labels never reach production |

## Retained scenarios (five)

Each uses a fake service boundary for deterministic UI states; real IPC belongs
in I. Keep domain matrices out of these flows.

| ID / method | Retained native checks | What lower levels cannot prove |
| --- | --- | --- |
| U1 `testNativeLaunchWindowAndMenuRouting` | Fresh launch guidance, service-unavailable attention route, menu/Open shortcut brings exactly one focused management window; sidebar/settings and diagnostics routes; close management preserves menu; Quit exits UI | Actual AppKit activation, SwiftUI Window/MenuBarExtra scene identity, focus and OS shortcuts. Fake routing does not create or activate a window |
| U2 `testNativeCreationSheetKeyboardAndDraftLifecycle` | Toolbar/empty entry sheet, discovered candidate then manual override, invalid Return focus and valid-name advance, Back, Escape/cancel/reopen, valid create/select | Native sheet presentation, field hit-testing, Return/Escape handling and focus recovery. Pure state tests cannot prove AppKit delivers input to the intended field |
| U3 `testNativePortalActionsAndOneTimeFocus` | Two records; keyboard stop/start focus, representative compact action/alignment, one destination edit; committed creation gives hittable authenticate focus once, not on reselection | Real accessibility focus/hittability and keyboard/control wiring across menu/detail; fake dispatch alone cannot establish the actual button invokes it |
| U4 `testNativeDestructiveConfirmationAndRecoveryFocus` | Remove warning/link, Escape cancellation, Space reopen/focus, Return confirmation and completion dismissal; reset-tailnet confirmation cancel/confirm | Native destructive dialog default action and focus after cancellation; service confirmation booleans cannot prove user-visible confirmation is usable or precedes dispatch |
| U5 `testNativeSettingsAccessibilityAndVariantIdentity` | Cmd-comma settings, explicit initial accessibility focus target, Dev identity, no production login controls | Exposed native accessibility tree/focus and displayed running-app identity. XCUITest does not expose accessibility focus, so the test proves only that the focus target exists in the one focused window; the initial VoiceOver focus itself stays manual |

U1/U3 use scenario relaunches where needed; report method count and total app
launches separately so consolidation cannot hide execution work. U4 shares the
native destructive-confirmation guarantee for removal and reset while S/C keep
their different safety rules exhaustive. If implementation demonstrates another
unique OS guarantee, record and justify a changed retained inventory before
adding desktop tests. No arbitrary percentage target applies.

## Lower-level evidence at the baseline

The Swift files named here are the baseline at `63a15de`. #105 deleted
`PortalStoreTests`, `HelperSupervisorTests`, `HelperShutdownTests`,
`ProcessHelperLauncherTests`, `HelperProtocolTests` and
`LocalAppReachabilityTests` with the code they tested; the next section says
which committed tests hold their guarantees now.

- `PorticoTests/PortalStoreTests.swift`: historical migrations (v1–v5), save before
  removing source, invalid historical/current records and no fallback, app-root
  isolation. New service import preserves originals rather than invoking Swift
  migration's destructive historical-file cleanup.
- `PortalControllerTests.swift`: `testRemovalCommitsBeforePublishingAndOmitsPortalBeforeDeletingState`,
  `testRemovalCompletionRetainsPendingRecordUntilAtomicSaveSucceeds`,
  `testResetRequiresEmptyInstallationAndExplicitConfirmation`,
  `testRecoveryMarksFactsStaleAndReconcilesNewestCommittedSnapshot`,
  `testMismatchPersistsTombstoneBeforeCleanupAndRelaunchNeverRestartsIt`,
  `testOpensAuthenticationURLOnlyForPendingExplicitAction`, generation/old-request
  rejection, and hostile facts/diagnostics redaction.
- `PortalActionAvailabilityTests.swift`: authoritative action matrix, active/stopped
  edits and public/Remote App restriction. `PortalPresentationTests.swift`: identity,
  last-known URL, public status, fixed announcements and safe failure projection.
- `HelperSupervisorTests`, `HelperShutdownTests`, `ProcessHelperLauncherTests`,
  `HelperProtocolTests`: bounded cancellation/recovery, private exact-version and
  generation guarantees. Preserve outcomes at the service seam when retiring the
  private helper; do not duplicate obsolete process architecture mechanically.
- `DiagnosticsTests`, `LocalAppReachabilityTests`, `AppVariantTests`,
  `LaunchAtLoginTests`, `SmokeLaunchConfigurationTests`: redaction, probes, variant
  isolation, UI startup and isolated root admission.
- `helper/internal/portal/*_test.go`: proxy/header/TLS contracts, reconciliation,
  listener/shutdown ownership, auth URL notification delivery and cancellation.
  `helper/internal/discovery/*_test.go`: privacy/deduplication/probing/bounds.
  These remain valuable runtime tests; none proves what Tailscale returns on an
  explicit resume, which needs the real-runtime AUTH-1 run.

## Where the deleted Swift guarantees live now

| Baseline tests | Guarantee | Committed replacement |
| --- | --- | --- |
| `PortalStoreTests` | v1–v5 decoding, defaults, fail-closed records, authority order, variant isolation | S `TestImportVersionsOneThroughFive`, `TestImportNonPristineVersionTwoKeepsLoggingEnabled`, `TestImportFreshRootReturnsNewInstallation`, `TestImportFailsClosed`, `TestImportRejectsUnsafeSources`, `TestImportKeepsSwiftDecodingEdgeCases`, `TestTestVariantRefusesTheGuardedRoots` |
| `PortalStoreTests` | Atomic private saves, failed save keeps the old bytes | S `TestStoreCommitPersists`, `TestInterruptedCommitKeepsPriorDocument`, `TestInvalidCommitRejectedBeforeWriting`, `TestInitialSaveFailure`, `TestMigrationCrashBoundaries`; for the client's own request file, C `testRequestsSurviveReloadUnchangedWithPrivateModes`, `testFailedSaveThrowsAndLeavesNoTemporaryFile` |
| `HelperSupervisorTests`, `HelperProtocolTests` | Exact version, correlation, closed enums, deadlines, loss of a generation | C `testIncompatibleVersionStopsUntilStartedAgain`, `testMutationCarriesItsIdentityAndSettlesOnEachReply`, `testUnknownSafetyRelevantEnumsAreIncompatible`, `testSilentServiceTimesOutAsUncertainAndReconnects`, `testMutationIsUncertainWhenTheConnectionDropsBeforeOrAfterItIsWritten`, `testOnlyNewerSnapshotsOfThisConnectionAreShown`; S `TestEachRuntimeCallGetsItsOwnDeadline`, `TestEnrolmentRejectsCallbacksFromAReplacedRuntime`, `TestVersionMismatchClosesWithoutReadingCommands` |
| `HelperSupervisorTests`, `HelperShutdownTests` | One owner, bounded shutdown, restart only after the old owner ended, no start before the logging choice | S `TestLoggingRuntimeReconfigurationAndFailure`, `TestRevertedLoggingStillRetriesTheFailedClose`, `TestEngineCloseHonoursDeadline`, `TestLoggingChoiceGatesCreate`; I `TestShutdownReleasesTheLockOnlyAfterTheEngineCloses`, `TestFailedCloseKeepsTheLock`, `TestOwnershipBusyLeavesTheLivePeerIntact`, `Scripts/test-service-lifecycle.sh` (launchd restarts the service; the app never does) |
| `ProcessHelperLauncherTests` | Frame limits, partial frames, backpressure, logging opt-out | C `testFrameLengthLimits`, `testFramesSplitAcrossReadsAreReassembled`, `testPagedSnapshotsArePresentedOnlyWhenCompleteAndInOrder`; I `TestReadFrameRejectsLengthsBeforeAllocating`, `TestSlowConsumerIsDisconnectedWithoutBlockingTheProducer`, `TestCloseJoinsAStalledWriter`; S `TestRealRuntimeFactorySetsLoggingKnobBeforeNewRuntime`. Child pipes, SIGTERM and SIGKILL handling no longer exist |
| `LocalAppReachabilityTests` | Loopback probe, result only for the probed port, no Remote App probe | S `TestLoopbackProber`, `TestLocalAppReachability`, `TestReachabilityResultAppliesOnlyToTheProbedPort` |

## Additional service-migration acceptance

These cases are new acceptance, not secretly covered by the original 22:

| Case / owner | Planned observable check and layer |
| --- | --- |
| Historical identity (#103) | S `TestImportVersionsOneThroughFive`: same UUID, name, destination, createdAt, logging, binding, removal/rejection and Public Access facts; byte-identical checkpoint of opaque identities |
| Failed/interrupted import (#103/#104) | S/I `TestMigrationCrashBoundaries`: unreadable, unsupported, corrupt, unsafe path, copy/write/fsync failure and crash before/after manifest; no original byte changes on failed migration, no empty fallback or stale remigration |
| Exclusive production writer (#104/#105) | S `TestLegacyGuardCrashBoundaries` and `TestLegacyGuardCoversBothTargetsForEveryVersion` (darwin; `TestLegacyGuardIsRefusedOffDarwin` elsewhere): guard after a durable checkpoint and intent, roll-forward that never removes it, fail-closed without a verified checkpoint, terminal restore with `migrationFailed`, `migrationGuardMissing` after commit, both records for every v1–v5 source; S `TestOwnershipBusy`, I `TestOwnershipBusyLeavesTheLivePeerIntact`: a competing service; I `TestMissingLegacyGuardIsAStartupFailure`: no runtime without the guard; I `TestLegacyReadersExcludedAtEveryPhase` through `Scripts/verify-legacy-guard.sh` (CI `Legacy guard`): every `v*` tag that has a reader, and the last one at `63a15de`, fails start, load and save during transfer, during a reopen, after commit and while stopped, with an unflagged-guard sensitivity check; I `Scripts/test-legacy-exclusion-in-vm.sh --ci` (CI `Legacy exclusion`, macOS 26 runner; macOS 27 untested): the real v0.0.1 and v0.0.2 apps during transfer, after commit, stopped and in a kill -9 restart loop, plus an unguarded positive control for each. C `testRegistersOnlyAfterThePreviousAppAndItsHelperExit`, `testAnOrphanedHelperIsWaitedFor`, `testAPreviousPorticoThatStaysIsNeverRegisteredOver`, `testAPorticoLaunchedDuringApprovalWithdrawsTheRegistration`, `testAPendingApprovalDoesNotOutliveTheApp`: the old UI and its helper have gone before registration |
| UI login offer (#103/#105) | S `TestLoginOfferTransitionsAndRecovery`: snapshot/history, valid/invalid transitions, same-ID recovery; C `testLoginOfferCommitsBeforeRegistration`: an accepted offer survives a lost reply and reconnect; `testRefusedLoginOfferPreventsRegistration`: a failed save prevents registration; `LaunchAtLoginTests`: presented and declined restore from the service, failed native registration keeps the accepted choice, disabling leaves the offer spent; `testVariantStartupPresentation`: without the capability it is never asked |
| Downgrade (#104/#105/#85) | S terminal-restore cases in `TestLegacyGuardCrashBoundaries`: originals restored byte- and mode-exact, never re-guarded; recovery walkthrough in `Scripts/test-legacy-exclusion-in-vm.sh` following `docs/service-lifecycle.md`: stop verified, generation preserved, restore only with no post-cutover mutation and unchanged identities; documented: no reverse migration after new changes. C `testTurnOffPersistsAndTurnOnRegistersAgain`: unregistration that a relaunch respects. Blocking an old binary as a safe downgrade (#85) remains |
| Lost acknowledgement (#103/#104/#105) | S/I `TestCreateAckLostAcrossRestart`: accepted Create with dropped reply, restart, same-ID/payload retry yields original UUID and exactly one record/node; C `testLostReplyIsRecoveredWithTheSameRequestAcrossRelaunch`, `testRequestIsDurableBeforeItIsSent`: the same request identity across a UI restart |
| Recovery limits (#103/#105) | S `TestReceiptConflictExpiryAndCapacity`: same ID/different payload, concurrent retry, no-op, clock rollback, capacity, window expiry; S `TestDurableAcceptanceBeforeRuntimeAndFailedCommit` and `TestUncertainCommitIsNeverReportedNotAccepted`: interrupted commit; C `testExpiredResultNeverCreatesAgain`: an expired result is shown as unknown with no new Create |
| Enrolment (#103/#104/#105) | S (fake runtime): `TestEnrolmentResumeAcrossDisconnectAndRestart` (A disconnects, B explicitly resumes, service restarts; record, Enabled intent and identity survive; an equal URL goes once and only to B; nothing in state, receipts, snapshots, diagnostics or errors contains it; same-ID retry after restart returns the receipt without a new attempt), `TestEnrolmentRejectsCallbacksFromAReplacedRuntime`, `TestEnrolmentDropsASupersededAttemptsLateURL`, `TestEnrolmentLeaseEndsOnStopRemovalAndRebuild`, `TestEnrolmentRejectsUnsafeURLs`, `TestEnrolmentRefusals`, `TestEnrolmentStartFailureIsReportedToTheRequester`. Real runtime (opt-in, `PORTICO_REAL_TSNET_AUTH1=1`): `TestRealRuntimeAuth1ResumeAcrossDisconnectAndRestart`. C `testBrowserOpensOnceForTheMatchingRequestOnly`, `testReconnectionSupersessionAndStopNeverOpenABrowser`, `testAPendingSignInIsDroppedInsteadOfResent`; I `TestEnrolmentURLReachesOnlyTheRequester`: real-socket requester routing |
| Platform capability (#103/#104) | S `TestDiscoveryAndManualCreate`, `TestLocalAppReachability`; I `TestDarwinDiscoveryFindsALoopbackListener` (macOS automatic discovery retained) and `TestLinuxDiscoveryIsUnavailableAndExplicitPortsWork` (Linux explicitly unavailable, explicit-port creation working), over real sockets on both CI legs; unavailable parity is not a Linux release failure |
| Lifecycle (#104) | I `Scripts/test-service-lifecycle.sh` under launchd and `systemd --user` (CI `Service lifecycle`): client kill keeps nodes, kill -9 restart restores Enabled intent and pending cleanup, Stopped records stay down, a startup failure is visible with no runtime; I `TestStartupFailureIsServedWithTheLockHeld`, `TestShutdownReleasesTheLockOnlyAfterTheEngineCloses`, `TestFailedCloseKeepsTheLock`, `TestOnlyPersistenceFailureExitsForARetry`. C `testApprovalLeadsToConnection`, `testEnabledIsNotShownAsRunning`, `testRegistrationFailureIsShownAndRetried`; I `Scripts/smoke-test-local-app.sh`: the real app reads the real service over IPC, and its exit leaves the service process, its Enabled Portal and the nodes alone. I the CI `Service registration` job on a macOS 26 runner (macOS 27 untested; proven only by a passing run): a Debug app registers its bundled Dev service with the real `SMAppService`, the service keeps its PID after the app quits normally, and the app unregisters it |
| First milestone (#104/#105) | I fake runtime: `Scripts/test-service-lifecycle.sh` on macOS imports a v5 fixture through the guarded path and keeps UUIDs, identity hashes, Enabled recovery and pending cleanup across client exit and kill -9 restart; M (human-run, recorded separately): the procedure under "Milestone M" in `docs/service-lifecycle.md` for the actual Tailscale stable node ID and private HTTPS continuity before and after UI exit and service restart |
| Public Access/Funnel (remaining delivery) | S matrices for public Local App-only creation/edit, explicit exposure consent, fail-closed unknown state, private/public listener separation and readiness, denied capability, switch/stop/removal/restart and failures; runtime tests prove actual listener shutdown before any private claim; C structured Public—Off/current/stale rendering and confirmation dispatch. M actual external exposure when Funnel ships. Do not claim current v7 private-only listener is implemented Funnel |

## Replacement and measurement gate

#103 supplies service command/snapshot test evidence before UI ownership moves.
#104 supplies real OS IPC/lifecycle and exclusive-owner evidence. #105 supplies
fake-client presentation/dispatch checks and the five retained native scenarios.
#106 reconciles every assertion row to committed tests/results before removing
redundant native cases; preserve original coverage until replacement passes.
AUTH-1 (revised) and MIG-1 remain explicit blockers for affected acceptance. Preserve native
issue dependencies #102 → #103 → #104 → #105 → #106 (additional earlier blockers
remain recorded); completing this inventory does not mark them ready-for-agent.

Measure baseline before deleting tests and candidate after replacement with
`Scripts/test-ui-in-vm.sh` from the respective exact commits. Use the same host,
Tart `macos-golden-gate-xcode:27` image, CPU/RAM, Xcode/SDK, test selection and
cache/build conditions; record these plus commit, method count, scenario launch
count, total wall time and XCTest execution time separately. Run three successful
samples per suite, report each and median; separate image boot/build/setup from
execution. Do not compare a filtered warm test run with a full cold baseline.
Results belong in `.build/test-results/xcode-ui-vm/` with durable redacted summary
links in #106. Failed runs and unavailable VM/image remain disclosed; no host UI
execution is allowed. Service/client/IPC suites have separate timings and results.

The baseline source count is 22 and the native count since #105 is 5;
measured before/after times are **not collected**. Exact-baseline Swift and Go
[CI passed](https://github.com/chrisbanes/portico/actions/runs/41199004901), which
supports inventory context, not replacement coverage or a performance claim.
