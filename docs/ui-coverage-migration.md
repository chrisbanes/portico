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

Baseline: **22 XCTest methods** (**46 scenario app launches**) in
`PorticoUITests/PorticoUITests.swift` at `63a15de`.
Several methods launch multiple scenario variants; 22 is not a count of all
states/assertions. #105 replaced them with the **5 native UI scenarios**
(**9 scenario app launches**) below, consolidated from the baseline methods,
and #106 audited every row, added coverage for testable gaps without adding
scenarios or app launches, and recorded the startup behaviour change alongside
representative rendering checks intentionally left at lower layers (state
matrices and selected-detail rendering across multiple rows stay below desktop
UI automation). The baseline table keeps the old names as
history; read them at `63a15de`. Timing measurements from GitHub’s hosted macOS 26
runners are reported in [Measurement and counts](#measurement-and-counts); no
speed claim is made beyond those numbers.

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

S check names below are committed Go tests in `helper/internal/service` and
`helper/internal/installation` (`TestImportVersionsOneThroughFive` runs in both
packages); they use a fake runtime, so they are service evidence, not
real-runtime evidence. The real-runtime AUTH-1 check is the opt-in
`TestRealRuntimeAuth1ResumeAcrossDisconnectAndRestart` (gated on
`PORTICO_REAL_TSNET_AUTH1=1`). C names are committed methods in `PorticoTests`,
and U names in `PorticoUITests`. I names are committed Go tests in
`helper/internal/ipc`, `helper/internal/management`,
`helper/internal/servicehost`, and `helper/internal/service` (darwin guard
probes), or shell scripts under `Scripts/`. M is still manual. Passing CI
result pointers and unexecuted checks are recorded in
[Passing CI evidence and unexecuted checks](#passing-ci-evidence-and-unexecuted-checks).
Splitting a compound method is allowed only when every assertion group remains
accounted for. Deleting a method because a similarly named service test exists
is insufficient.

## Complete baseline inventory

| Baseline method | Guarantees and scenario variants | Replacement / retained coverage |
| --- | --- | --- |
| `testFirstRunGuidanceAndLoggingGate` | First-run overview/status/tailnet guidance; create disabled until logging choice; first-auth guidance; empty-state creation; sheet cancel; no add form in compact menu | S `TestLoggingChoiceGatesCreate` commits preference before creation; C `testFirstRunGuidanceAndEntryPoints` checks when the first-Portal invitation shows and that either logging choice allows creation, and `PortalPresentationTests.testFirstRunGuidance` checks the prerequisite list and zero-Portal gate; U1 initial overview (`overview-service-state`, `overview-tailnet`, `overview-first-portal-guidance`, disabled `overview-add-portal`, logging choice -> `Connect Your Tailnet` and `overview-first-portal-authentication-guidance`); U2 empty-state entry and cancel; U1/U5 verify the compact menu has no add form (`add-portal-sheet`, `add-portal`, `overview-add-portal`, `portal-name-field`, zero text fields) with no management window open |
| `testOverviewToolbarOpensTheSameAddPortalSheet` | Toolbar creation opens sheet, valid manual fields enable submit; Escape cancels; reopening clears uncommitted name/port | C `testCreationDraftLifecycle` covers draft reset and submit availability, and `testRemoteAppCreation` a Remote App; S `TestValidateCreate`; U2 both entry points, Escape/reopen clean draft and manual creation |
| `testCorruptInstallationShowsPersistenceFailureWithoutStartingHelper` | Corrupt fixture shows safe persistence failure, no connecting/runtime start or retry, attention routes to overview | S `TestCorruptStateFailsClosed`: `Open` fails closed, so no engine or runtime can start; I `TestStartupFailureIsServedWithTheLockHeld`; C `testPersistenceFailureRouting` checks sanitised status/guidance (`Saved configuration unavailable` / `Saved Portal configuration could not be loaded.`) and non-retryable state; U1 representative service-unavailable attention route (rendering of `overview-message` / `overview-service-guidance` text is not asserted natively) |
| `testManagementSidebarOrdersAndSelectsActivePortals` | Overview precedes ordered records; Online/Connecting labels; settings/overview routes, correct selected UUID; creation sheet entry | C `testSidebarOrderingSelectionAndRoutes` checks service-decided order and `Online`/`Connecting` labels of two UUIDs; U3 checks sidebar vertical order (`Overview` < `first-portal` < `second-portal`), labels and selecting each Portal; U1 checks Settings hides `overview-add-portal` and Overview restores it; U2 checks add-sheet entry and cancel |
| `testManagementSidebarRetainsDurablePortalRecords` | Active, Removing and rejected-cleanup records stay visible and ordered; correct selected detail/warning | S `TestPendingCleanupRetainsRecord` and `TestDurableRemovalAndRetry`; C `testDurableRecordProjection` for the order, sidebar labels (`Online`, `Removing`, `Cleanup in progress`) and warnings of all three lifecycle variants; U3 verifies sidebar order and labels for active, `Removing` and `Cleanup in progress` records and selects each durable record to verify `removing-portal` (with `removing-retry` and `removing-progress`) and `pending-portal-detail`; no desktop domain matrix |
| `testSelectedPortalDetailShowsFactsAndSafeURLActions` | Online identity/URL/addresses; stale last-known URL copy allowed/open disabled; authenticating shows action/guidance; stale-auth disables it; approval state has no auth/open; terminal failure hides unavailable actions | S `TestSnapshotFactsAndAvailability` (online identity, URL, addresses, staleness, copy allowed and open disabled for last-known URL and for current Authenticating/AwaitingApproval/Connecting Portals that carry a URL); C `testPortalFactsFreshnessAndEffects` (all six variants, staleness, presentation states/labels, safe URL copy/open and no stale/approval auth), `PortalPresentationTests.testPortalIdentityStatesCollisionAndLastKnownURLRemainSeparate`, `PortalActionAvailabilityTests.testServiceHintsDecideEveryPortalAction` and `testEveryUnavailableReasonDisablesItsAction`; M private URL usability/node identity, not proved by this fixture |
| `testSelectedPortalPublicAccessContract` | Public—Off comes from stored mode plus structured status; Remote App edit disabled; Local App port change works | S `TestPublicModeDestinationRestrictions`; C `testPublicAccessProjection`, `testInputsAndPublicAccessLimitEdits`, and `testDestinationEditorKinds` (public Portal refuses Remote App and accepts a Local App port change); Funnel cases below |
| `testSelectedPortalDetailDailyActionsAndIsolation` | Stop then Space starts same Portal; focus remains on action; second Portal unaffected; edit draft isolated by selection; valid port commit; diagnostics window | S `TestAddressedPortalOnly`, `TestDestinationCommit`, and `TestSnapshotFactsAndAvailability` (connecting Portal disables open even with a URL); C `testSelectionDraftIsolationAndDiagnosticsDispatch` for addressed commands and the diagnostic report; U3 OS keyboard/focus on `selected-start-stop`, uncommitted destination-draft isolation across selection, valid port commit (`8081`) and `selected-portal-diagnostics` opening `diagnostics-heading`; U1 diagnostics window shortcut |
| `testSelectedPortalDetailShowsDestinationValidationErrors` | Return submits invalid port 0; safe validation message | S `TestInvalidDestinationRejected` (creation) and `TestDestinationCommit` (`SetDestination` port 0); C `testDestinationErrorsAndSubmit` (creation and `updateDestination` port 0 -> safe validation message); U2 invalid-field Return/focus representative (creation), U3 edit dispatch. Exhaustive validation stays below UI |
| `testSelectedPortalDetailTracksDestinationChangesFromManagementWindow` | Initial 8080 edit to 8081 updates displayed committed value; unchanged submit disabled | S `TestDestinationCommit`; C `testDestinationDraftRebasesOnSnapshot` with accepted versus pending snapshots and no-op availability; U3 updates `8080` to `8081`, verifies `selected-update-destination` disables once committed and `8081` persists across reselection |
| `testAddPortalSheetPreservesDiscoveryAndDiscardsOnlyUncommittedDrafts` | Discovered port 9342 ungrouped, safe label and suggested name; invalid name/port Return retains focus; Escape has no enrolment side effect; reopen clean; Back returns to discovery; manual override 4321 commits/selects Portal; authenticate focus once and hittability, not refocused on later selection | S `TestDiscoveryAndManualCreate` and `TestNoCreateBeforeSubmit`; C `testDiscoveryDraftBackCancelAndCommit` for the suggestion, manual override and discard, and `testCreationDraftLifecycle` for the created Portal the sheet opens; U2 ungrouped `localhost:9342` label (no `9,342`), actual field focus/Return/Escape/Back and manual override, then U3 `selected-authentication-guidance` and one-time authenticate focus/hittability; I `Scripts/test-service-lifecycle.sh` and `TestLostReplyRecoversTheOriginalReceiptAfterRestart` retain records across disconnect/restart; M actual enrolment separate |
| `testOpenPorticoRaisesTheManagementWindowAndClosingItKeepsTheMenuBarAppRunning` | Menu and Cmd-Shift-O raise one focused management window; no duplicate; Cmd-W leaves status item alive | U1 retains OS window activation/single focused management window/Cmd-Shift-O/Cmd-W/menu lifetime. C `testManagementRouteRequestsAndSettingsRoute` checks routing intent and `PortalPresentationTests.testFirstRunGuidance` hides first-run guidance once Portals exist. I (`Scripts/smoke-test-local-app.sh`, `Scripts/test-service-lifecycle.sh`, CI `Service registration`) additionally proves service/Portal survives **UI exit**, which this test never proved |
| `testOnlyFreshInstallationAutoOpensOverviewAndPersistenceFailureIsSanitized` | Fresh auto-opens; existing creation and migrated fixtures do not; initial-save failure shows attention without leaking overview message into compact menu | Only a brand-new install (no state directory at launch) with logging undecided and no Portals auto-opens; a logging-undecided install with existing state, such as a pristine empty v2 import, does not (`testStartupPresentationDecisions`, `testBrandNewInstallIsAnAbsentStateDirectory`). Installs with logging chosen or existing Portals do not auto-open either (`testStartupPresentationDecisions`). `testStartupPresentationDecisions` also verifies a `startupFailure` snapshot never invokes `onFirstSnapshot` while setting `requiresAttention`; S `TestInitialSaveFailure`; U1 one fresh launch plus `service-unavailable` non-auto-open route. That the compact menu does not leak `Saved Portal configuration could not be loaded.` is not asserted natively because no retained scenario launches with `startupFailure` (adding one would add an app launch); `PortalView` renders only `serviceStatus.title`, never `guidance`. Do not infer same-root restart persistence: original test uses separate fixtures |
| `testCompactAttentionRoutesConfiguredPersistenceFailureToOverviewMessage` | Configured failure does not auto-open; menu attention shows actual safe overview message rather than No Portals | C `testConfiguredFailureRouting` (populated and zero-Portal failure messages suppress `invitesFirstPortal` and raise `requiresAttention`); U1 representative non-auto-open menu attention route (rendering of `overview-message` text is not asserted natively) |
| `testCompactMenuPortalActionMatrix` | Online open-only; Stopped start; authenticating auth; stale/approval hide unsafe actions; Removing/rejected records show status without active commands; detailed controls absent | S `TestAuthoritativeOperationMatrix`; C `testCompactMenuProjection` for all six variants (plus failed removal), the at most one action each offers and one command’s exact UUID; U3 representative compact action wiring, alignment, hittability and durable `Removing`/`Cleanup in progress` compact statuses; U5 verifies the compact menu excludes detailed Portal controls (`selected-*` actions, destination editor fields, `selected-portal-url`) with no management window open; no desktop state matrix |
| `testLocalAndRemoteDestinationEditorsSupportCrossKindChanges` | Local→Remote and Remote→Local fields and valid submit; start/stop remains available | S `TestDestinationKindTransitions` (both directions, preserved Portal identity/UUID); C `testDestinationEditorKinds` for both directions and Start/Stop availability; U3 switches Local→Remote→Local natively and verifies the Portal stays selected and `selected-start-stop` remains enabled |
| `testCompactMenuAttentionAndCommands` | Terminal/recovery/removal failure attention; compact menu excludes retry-removal/login offer; Online commands/labels/order/alignment; Settings focuses management window; Cmd-W/Cmd-Shift-D opens diagnostics; Cmd-Q quits | C `testCompactCommandsAndAttention` for terminal, cleanup, removal, failed-removal, completed-alert and online states; the login reminder’s visibility is `LaunchAtLoginTests`; U1 checks attention copy (`Portico Dev needs your attention.` / `Review in Portico Dev`), Settings raising a focused management window, Cmd-W, Cmd-Shift-D diagnostics and Cmd-Q quit; U3 checks compact alignment/hittability and that `Retry Removal` (`removing-retry` / `Retry Removal`) is absent from the compact menu while a failed-removal Portal exists; U5 checks all four compact command labels (`Settings`, `Diagnostics`, `Open Portico Dev`, `Quit Portico Dev`) and their vertical/horizontal order; I proves the service survives UI quit |
| `testSettingsHasInitialAccessibilityFocusTarget` | Cmd-comma reaches settings heading; test name alone does not prove actual focus | U5 heading, its focused window and the shortcut; actual VoiceOver accessibility focus is manual; C `testManagementRouteRequestsAndSettingsRoute` |
| `testLoggingRestartAndTerminalFailureStates` | Logging preference changes; restarting shown in settings/menu; Settings raises focused existing window; completed restart becomes Connected in both; terminal failure offers recovery | S `TestLoggingRuntimeReconfigurationAndFailure`; C `testRuntimeRecoveryProjection` for restarting/connected/terminal states and action dispatch, and `testAFailedLoggingRestartIsAnnouncedOnceAndCanBeRetried`; U1 settings activation and `service-unavailable` recovery route, not a helper restart matrix (Settings logging radio interaction and displayed `Restarting`/`Connected` states are not asserted natively); I actual service recovery (`Scripts/test-service-lifecycle.sh`, `TestOnlyPersistenceFailureExitsForARetry`) |
| `testManagementPortalRemovalConfirmationRecoveryAndFocus` | Warning/manual cleanup link; Escape cancel; Space reopens via restored focus; Return confirms; completion notice/dismissal/sidebar; pending cleanup progress without retry; failed cleanup explicit retry | S `TestDurableRemovalAndRetry`; C `testRemovalPresentationAndDispatch` (cancel sends no request, correct UUID/confirmation, completion/dismissal, progress/retry variants); U4 actual destructive dialog, keyboard/default button/focus and completion dismissal; U3 selects a failed-removal record (`removing-retry`) and retries into `removing-progress`; I crash-safe cleanup; M remote device removal remains manual |
| `testOverviewRecoveryAndResetTailnet` | Terminal retry in overview not compact menu; pending/completed rejection warnings and dismiss; reset only empty bound install; Escape cancels and confirm clears binding; nonempty install no reset | S `TestRejectionCleanupAlertsAndReset` covers durable ordering, empty-only and explicit confirmation; C `testOverviewRecoveryAndResetDispatch` covers completed warnings, dismissal, confirmation and the nonempty install, `testDurableRecordProjection` pending rejection and `testRuntimeRecoveryProjection` terminal retry; U1 verifies `Retry Service` (`overview-retry-service` / `Retry Service`) is absent from the compact menu while offered in Overview; U4 confirmation dialog wording and reset cancel/confirm (`completed-warning` and its Dismiss button rendering are not asserted natively); I cleanup restart |
| `testDebugAppHasDevIdentityAndNoLaunchAtLoginUI` | Dev display name; menu excludes login reminder; settings excludes all production launch-at-login/offer controls | C `testVariantStartupPresentation` and `AppVariantTests`: Dev has no launch-at-login capability and never asks for the offer; `LaunchAtLoginTests.testUnavailableCompositionNeverConsultsServiceOrController`: so it has no offer, reminder or settings to show; U5 Dev identity in compact menu and Settings, absence of `login-offer-reminder`/`launch-at-login-offer` in compact menu, and absence of all nine production startup controls in Settings; I (`TestTestVariantRefusesTheGuardedRoots`, `TestGuardedRootsAreRefusedHoweverTheyAreSpelled`, `TestLegacyGuardIsRequiredForTheMacOSRoots`, `BackgroundServiceTests.testEachVariantNamesItsOwnLaunchAgent`) proves dev/test service roots/labels never reach production |

## Retained scenarios (five)

Each uses a fake service boundary for deterministic UI states; real IPC belongs
in I. Keep domain matrices out of these flows.

| ID / method | App launches | Retained native checks | What lower levels cannot prove |
| --- | --- | --- | --- |
| U1 `testNativeLaunchWindowAndMenuRouting` | 3 (`first-run`, `service-unavailable`, `online`) | Fresh launch guidance and logging gate, service-unavailable attention copy/route with no Retry Service in compact menu, menu/Open shortcut brings exactly one focused management window; sidebar/settings (hiding add button) and diagnostics routes; close management preserves menu with no add form; Quit exits UI | Actual AppKit activation, SwiftUI Window/MenuBarExtra scene identity, focus, menu content exclusions and OS shortcuts. Fake routing does not create or activate a window |
| U2 `testNativeCreationSheetKeyboardAndDraftLifecycle` | 1 (`creation`) | Toolbar/empty entry sheet, discovered candidate with ungrouped `localhost:9342` label then manual override, invalid Return focus and valid-name advance, Back, Escape/cancel/reopen, valid create/select | Native sheet presentation, SwiftUI verbatim formatting, field hit-testing, Return/Escape handling and focus recovery. Pure state tests cannot prove AppKit delivers input to the intended field |
| U3 `testNativePortalActionsAndOneTimeFocus` | 2 (`management`, `creation`) | Sidebar order/labels across active and durable records; keyboard stop/start focus, uncommitted draft isolation, committed port edit and Local→Remote→Local cross-kind edit keeping selection and Start/Stop, representative compact action/alignment and absence of Retry Removal, durable Removing/retry-to-progress and rejected detail selection, per-Portal diagnostics button; committed creation gives guidance and hittable authenticate focus once, not on reselection | Real accessibility focus/hittability, SwiftUI `.id` draft isolation, sidebar-to-detail routing and keyboard/control wiring across menu/detail; fake dispatch alone cannot establish the actual button invokes it |
| U4 `testNativeDestructiveConfirmationAndRecoveryFocus` | 2 (`online`, `reset-eligible`) | Make Public warning, Escape cancellation and confirmation, blocked guidance, Retry Public Access and Make Private; Remove warning/link, Escape cancellation, Space reopen/focus, Return confirmation and completion dismissal; reset-tailnet confirmation copy and cancel/confirm | Native destructive dialog default action and focus after cancellation; service confirmation booleans cannot prove user-visible confirmation is usable or precedes dispatch |
| U5 `testNativeSettingsAccessibilityAndVariantIdentity` | 1 (`online`) | Compact menu command labels, vertical/horizontal order and absence of detailed controls, add form and login reminder; Cmd-comma settings, explicit initial accessibility focus target, Dev identity, absence of all production login controls | Exposed native accessibility tree/focus, rendered menu layout/order and displayed running-app identity. XCUITest does not expose accessibility focus, so the test proves only that the focus target exists in the one focused window; the initial VoiceOver focus itself stays manual |

U1 (3), U3 (2) and U4 (2) use scenario relaunches where needed (9 total app
launches across 5 methods, versus 46 launches across 22 methods at `63a15de`);
report method count and total app launches separately so consolidation cannot
hide execution work. U4 shares the native destructive-confirmation guarantee
for removal, reset and Make Public while S/C keep their different safety rules exhaustive.
If implementation demonstrates another unique OS guarantee, record and justify
a changed retained inventory before adding desktop tests. No arbitrary
percentage target applies.

## Lower-level evidence at the baseline

The Swift files named here are the baseline at `63a15de`. #105 deleted
`PortalStoreTests`, `HelperSupervisorTests`, `HelperShutdownTests`,
`ProcessHelperLauncherTests`, `HelperProtocolTests` and
`LocalAppReachabilityTests` with the code they tested, and rewrote
`PortalControllerTests` for the service client; the next section says which
committed tests hold those guarantees now.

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
  rejection, and hostile facts/diagnostics redaction. (Moved to S `TestDurableRemovalAndRetry`,
  `TestRejectionCleanupAlertsAndReset`, `TestRestartRecovery`,
  `TestSnapshotFactsAndAvailability`, `TestPendingCleanupRetainsRecord`,
  `TestHostileStatusFactsAreSanitized`, and C `testBrowserOpensOnceForTheMatchingRequestOnly` /
  `testReconnectionSupersessionAndStopNeverOpenABrowser`.)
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
| `PortalStoreTests` | v1–v5 decoding, defaults, fail-closed records, authority order, variant isolation | S (`helper/internal/installation`, `helper/internal/service`) `TestImportVersionsOneThroughFive`, `TestImportNonPristineVersionTwoKeepsLoggingEnabled`, `TestImportFreshRootReturnsNewInstallation`, `TestImportFailsClosed`, `TestImportRejectsUnsafeSources`, `TestImportKeepsSwiftDecodingEdgeCases`; I (`helper/internal/servicehost`) `TestTestVariantRefusesTheGuardedRoots`, `TestGuardedRootsAreRefusedHoweverTheyAreSpelled` |
| `PortalStoreTests` | Atomic private saves, failed save keeps the old bytes | S `TestStoreCommitPersists`, `TestInterruptedCommitKeepsPriorDocument`, `TestInvalidCommitRejectedBeforeWriting`, `TestInitialSaveFailure`, `TestMigrationCrashBoundaries`; for the client's own request file, C `testRequestsSurviveReloadUnchangedWithPrivateModes`, `testFailedSaveThrowsAndLeavesNoTemporaryFile` |
| `HelperSupervisorTests`, `HelperProtocolTests` | Exact version, correlation, closed enums, deadlines, loss of a generation | C `testIncompatibleVersionStopsUntilStartedAgain`, `testMutationCarriesItsIdentityAndSettlesOnEachReply`, `testUnknownSafetyRelevantEnumsAreIncompatible`, `testSilentServiceTimesOutAsUncertainAndReconnects`, `testMutationIsUncertainWhenTheConnectionDropsBeforeOrAfterItIsWritten`, `testOnlyNewerSnapshotsOfThisConnectionAreShown`; S `TestEachRuntimeCallGetsItsOwnDeadline`, `TestEnrolmentRejectsCallbacksFromAReplacedRuntime`; I (`helper/internal/management`) `TestVersionMismatchClosesWithoutReadingCommands` |
| `HelperSupervisorTests`, `HelperShutdownTests` | One owner, bounded shutdown, restart only after the old owner ended, no start before the logging choice | S `TestLoggingRuntimeReconfigurationAndFailure`, `TestRevertedLoggingStillRetriesTheFailedClose`, `TestEngineCloseHonoursDeadline`, `TestLoggingChoiceGatesCreate`; I `TestShutdownReleasesTheLockOnlyAfterTheEngineCloses`, `TestFailedCloseKeepsTheLock`, `TestOwnershipBusyLeavesTheLivePeerIntact`, `Scripts/test-service-lifecycle.sh` (launchd restarts the service; the app never does) |
| `ProcessHelperLauncherTests` | Frame limits, partial frames, backpressure, logging opt-out | C `testFrameLengthLimits`, `testFramesSplitAcrossReadsAreReassembled`, `testPagedSnapshotsArePresentedOnlyWhenCompleteAndInOrder`; I `TestReadFrameRejectsLengthsBeforeAllocating`, `TestSlowConsumerIsDisconnectedWithoutBlockingTheProducer`, `TestCloseJoinsAStalledWriter`; S `TestRealRuntimeFactorySetsLoggingKnobBeforeNewRuntime`. Child pipes, SIGTERM and SIGKILL handling no longer exist |
| `LocalAppReachabilityTests` | Loopback probe, result only for the probed port, no Remote App probe | S `TestLoopbackProber`, `TestLocalAppReachability`, `TestReachabilityResultAppliesOnlyToTheProbedPort` |

## Additional service-migration acceptance

These cases are new acceptance, not secretly covered by the original 22:

| Case / owner | Committed observable check and layer |
| --- | --- |
| Historical identity (#103) | S `TestImportVersionsOneThroughFive`: same UUID, name, destination, createdAt, logging, binding, removal/rejection and Public Access facts; byte-identical checkpoint of opaque identities |
| Failed/interrupted import (#103/#104) | S `TestMigrationCrashBoundaries`: unreadable, unsupported, corrupt, unsafe path, copy/write/fsync failure and crash before/after manifest; no original byte changes on failed migration, no empty fallback or stale remigration |
| Exclusive production writer (#104/#105) | S `TestLegacyGuardCrashBoundaries` and `TestLegacyGuardCoversBothTargetsForEveryVersion` (darwin; `TestLegacyGuardIsRefusedOffDarwin` elsewhere): guard after a durable checkpoint and intent, roll-forward that never removes it, fail-closed without a verified checkpoint, terminal restore with `migrationFailed`, `migrationGuardMissing` after commit, both records for every v1–v5 source; S `TestOwnershipBusy`, I `TestOwnershipBusyLeavesTheLivePeerIntact`: a competing service; I `TestMissingLegacyGuardIsAStartupFailure`: no runtime without the guard; I `TestLegacyReadersExcludedAtEveryPhase` through `Scripts/verify-legacy-guard.sh` (CI `Legacy guard`): every `v*` tag that has a reader, and the last one at `63a15de`, fails start, load and save during transfer, during a reopen, after commit and while stopped, with an unflagged-guard sensitivity check; I `Scripts/test-legacy-exclusion-in-vm.sh --ci` (CI `Legacy exclusion`, macOS 26 runner; macOS 27 untested): the real v0.0.1 and v0.0.2 apps during transfer, after commit, stopped and in a kill -9 restart loop, plus an unguarded positive control for each. C `testRegistersOnlyAfterThePreviousAppAndItsHelperExit`, `testAnOrphanedHelperIsWaitedFor`, `testAPreviousPorticoThatStaysIsNeverRegisteredOver`, `testAPorticoLaunchedDuringApprovalWithdrawsTheRegistration`, `testAPendingApprovalDoesNotOutliveTheApp`: the old UI and its helper have gone before registration |
| UI login offer (#103/#105) | S `TestLoginOfferTransitionsAndRecovery`: snapshot/history, valid/invalid transitions, same-ID recovery; C `testLoginOfferCommitsBeforeRegistration`: an accepted offer survives a lost reply and reconnect; `testRefusedLoginOfferPreventsRegistration`: a failed save prevents registration; `LaunchAtLoginTests`: presented and declined restore from the service, failed native registration keeps the accepted choice, disabling leaves the offer spent; `testVariantStartupPresentation`: without the capability it is never asked |
| Downgrade (#104/#105/#85) | S terminal-restore cases in `TestLegacyGuardCrashBoundaries` and `TestRecoveryScriptAgainstAGuardedCommit` / `TestRecoveryScriptRefusesIdentityStateAddedAfterCutover`: originals restored byte- and mode-exact, never re-guarded; recovery walkthrough in `Scripts/test-legacy-exclusion-in-vm.sh` following `docs/service-lifecycle.md`: stop verified, generation preserved, restore only with no post-cutover mutation and unchanged identities; documented: no reverse migration after new changes. C `testTurnOffPersistsAndTurnOnRegistersAgain`: unregistration that a relaunch respects. Blocking an old binary as a safe downgrade (#85) remains |
| Lost acknowledgement (#103/#104/#105) | S `TestCreateAckLostAcrossRestart` and I (`helper/internal/management`) `TestLostReplyRecoversTheOriginalReceiptAfterRestart`: accepted Create with dropped reply, restart, same-ID/payload retry yields original UUID and exactly one record/node; C `testLostReplyIsRecoveredWithTheSameRequestAcrossRelaunch`, `testRequestIsDurableBeforeItIsSent`: the same request identity across a UI restart |
| Recovery limits (#103/#105) | S `TestReceiptConflictExpiryAndCapacity`: same ID/different payload, concurrent retry, no-op, clock rollback, capacity, window expiry; S `TestDurableAcceptanceBeforeRuntimeAndFailedCommit` and `TestUncertainCommitIsNeverReportedNotAccepted`: interrupted commit; I `TestSameRequestIDWithAnotherPayloadConflicts`, `TestTimedOutMutationIsUncertainAndRecoverable`; C `testExpiredResultNeverCreatesAgain`: an expired result is shown as unknown with no new Create |
| Enrolment (#103/#104/#105) | S (fake runtime): `TestEnrolmentResumeAcrossDisconnectAndRestart` (A disconnects, B explicitly resumes, service restarts; record, Enabled intent and identity survive; an equal URL goes once and only to B; nothing in state, receipts, snapshots, diagnostics or errors contains it; same-ID retry after restart returns the receipt without a new attempt), `TestEnrolmentRejectsCallbacksFromAReplacedRuntime`, `TestEnrolmentDropsASupersededAttemptsLateURL`, `TestEnrolmentLeaseEndsOnStopRemovalAndRebuild`, `TestEnrolmentRejectsUnsafeURLs`, `TestEnrolmentRefusals`, `TestEnrolmentStartFailureIsReportedToTheRequester`. Real runtime (opt-in, `PORTICO_REAL_TSNET_AUTH1=1`, not run in CI): `TestRealRuntimeAuth1ResumeAcrossDisconnectAndRestart`. C `testBrowserOpensOnceForTheMatchingRequestOnly`, `testReconnectionSupersessionAndStopNeverOpenABrowser`, `testAPendingSignInIsDroppedInsteadOfResent`; I `TestEnrolmentURLReachesOnlyTheRequester` and `TestNoFrameExposesPathsOrTheURL`: real-socket requester routing |
| Platform capability (#103/#104) | S `TestDiscoveryAndManualCreate`, `TestLocalAppReachability`; I `TestDarwinDiscoveryFindsALoopbackListener` (macOS automatic discovery retained) and `TestLinuxDiscoveryIsUnavailableAndExplicitPortsWork` (Linux explicitly unavailable, explicit-port creation working), over real sockets on both CI legs; unavailable parity is not a Linux release failure |
| Lifecycle (#104) | I `Scripts/test-service-lifecycle.sh` under launchd and `systemd --user` (CI `Service lifecycle`): client kill keeps nodes, kill -9 restart restores Enabled intent and pending cleanup, Stopped records stay down, a startup failure is visible with no runtime; I `TestStartupFailureIsServedWithTheLockHeld`, `TestShutdownReleasesTheLockOnlyAfterTheEngineCloses`, `TestFailedCloseKeepsTheLock`, `TestOnlyPersistenceFailureExitsForARetry`. C `testApprovalLeadsToConnection`, `testEnabledIsNotShownAsRunning`, `testRegistrationFailureIsShownAndRetried`; I `Scripts/smoke-test-local-app.sh` (run inside CI `Swift`): the real app reads the real service over IPC, and its exit leaves the service process, its Enabled Portal and the nodes alone. I the CI `Service registration` job on a macOS 26 runner (macOS 27 untested; proven only by a passing run): a Debug app registers its bundled Dev service with the real `SMAppService`, the service keeps its PID after the app quits normally, and the app unregisters it |
| First milestone (#104/#105) | I fake runtime: `Scripts/test-service-lifecycle.sh` on macOS imports a v5 fixture through the guarded path and keeps UUIDs, identity hashes, Enabled recovery and pending cleanup across client exit and kill -9 restart; M (human-run, recorded separately): the procedure under "Milestone M" in `docs/service-lifecycle.md` for the actual Tailscale stable node ID and private HTTPS continuity before and after UI exit and service restart |
| Public Access/Funnel (#79) | S service: `TestSetPublicAccessRefusals` (Local App only, explicit confirmation, fail-closed unknown mode), `TestValidateCreate` (no public create), `TestSetPublicAccessIsIdempotentIntent`, `TestPublicAccessStatusFollowsTheNewestAttempt`, `TestRetryPublicAccessNeedsARuntime`, `TestStoppedPortalSwitchesAndRestartRestoresPublic`, `TestAuthoritativeOperationMatrix`, `TestRealRuntimePublicAccess` (denied, then retried; no raw error exposed), `TestPublicAccessDiagnostics`. S runtime over loopback listeners: `TestPublicAccessSwitchesBesideThePrivateListener`, `TestFailedFunnelLeavesPrivateServingUntilANewAttempt`, `TestWithdrawnPermissionClosesThePublicListener`, `TestTeardownClosesThePublicListenerFirst`, `TestPublicToPrivateRemoteAppIsNeverPublic`, `TestMakePrivateEndsOpenPublicTraffic`, `TestFailedPublicCloseRestartsThePortalPrivate`, `TestNodeFailureStopsPublicTrafficBeforeOffIsReported`, `TestProxiesDropTailscaleHeadersAndReportTheFunnelSource`. S real tsnet on a local test control server: `TestTSNetFunnelListenerBesideThePrivateOne`. I `TestEveryMethodRoundTrips`. CLI: `TestConfirmation`, `TestWait`, `TestBlockedGuidance`. C: `testMakePublicNeedsTheConfirmedWarningAndIsSentOnce`, `testMakePublicIsRefusedForADestinationTheWarningWasNotAbout`, `testMakePublicIsRefusedWhereItCannotApply`, `testMakePrivateNeedsNoConfirmation`, `testRetryPublicAccessOnlyWhenBlockedAndOnlyOnRequest`, `testPublicAccessFailuresUseFixedText` (nothing from the service is shown), `testPublicAccessOutcomeIsAnnouncedOncePerChange`, `testServiceHintsDecidePublicAccess`, `testPublicAccessProjection` (a private Portal whose public listener is still open reads `Turning off`), `testSummariesNamePublicAccessOnlyWhileItMatters`, `testPublicAccessWordingStatesTheFacts`, `testPublicAccessParamsConfirmOnlyPublic`, `testRequestsSurviveReloadUnchangedWithPrivateModes`, `testPublicAccessModeAndStatusChangesRecordNewHistoryEntries`. U4: the warning, cancelling and confirming it, the blocked guidance, retry, the enabled note and Make Private; U5: no such control in the compact menu. Still open: M real-tailnet and internet exposure (#80) |

## Passing CI evidence and unexecuted checks

The passing CI runs below were recorded on `cbc0db7` (identical tree to `main`
at `1b964a5`; PR #121), plus the #106 `Swift` job on `91ede1b` (PR #125) covering
the new assertions:

| Layer | Suite / job | Runner | Passing CI pointer |
| --- | --- | --- | --- |
| **S** + darwin **I** | `Go macos-26` (`go test -race ./...`, `TestCrossUserPeersAreRejected`, `TestDarwinDiscoveryFindsALoopbackListener`, darwin guard unit tests) | `macos-26-arm64` | [CI 51203745758 / Go macos-26](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188084146) |
| **S** + linux **I** | `Go ubuntu-24.04` (`go test -race ./internal/... ./cmd/portico-service ./cmd/portico`, `TestCrossUserPeersAreRejected`, `TestLinuxDiscoveryIsUnavailableAndExplicitPortsWork`) | `ubuntu-24.04` | [CI 51203745758 / Go ubuntu-24.04](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188086399) (also [PR #125 / Go ubuntu-24.04](https://github.com/chrisbanes/portico/actions/runs/51220795448/job/158210053434) with the #106 Go test) |
| **I** | `Service lifecycle macos-26` (`Scripts/test-service-lifecycle.sh` under launchd) | `macos-26-arm64` | [CI 51203745758 / Service lifecycle macos-26](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188085502) |
| **I** | `Service lifecycle ubuntu-24.04` (`Scripts/test-service-lifecycle.sh` under `systemd --user`) | `ubuntu-24.04` | [CI 51203745758 / Service lifecycle ubuntu-24.04](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188086814) (also [PR #125 / Service lifecycle ubuntu-24.04](https://github.com/chrisbanes/portico/actions/runs/51220795448/job/158210053612)) |
| **I** | `Legacy guard` (`Scripts/verify-legacy-guard.sh` / `TestLegacyReadersExcludedAtEveryPhase`) | `macos-26-arm64` | [CI 51203745758 / Legacy guard](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188136261) |
| **I** | `Legacy exclusion` (`Scripts/test-legacy-exclusion-in-vm.sh --ci`, real v0.0.1/v0.0.2 apps) | `macos-26-arm64` | [Service cutover 51203745699 / Legacy exclusion](https://github.com/chrisbanes/portico/actions/runs/51203745699/job/158170579683) |
| **I** | `Service registration` (real `SMAppService` registration, survival across UI quit, unregistration) | `macos-26-arm64` | [Service cutover 51203745699 / Service registration](https://github.com/chrisbanes/portico/actions/runs/51203745699/job/158170582458) |
| **C** + **I** + **U1–U5** | `Swift` (`Scripts/smoke-test-local-app.sh`, `PorticoTests`, `PorticoUITests`) | `macos-26-arm64` | [CI 51203745758 / Swift](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188138438) (#105) and [CI 51220795448 / Swift](https://github.com/chrisbanes/portico/actions/runs/51220795448/job/158210053400) (#106 at `91ede1b`) |

Not run in CI (disclosed):

- **M (manual actual-tailnet acceptance)**: Milestone M in
  `docs/service-lifecycle.md`, private URL usability / Tailscale node identity,
  manual remote Tailscale device removal, and VoiceOver initial accessibility
  focus on Settings.
- **Opt-in real-runtime AUTH-1**: `TestRealRuntimeAuth1ResumeAcrossDisconnectAndRestart`
  requires `PORTICO_REAL_TSNET_AUTH1=1` and live Tailscale control-plane access,
  so it skips in standard CI (fake-runtime AUTH-1 runs in `Go`).
- **macOS 27**: All macOS CI jobs run on GitHub’s `macos-26-arm64` runner;
  `PorticoUITests`, `Legacy exclusion`, and `Service registration` have not
  been run on macOS 27.

## Replacement and measurement gate

#103 supplied service command/snapshot test evidence before UI ownership moved.
#104 supplied real OS IPC/lifecycle and exclusive-owner evidence. #105 supplied
fake-client presentation/dispatch checks and the five retained native scenarios.
#106 reconciled every assertion row to committed tests/results, added coverage
for testable gaps without adding native scenarios or app launches, and recorded
the startup behaviour change alongside checks intentionally left below desktop
UI automation (selected-detail and other rendering views across multiple rows
are not asserted natively).
AUTH-1 (revised) and MIG-1 remain explicit proof categories for affected
acceptance. Preserve native issue dependencies #102 → #103 → #104 → #105 → #106
(additional earlier blockers remain recorded).

### Measurement and counts

The original #102 plan proposed measuring baseline and candidate runs locally
with `Scripts/test-ui-in-vm.sh` on Tart’s `macos-golden-gate-xcode:27` image.
That image was not available in the development environment used to verify this
migration, and host native UI execution is disallowed because it terminates a
running Portico Dev and takes over desktop input. Following the #105 maintainer
decision to rely on GitHub’s hosted macOS 26 runners for native UI runs, the
measurements below come read-only from GitHub Actions `Swift` job logs
(`gh run view --job <id> --log`).

Method and scenario app-launch counts (counted from `launch(scenario:)` calls
in `PorticoUITests/PorticoUITests.swift`):

| Suite | UI test methods | Scenario app launches | UI test blob SHA |
| --- | --- | --- | --- |
| Baseline (`63a15de`, `c4db08c`, `6266f94`) | 22 | 46 | `e19da6685920267c2d4182cb9d93c16b7970305d` |
| After #105 (`1639ac7`, `cbc0db7`, `df2f1e3`) | 5 | 9 (U1: 3, U2: 1, U3: 2, U4: 2, U5: 1) | `a658b80ff261d023e31f2afd8b2be586ea6ce37e` |
| After #106 (`91ede1b`, PR #125) | 5 | 9 (U1: 3, U2: 1, U3: 2, U4: 2, U5: 1) | `b6dccb76053eab71f0e3efb9907aafdc05e75f13` |

Three successful `Swift` job samples per suite (XCTest execution time excludes
build and setup; `Swift` job wall time is `startedAt` to `completedAt` and
includes checkout, Ruby/Go/XcodeGen setup, Xcode/Go builds, unit tests, UI
tests, and in post-#105 runs also `Scripts/smoke-test-local-app.sh`):

| Suite | Commit | Run / job | Runner image (OS) | Xcode | UI XCTest exec (no build) | Unit XCTest exec (no build) | `Swift` job wall (includes build/setup) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Baseline (22 methods, 46 launches) | `63a15de` | [51039662425 / 157599752209](https://github.com/chrisbanes/portico/actions/runs/51039662425/job/157599752209) | `macos-26-arm64` `20261215.0569.1` (macOS 26.7.3) | `Xcode_26.3.app` | 398.147 s | 6.472 s (231 tests) | 1086 s (18m 06s) |
| Baseline (22 methods, 46 launches) | `c4db08c` | [43829735765 / 133171913360](https://github.com/chrisbanes/portico/actions/runs/43829735765/job/133171913360) | `macos-26-arm64` `20261102.0473.1` (macOS 26.7.2) | `Xcode_26.3.app` | 408.005 s | 5.953 s (231 tests) | 1049 s (17m 29s) |
| Baseline (22 methods, 46 launches) | `6266f94` | [41199004901 / 124530895580](https://github.com/chrisbanes/portico/actions/runs/41199004901/job/124530895580) | `macos-26-arm64` `20261026.0455.2` (macOS 26.6.2) | `Xcode_26.3.app` | 366.590 s | 5.985 s (231 tests) | 903 s (15m 03s) |
| **Baseline median** | — | — | — | — | **398.147 s** | **5.985 s** | **1049 s (17m 29s)** |
| After #105 (5 methods, 9 launches) | `1639ac7` | [51203320029 / 158151557534](https://github.com/chrisbanes/portico/actions/runs/51203320029/job/158151557534) | `macos-26-arm64` `20261215.0569.1` (macOS 26.7.3) | `Xcode_26.3.app` | 166.484 s | 1.968 s (121 tests) | 933 s (15m 33s) |
| After #105 (5 methods, 9 launches) | `cbc0db7` | [51203745758 / 158188138438](https://github.com/chrisbanes/portico/actions/runs/51203745758/job/158188138438) | `macos-26-arm64` `20261215.0569.1` (macOS 26.7.3) | `Xcode_26.3.app` | 159.144 s | 2.225 s (121 tests) | 876 s (14m 36s) |
| After #105 (5 methods, 9 launches) | `df2f1e3` | [51074181745 / 157783483875](https://github.com/chrisbanes/portico/actions/runs/51074181745/job/157783483875) | `macos-26-arm64` `20261215.0569.1` (macOS 26.7.3) | `Xcode_26.3.app` | 164.926 s | 2.476 s (121 tests) | 1013 s (16m 53s) |
| **After #105 median** | — | — | — | — | **164.926 s** | **2.225 s** | **933 s (15m 33s)** |
| After #106 (5 methods, 9 launches; new assertions) | `91ede1b` | [51220795448 / 158210053400](https://github.com/chrisbanes/portico/actions/runs/51220795448/job/158210053400) | `macos-26-arm64` `20261215.0569.1` (macOS 26.7.3) | `Xcode_26.3.app` | 212.785 s | 2.383 s (121 tests) | 1031 s (17m 11s) |

Conditions and caveats: hosted GitHub runner hardware and load vary between
runs, runner image patch versions differ across the baseline dates, and the
application code and job steps differ between baseline and post-#105 commits
(notably, the post-#105 `Swift` job adds `Scripts/smoke-test-local-app.sh` and
embeds `portico-service` rather than `portico-helper`). No speed claim is made
beyond the observed numbers above. (In runs `51039662425`, `51203320029`, and
`51074181745`, the `Swift` job itself passed while other jobs in the same
workflow run were cancelled or failed: `Legacy guard` was cancelled in
`51039662425`, and `Go` failed in `51203320029` and `51074181745`.) The `91ede1b`
row is a single passing sample for the #106 assertion additions rather than a
three-sample median.
