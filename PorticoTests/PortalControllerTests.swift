import XCTest
@testable import PorticoApplication

/// The C rows of `docs/ui-coverage-migration.md`: what the app shows for each
/// snapshot, and exactly what it sends.
@MainActor
final class PortalControllerTests: XCTestCase {
    private let client = FakeManagementClient()
    private let store = FakePendingRequestStore()
    private let scheduler = FakePorticoScheduler()
    private var opened: [URL] = []
    private var copied: [String] = []
    private var announced: [String] = []
    private lazy var controller = makeController()

    private let first = ServicePortal.fixture(name: "first")
    private let second = ServicePortal.fixture(name: "second", state: .connecting)

    private func makeController(_ client: FakeManagementClient? = nil) -> PortalController {
        let controller = makePortalController(
            client ?? self.client,
            store: store,
            scheduler: scheduler,
            copyText: { [weak self] in self?.copied.append($0) },
            announce: { [weak self] in self?.announced.append($0) },
            openURL: { [weak self] in self?.opened.append($0) }
        )
        controller.connect()
        return controller
    }

    private func start(_ snapshot: ServiceSnapshot) {
        _ = controller
        client.connect(snapshot)
    }

    private func push(_ snapshot: ServiceSnapshot) { client.onEvent?(.snapshot(snapshot)) }

    private func fillDraft(_ name: String = "demo", port: String = "3000") {
        controller.portalName = name
        controller.localAppPort = port
    }

    private func portal(_ id: UUID) -> ServicePortal { controller.portals.first { $0.id == id }! }

    // MARK: Overview and creation

    func testFirstRunGuidanceAndEntryPoints() {
        XCTAssertFalse(controller.isLoaded)
        XCTAssertFalse(controller.invitesFirstPortal)
        start(.fixture(logging: .undecided, offer: .notOffered, suffix: nil))
        XCTAssertEqual(controller.serviceStatus, .awaitingLoggingChoice)
        fillDraft()
        XCTAssertNil(controller.addPortal())
        XCTAssertEqual(client.sent, [])
        XCTAssertEqual(controller.message, "Choose an operational-support logging setting before adding a Portal.")
        XCTAssertFalse(controller.actionAvailability().addPortal)

        for choice in [OperationalLoggingPreference.enabled, .disabled] {
            let client = FakeManagementClient()
            let controller = makeController(client)
            client.connect(.fixture(logging: .undecided, offer: .notOffered, suffix: nil))
            XCTAssertFalse(controller.invitesFirstPortal)
            controller.setOperationalLogging(choice)
            XCTAssertEqual(client.mutations, [.setOperationalLogging(choice)])
            client.onEvent?(.snapshot(.fixture(sequence: 2, revision: 2, logging: choice, offer: .notOffered, suffix: nil)))
            client.accept(revision: 2)
            XCTAssertTrue(controller.invitesFirstPortal)
            controller.portalName = "demo"
            controller.localAppPort = "3000"
            XCTAssertTrue(controller.actionAvailability().addPortal)

            client.onEvent?(.snapshot(.fixture(sequence: 3, revision: 3, logging: choice, portals: [first])))
            XCTAssertFalse(controller.invitesFirstPortal)
        }
    }

    func testCreationDraftLifecycle() {
        start(.fixture())
        XCTAssertFalse(controller.actionAvailability().addPortal)
        fillDraft()
        XCTAssertTrue(controller.actionAvailability().addPortal)
        controller.discardPortalDraft()
        XCTAssertEqual(controller.portalName + controller.localAppPort, "")
        XCTAssertEqual(client.sent, [], "a draft is never sent")

        // Pending: one request, sheet disabled, draft kept.
        fillDraft()
        XCTAssertNil(controller.addPortal())
        XCTAssertTrue(controller.isCreatingPortal)
        controller.addPortal()
        XCTAssertEqual(client.mutations, [.createPortal(name: "demo", destination: .localApp(port: 3000), publicAccess: .private)])

        // Rejected: the draft and sheet stay.
        client.reply(.rejected(ManagementError(code: .invalidRequest, field: "name")))
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertEqual(controller.portalName, "demo")
        XCTAssertNotNil(controller.portalCreationError)
        XCTAssertNil(controller.creationResult)
        XCTAssertEqual(store.requests, [])

        // Accepted: selection waits for the snapshot that has the Portal.
        controller.addPortal()
        let created = ServicePortal.fixture(name: "demo", state: .authenticating)
        client.accept(revision: 2, portalID: created.id)
        XCTAssertNil(controller.creationResult)
        XCTAssertTrue(controller.isCreatingPortal)
        XCTAssertFalse(controller.actionAvailability().addPortal)
        push(.fixture(sequence: 2, revision: 2, portals: [created]))
        XCTAssertEqual(controller.creationResult, .created(created.id))
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertEqual(controller.portalName, "")
    }

    func testRemoteAppCreation() {
        start(.fixture())
        controller.creationKind = .remoteApp
        controller.portalName = "wiki"
        controller.remoteAppHost = "App.example.com"
        controller.remoteAppPort = "443"
        XCTAssertNil(controller.addPortal())
        let destination = PortalDestination.remoteApp(scheme: .https, host: "app.example.com", port: 443)
        XCTAssertEqual(client.mutations, [.createPortal(name: "wiki", destination: destination, publicAccess: .private)])

        let created = ServicePortal.fixture(name: "wiki", destination: destination, state: .authenticating)
        push(.fixture(sequence: 2, revision: 2, portals: [created]))
        client.accept(revision: 2, portalID: created.id)
        XCTAssertEqual(controller.creationResult, .created(created.id), "the sheet opens the new Portal")
        XCTAssertEqual(portal(created.id).destination, destination)
        XCTAssertEqual(controller.creationKind, .localApp)
        XCTAssertEqual(controller.remoteAppHost + controller.remoteAppPort, "")
    }

    func testLosingTheServiceAfterTheReceiptFinishesTheCreation() {
        start(.fixture())
        fillDraft()
        controller.addPortal()
        client.accept(revision: 2, portalID: first.id)
        XCTAssertTrue(controller.isCreatingPortal)
        client.drop()
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertEqual(controller.creationResult, .created(first.id))
        XCTAssertEqual(controller.pendingRequestNotices, [])

        client.connect(.fixture(epoch: "b", revision: 2, portals: [first]))
        XCTAssertEqual(controller.creationResult, .created(first.id))
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertTrue(controller.actionAvailability(for: first).stop)
    }

    func testDiscoveryDraftBackCancelAndCommit() {
        start(.fixture())
        let candidate = LocalAppCandidatePayload(localAppPort: 9342, processLabel: "node", suggestedPortalName: "detected")
        client.discoveries[0](.success([candidate]))
        XCTAssertEqual(controller.localApps, [candidate])
        XCTAssertEqual(controller.portalName + controller.localAppPort, "")

        controller.selectLocalApp(candidate)
        XCTAssertEqual(controller.localAppPort, "9342")
        XCTAssertEqual(controller.portalName, "detected")
        controller.portalName = "mine"
        controller.localAppPort = "4321"
        controller.refreshLocalApps()
        XCTAssertTrue(controller.isRefreshingLocalApps)
        client.discoveries[1](.failure(.service(ManagementError(code: .runtimeUnavailable, retryable: true))))
        XCTAssertEqual(controller.localAppsMessage, "Local Apps could not be refreshed.")
        XCTAssertEqual(controller.portalName, "mine")

        controller.addPortal()
        XCTAssertEqual(client.mutations, [.createPortal(name: "mine", destination: .localApp(port: 4321), publicAccess: .private)])

        // A discarded draft ignores an answer that was still on its way.
        client.reply(.rejected(ManagementError(code: .capacityExceeded)))
        controller.refreshLocalApps()
        controller.discardPortalDraft()
        client.discoveries[2](.success([candidate]))
        XCTAssertEqual(controller.localApps, [])
        XCTAssertEqual(client.sent.count, 1)
    }

    func testDestinationErrorsAndSubmit() {
        start(.fixture(portals: [first]))
        for (name, port, error) in [("Bad Name", "1", PortalValidationError.invalidName), ("ok", "0", .invalidPort)] {
            fillDraft(name, port: port)
            XCTAssertEqual(controller.addPortal(), error)
        }
        controller.creationKind = .remoteApp
        controller.remoteAppHost = "localhost"
        controller.remoteAppPort = "443"
        XCTAssertEqual(controller.addPortal(), .invalidRemoteHost)
        XCTAssertNotNil(controller.portalCreationError)

        controller.updateDestination(id: first.id, edit: PortalDestinationEdit(kind: .localApp, localAppPort: "0"))
        XCTAssertEqual(controller.message, "Enter valid destination details.")
        XCTAssertEqual(client.sent, [])
    }

    // MARK: Projection

    func testSidebarOrderingSelectionAndRoutes() {
        start(.fixture(portals: [first, second]))
        XCTAssertEqual(controller.portals.map(\.id), [first.id, second.id])
        let states = controller.portals.map {
            PortalPresentation(portal: $0, isStale: controller.isStale($0)).sidebarState
        }
        XCTAssertEqual(states, ["Online", "Connecting"])
        push(.fixture(sequence: 2, portals: [second, first]))
        XCTAssertEqual(controller.portals.map(\.name), ["second", "first"], "the service decides the order")
    }

    func testDurableRecordProjection() {
        let removing = ServicePortal.fixture(name: "removing", lifecycle: .pendingRemoval, state: nil, removalAssignedName: "removing-1")
        let rejected = ServicePortal.fixture(name: "rejected", lifecycle: .pendingTailnetRejection, state: nil)
        start(.fixture(portals: [first, removing, rejected]))
        XCTAssertEqual(controller.portals.map(\.name), ["first", "removing", "rejected"])
        XCTAssertEqual(controller.pendingRemovalPortals, [removing])
        XCTAssertEqual(controller.pendingPortals, [rejected])
        XCTAssertEqual(
            controller.portals.map { PortalPresentation(portal: $0, isStale: false).sidebarState },
            ["Online", "Removing", "Cleanup in progress"]
        )
        XCTAssertTrue(controller.pendingRemovalWarningText(for: removing).contains("“removing-1”"))
        XCTAssertTrue(controller.pendingWarningText(for: rejected).contains("rejected"))
        XCTAssertTrue(controller.requiresAttention)
    }

    func testPortalFactsFreshnessAndEffects() {
        let stale = ServicePortal.fixture(name: "stale", freshness: .lastKnown)
        let authenticating = ServicePortal.fixture(name: "auth", state: .authenticating)
        let staleAuthenticating = ServicePortal.fixture(name: "stale-auth", state: .authenticating, freshness: .lastKnown)
        let approval = ServicePortal.fixture(name: "approval", state: .awaitingApproval)
        let failed = ServicePortal.fixture(name: "failed", state: nil, problem: .startFailed)
        let all = [first, stale, authenticating, staleAuthenticating, approval, failed]
        start(.fixture(portals: all))

        XCTAssertEqual(all.map(controller.isStale), [false, true, false, true, false, false])
        XCTAssertEqual(all.map { controller.actionAvailability(for: $0).copyPortalURL }, [true, true, true, true, true, false])
        XCTAssertEqual(all.map { controller.actionAvailability(for: $0).authenticate }, [false, false, true, false, false, false])
        XCTAssertEqual(all.map { controller.actionAvailability(for: $0).openPortalURL }, [true, false, false, false, false, false])
        XCTAssertEqual(
            all.map { PortalPresentation(portal: $0, isStale: controller.isStale($0)).tailscaleState },
            [
                "Online",
                "Online — Last Known",
                "Authentication required",
                "Authentication required — Last Known",
                "Awaiting approval",
                "Unknown",
            ]
        )
        XCTAssertEqual(PortalPresentation(portal: first, isStale: false).portalURLLabel, "Portal URL")
        XCTAssertEqual(PortalPresentation(portal: stale, isStale: true).portalURLLabel, "Portal URL — Last Known")
        XCTAssertEqual(controller.message, "Some Portals could not be reconciled.")

        all.forEach { controller.copyPortalURL(id: $0.id) }
        XCTAssertEqual(copied.count, 5)
        all.forEach { controller.openPortalURL(id: $0.id) }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://first-1.example.ts.net"])
        controller.authenticate(id: staleAuthenticating.id)
        controller.authenticate(id: approval.id)
        XCTAssertEqual(client.sent, [])
    }

    func testDisconnectionKeepsFactsAsStaleAndSendsNothing() {
        let removing = ServicePortal.fixture(name: "removing", lifecycle: .pendingRemoval, state: nil, problem: .removalFailed)
        start(.fixture(portals: [first, removing]))
        client.drop()

        XCTAssertEqual(controller.serviceStatus, .connecting)
        XCTAssertEqual(controller.portals, [first, removing])
        XCTAssertTrue(controller.isStale(first))
        controller.stopPortal(id: first.id)
        controller.startPortal(id: first.id)
        controller.removePortal(id: first.id)
        controller.retryRemoval(id: removing.id)
        controller.updateDestination(id: first.id, edit: PortalDestinationEdit(kind: .localApp, localAppPort: "9"))
        controller.setOperationalLogging(.disabled)
        controller.resetTailnet(confirmed: true)
        controller.openPortalURL(id: first.id)
        fillDraft()
        controller.addPortal()
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertFalse(controller.commitLaunchAtLoginOffer(.accepted))
        XCTAssertEqual(client.sent, [])
        XCTAssertEqual(opened, [])
        controller.copyPortalURL(id: first.id)
        XCTAssertEqual(copied, ["https://first-1.example.ts.net"])
    }

    func testOnlyNewerSnapshotsOfThisConnectionAreShown() {
        start(.fixture(epoch: "a", sequence: 5, portals: [first]))
        push(.fixture(epoch: "a", sequence: 5))
        push(.fixture(epoch: "a", sequence: 4))
        push(.fixture(epoch: "b", sequence: 9))
        XCTAssertEqual(controller.portals, [first])
        push(.fixture(epoch: "a", sequence: 6, portals: [second]))
        XCTAssertEqual(controller.portals, [second])

        client.drop()
        client.connect(.fixture(epoch: "b", sequence: 1, portals: [first]))
        XCTAssertEqual(controller.portals, [first], "a restarted service counts from the beginning")
    }

    // MARK: Portal commands

    func testSelectionDraftIsolationAndDiagnosticsDispatch() {
        let stopped = ServicePortal.fixture(name: "stopped", desiredState: .stopped, state: .stopped)
        start(.fixture(revision: 7, portals: [first, stopped]))
        controller.stopPortal(id: first.id)
        XCTAssertEqual(client.mutations, [.setDesiredState(portalID: first.id, state: .stopped)])
        XCTAssertEqual(client.sent[0].expectedRevision, 7)

        // Nothing else goes out until the outcome is known and visible.
        XCTAssertFalse(controller.actionAvailability(for: first).stop)
        controller.stopPortal(id: first.id)
        controller.startPortal(id: stopped.id)
        XCTAssertEqual(client.sent.count, 1)
        client.accept(revision: 8)
        controller.startPortal(id: stopped.id)
        XCTAssertEqual(client.sent.count, 1)
        push(.fixture(sequence: 2, revision: 8, portals: [first, stopped]))
        controller.startPortal(id: stopped.id)
        XCTAssertEqual(client.mutations.last, .setDesiredState(portalID: stopped.id, state: .enabled))
        XCTAssertEqual(client.sent[1].expectedRevision, 8)
        XCTAssertNotEqual(client.sent[0].requestID, client.sent[1].requestID)

        controller.refreshDiagnostics()
        client.diagnosticsReplies[0](.success("From the service"))
        XCTAssertTrue(controller.diagnosticReport().contains("From the service"))
        controller.copyDiagnosticReport()
        XCTAssertEqual(copied, [controller.diagnosticReport()])
        client.drop()
        XCTAssertFalse(controller.diagnosticReport().contains("From the service"))
    }

    func testDestinationDraftRebasesOnSnapshot() {
        start(.fixture(portals: [first]))
        let edit = PortalDestinationEdit(kind: .localApp, localAppPort: "8081")
        XCTAssertTrue(controller.actionAvailability(for: first, editedDestination: edit).editDestination)
        controller.updateDestination(id: first.id, edit: edit)
        XCTAssertEqual(client.mutations, [.setDestination(portalID: first.id, destination: .localApp(port: 8081))])
        XCTAssertEqual(portal(first.id).destination, .localApp(port: 8080), "an accepted change shows only once a snapshot has it")

        client.accept(revision: 2)
        var moved = first
        moved.destination = .localApp(port: 8081)
        push(.fixture(sequence: 2, revision: 2, portals: [moved]))
        XCTAssertEqual(PortalDestinationEdit(destination: portal(first.id).destination), edit)
        XCTAssertFalse(controller.actionAvailability(for: moved, editedDestination: edit).editDestination)
        controller.updateDestination(id: first.id, edit: edit)
        XCTAssertEqual(client.sent.count, 1, "an unchanged destination is not sent")
    }

    func testDestinationEditorKinds() {
        let remote = PortalDestination.remoteApp(scheme: .https, host: "app.example.com", port: 443)
        let remotePortal = ServicePortal.fixture(name: "remote", destination: remote)
        let published = ServicePortal.fixture(name: "public", publicAccess: .public)
        start(.fixture(portals: [first, remotePortal, published]))
        let remoteEdit = PortalDestinationEdit(kind: .remoteApp, remoteAppHost: "APP.example.com", remoteAppPort: "443")

        controller.updateDestination(id: published.id, edit: remoteEdit)
        XCTAssertEqual(controller.message, "Make this Portal private before choosing a Remote App.")
        XCTAssertEqual(client.sent, [])

        controller.updateDestination(id: published.id, edit: PortalDestinationEdit(kind: .localApp, localAppPort: "8081"))
        client.accept(revision: 2)
        var publishedMoved = published
        publishedMoved.destination = .localApp(port: 8081)
        push(.fixture(sequence: 2, revision: 2, portals: [first, remotePortal, publishedMoved]))
        XCTAssertEqual(portal(published.id).destination, .localApp(port: 8081))

        controller.updateDestination(id: first.id, edit: remoteEdit)
        client.accept(revision: 3)
        var firstAsRemote = first
        firstAsRemote.destination = remote
        push(.fixture(sequence: 3, revision: 3, portals: [firstAsRemote, remotePortal, publishedMoved]))
        XCTAssertEqual(PortalDestinationEdit(destination: portal(first.id).destination).kind, .remoteApp)
        XCTAssertTrue(controller.actionAvailability(for: portal(first.id)).stop)

        controller.updateDestination(id: remotePortal.id, edit: PortalDestinationEdit(kind: .localApp, localAppPort: "80"))
        client.accept(revision: 4)
        var remoteAsLocal = remotePortal
        remoteAsLocal.destination = .localApp(port: 80)
        remoteAsLocal.desiredState = .stopped
        remoteAsLocal.connection?.state = .stopped
        push(.fixture(sequence: 4, revision: 4, portals: [firstAsRemote, remoteAsLocal, publishedMoved]))
        XCTAssertEqual(PortalDestinationEdit(destination: portal(remotePortal.id).destination).kind, .localApp)
        XCTAssertTrue(controller.actionAvailability(for: portal(remotePortal.id)).start)

        XCTAssertEqual(client.mutations, [
            .setDestination(portalID: published.id, destination: .localApp(port: 8081)),
            .setDestination(portalID: first.id, destination: remote),
            .setDestination(portalID: remotePortal.id, destination: .localApp(port: 80)),
        ])
    }

    func testRemovalPresentationAndDispatch() {
        start(.fixture(portals: [first, second]))
        XCTAssertTrue(controller.removalWarningText(for: first).contains("“first-1”"))
        XCTAssertEqual(client.sent, [], "showing or cancelling the warning sends nothing")

        controller.removePortal(id: first.id)
        XCTAssertEqual(client.mutations, [.removePortal(portalID: first.id)])
        var removing = ServicePortal.fixture(id: first.id, name: "first", lifecycle: .pendingRemoval, state: nil, removalAssignedName: "first-1")
        push(.fixture(sequence: 2, revision: 2, portals: [removing, second]))
        client.accept(revision: 2)
        XCTAssertFalse(controller.actionAvailability(for: removing).retryRemoval)
        XCTAssertEqual(controller.removalNotices, [])

        removing = .fixture(id: first.id, name: "first", lifecycle: .pendingRemoval, state: nil, problem: .removalFailed, removalAssignedName: "first-1")
        push(.fixture(sequence: 3, revision: 2, portals: [removing, second]))
        XCTAssertEqual(controller.message, "Portal removal could not be completed. Retry when ready.")
        XCTAssertEqual(announced.last, "Portal removal failed.")
        controller.retryRemoval(id: first.id)
        XCTAssertEqual(client.mutations.last, .retryRemoval(portalID: first.id))
        client.accept(revision: 2)

        push(.fixture(sequence: 4, revision: 3, portals: [second]))
        XCTAssertEqual(controller.removalNotices, [PortalRemovalNotice(id: first.id, portalName: "first", assignedName: "first-1")])
        XCTAssertEqual(announced.last, "Portal removal completed.")
        XCTAssertNil(controller.message)
        XCTAssertTrue(controller.hasRecovery)
        controller.dismissRemovalNotice(id: first.id)
        XCTAssertEqual(controller.removalNotices, [])
        XCTAssertEqual(client.sent.count, 2)

        // A rejected Portal has its own durable alert, not a removal notice.
        push(.fixture(sequence: 5, revision: 4))
        XCTAssertEqual(controller.removalNotices, [])
    }

    func testRemovalFinishedWhileDisconnectedStillShowsItsNotice() {
        start(.fixture(portals: [first]))
        controller.removePortal(id: first.id)
        client.drop()
        client.connect(.fixture(epoch: "b", revision: 3))
        XCTAssertEqual(controller.removalNotices.map(\.assignedName), ["first-1"])
    }

    func testOverviewRecoveryAndResetDispatch() {
        let alert = InstallationAlert(
            id: UUID(), kind: .crossTailnetRejection, portalName: "old", assignedName: "old-1",
            expectedMagicDNSSuffix: "a.ts.net", rejectedMagicDNSSuffix: "b.ts.net", createdAt: Date()
        )
        start(.fixture(alerts: [alert]))
        XCTAssertTrue(controller.canResetTailnet && controller.hasRecovery)
        let warning = controller.completedWarningText(for: alert)
        for fact in ["old-1", "a.ts.net", "b.ts.net"] { XCTAssertTrue(warning.contains(fact)) }

        controller.dismissAlert(id: UUID())
        controller.resetTailnet(confirmed: false)
        XCTAssertEqual(client.sent, [])
        controller.dismissAlert(id: alert.id)
        client.accept(revision: 1)
        controller.resetTailnet(confirmed: true)
        XCTAssertEqual(client.mutations, [.dismissAlert(alertID: alert.id), .resetTailnet])
        client.accept(revision: 1)

        push(.fixture(sequence: 2, portals: [first]))
        XCTAssertFalse(controller.canResetTailnet)
        controller.resetTailnet(confirmed: true)
        XCTAssertEqual(client.sent.count, 2)
    }

    // MARK: Public Access

    func testMakePublicNeedsTheConfirmedWarningAndIsSentOnce() {
        start(.fixture(portals: [first, second]))
        XCTAssertEqual(client.sent, [], "showing or cancelling the warning sends nothing")

        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        controller.makePublic(id: second.id, confirmedDestination: second.destination)
        XCTAssertEqual(client.mutations, [.setPublicAccess(portalID: first.id, publicAccess: .public)])

        client.accept(revision: 2)
        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        XCTAssertEqual(client.sent.count, 1, "accepted, but no snapshot shows it yet")
        let published = ServicePortal.fixture(id: first.id, name: "first", publicAccess: .public, publicAccessStatus: .publishing)
        push(.fixture(sequence: 2, revision: 2, portals: [published, second]))
        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        XCTAssertEqual(client.sent.count, 1)
    }

    func testMakePublicIsRefusedForADestinationTheWarningWasNotAbout() {
        start(.fixture(portals: [first]))
        let warnedAbout = first.destination
        var moved = first
        moved.destination = .localApp(port: 8081)
        push(.fixture(sequence: 2, revision: 2, portals: [moved]))
        controller.makePublic(id: first.id, confirmedDestination: warnedAbout)
        XCTAssertEqual(client.sent, [])

        controller.makePublic(id: first.id, confirmedDestination: moved.destination)
        XCTAssertEqual(client.mutations, [.setPublicAccess(portalID: first.id, publicAccess: .public)])
    }

    func testMakePublicIsRefusedWhereItCannotApply() {
        let remote = ServicePortal.fixture(
            name: "remote", destination: .remoteApp(scheme: .https, host: "app.example.com", port: 443)
        )
        var unhinted = ServicePortal.fixture(name: "unhinted")
        unhinted.availability = [:]
        start(.fixture(portals: [remote, first]))
        controller.makePublic(id: remote.id, confirmedDestination: remote.destination)
        controller.makePublic(id: UUID(), confirmedDestination: first.destination)
        var snapshot = ServiceSnapshot.fixture(sequence: 2)
        snapshot.portals = [unhinted, first]
        push(snapshot)
        controller.makePublic(id: unhinted.id, confirmedDestination: unhinted.destination)
        XCTAssertEqual(client.sent, [])

        // An unknown outcome blocks this Portal, and a lost service blocks them all.
        controller.stopPortal(id: first.id)
        client.reply(.uncertain)
        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        XCTAssertEqual(client.sent.count, 1)
        client.drop()
        controller.makePublic(id: first.id, confirmedDestination: first.destination)
        XCTAssertEqual(client.sent.count, 1)
    }

    func testMakePrivateNeedsNoConfirmation() {
        let published = ServicePortal.fixture(publicAccess: .public, publicAccessStatus: .enabled)
        start(.fixture(portals: [first, published]))
        controller.makePrivate(id: first.id)
        XCTAssertEqual(client.sent, [])
        controller.makePrivate(id: published.id)
        XCTAssertEqual(client.mutations, [.setPublicAccess(portalID: published.id, publicAccess: .private)])
    }

    func testRetryPublicAccessOnlyWhenBlockedAndOnlyOnRequest() {
        func published(_ status: PortalPublicAccessStatus) -> ServicePortal {
            .fixture(id: first.id, name: "first", publicAccess: .public, publicAccessStatus: status)
        }
        start(.fixture(portals: [published(.enabled)]))
        controller.retryPublicAccess(id: first.id)
        XCTAssertEqual(client.sent, [])

        push(.fixture(sequence: 2, portals: [published(.blocked)]))
        XCTAssertEqual(client.sent, [])
        controller.retryPublicAccess(id: first.id)
        XCTAssertEqual(client.mutations, [.retryPublicAccess(portalID: first.id)])
        client.accept(revision: 1)
        push(.fixture(sequence: 3, portals: [published(.publishing)]))
        push(.fixture(sequence: 4, portals: [published(.blocked)]))
        XCTAssertEqual(client.sent.count, 1, "another block is not another attempt")
        XCTAssertEqual(scheduler.pendingDelays, [])
    }

    func testPublicAccessFailuresUseFixedText() {
        let blocked = ServicePortal.fixture(name: "blocked", publicAccess: .public, publicAccessStatus: .blocked)
        let actions: [(send: (PortalController) -> Void, failure: String, subject: String)] = [
            ({ [first] in $0.makePublic(id: first.id, confirmedDestination: first.destination) }, "Public Access could not be changed.", "making Portal “first” public"),
            ({ $0.makePrivate(id: blocked.id) }, "Public Access could not be changed.", "making Portal “blocked” private"),
            ({ $0.retryPublicAccess(id: blocked.id) }, "Public Access could not be retried.", "retrying Public Access for Portal “blocked”"),
        ]
        for action in actions {
            let client = FakeManagementClient()
            let controller = makePortalController(client)
            controller.connect()
            client.connect(.fixture(portals: [first, blocked]))

            action.send(controller)
            client.reply(.rejected(ManagementError(code: .notAvailable, field: "raw-detail")))
            XCTAssertEqual(controller.message, action.failure)
            action.send(controller)
            client.reply(.rejected(ManagementError(code: .revisionConflict, field: "raw-detail")))
            XCTAssertEqual(
                controller.message,
                "Something else changed first, so this was not done. Review the current state and try again."
            )
            action.send(controller)
            client.reply(.uncertain)
            XCTAssertEqual(controller.pendingRequestNotices.map(\.text), [
                "Portico does not know yet whether \(action.subject) took effect. It will check with the background service.",
            ])
        }
    }

    func testPublicAccessOutcomeIsAnnouncedOncePerChange() {
        let secondID = UUID()
        func push(
            _ sequence: UInt64,
            _ portals: [ServicePortal]
        ) {
            self.push(.fixture(sequence: sequence, portals: portals))
        }
        func firstPortal(
            _ publicAccess: PortalPublicAccess,
            _ status: PortalPublicAccessStatus?,
            _ freshness: PortalConnection.Freshness = .current,
            desiredState: PortalDesiredState = .enabled,
            state: PortalTailscaleState = .online
        ) -> ServicePortal {
            .fixture(
                id: first.id,
                name: "first",
                publicAccess: publicAccess,
                desiredState: desiredState,
                state: state,
                publicAccessStatus: status,
                freshness: freshness
            )
        }
        func outcomes() -> [String] { announced.filter { $0.hasPrefix("Public Access") } }
        start(.fixture(portals: [firstPortal(.public, .blocked)]))
        XCTAssertEqual(outcomes(), [], "already blocked before launch")
        push(2, [firstPortal(.public, .blocked)])
        XCTAssertEqual(outcomes(), [])
        push(3, [firstPortal(.public, .publishing)])
        XCTAssertEqual(outcomes(), ["Public Access publishing for Portal “first”."])
        push(4, [firstPortal(.public, .enabled)])
        push(5, [firstPortal(.public, .enabled)])
        XCTAssertEqual(outcomes(), [
            "Public Access publishing for Portal “first”.",
            "Public Access enabled for Portal “first”.",
        ])
        push(6, [firstPortal(.public, .blocked)])
        XCTAssertEqual(outcomes(), [
            "Public Access publishing for Portal “first”.",
            "Public Access enabled for Portal “first”.",
            "Public Access blocked for Portal “first”.",
        ])
        push(7, [firstPortal(.public, .enabled, .lastKnown)])
        push(8, [firstPortal(.public, .blocked, .lastKnown)])
        XCTAssertEqual(outcomes().count, 3, "remembered facts are not news")
        // Make Private: Turning off (.private + .enabled) is not announced, then .off is announced.
        push(9, [firstPortal(.private, .enabled)])
        XCTAssertEqual(outcomes().count, 3, "turning off a private Portal must not announce enabled")
        push(10, [firstPortal(.private, .off)])
        XCTAssertEqual(outcomes(), [
            "Public Access publishing for Portal “first”.",
            "Public Access enabled for Portal “first”.",
            "Public Access blocked for Portal “first”.",
            "Public Access off for Portal “first”.",
        ])
        // Stop on a public Enabled Portal sets status to off and freshness to lastKnown: Off must still announce.
        push(11, [firstPortal(.public, .enabled)])
        push(12, [firstPortal(.public, .off, .lastKnown, desiredState: .stopped, state: .stopped)])
        XCTAssertEqual(outcomes(), [
            "Public Access publishing for Portal “first”.",
            "Public Access enabled for Portal “first”.",
            "Public Access blocked for Portal “first”.",
            "Public Access off for Portal “first”.",
            "Public Access enabled for Portal “first”.",
            "Public Access off for Portal “first”.",
        ])
        // A new private Portal first reporting off is not news.
        let newPrivateNoStatus = ServicePortal.fixture(
            id: secondID, name: "second", publicAccess: .private, publicAccessStatus: nil
        )
        let newPrivateOff = ServicePortal.fixture(
            id: secondID, name: "second", publicAccess: .private, publicAccessStatus: .off
        )
        push(13, [firstPortal(.public, .off, .lastKnown, desiredState: .stopped, state: .stopped), newPrivateNoStatus])
        push(14, [firstPortal(.public, .off, .lastKnown, desiredState: .stopped, state: .stopped), newPrivateOff])
        XCTAssertEqual(outcomes().count, 6, "a new private Portal first reporting off is not news")

        // Sequence A: enabled -> no connection facts (reconnect) -> off/current with state error announces off once.
        push(15, [firstPortal(.public, .enabled)])
        push(16, [.fixture(id: first.id, name: "first", publicAccess: .public, state: nil)])
        push(17, [firstPortal(.public, .off, .current, state: .error)])
        XCTAssertEqual(outcomes().suffix(2), [
            "Public Access enabled for Portal “first”.",
            "Public Access off for Portal “first”.",
        ])

        // Service restart: enabled -> no connection facts -> enabled announces nothing.
        push(18, [firstPortal(.public, .enabled)])
        let countBeforeRestart = outcomes().count
        push(19, [.fixture(id: first.id, name: "first", publicAccess: .public, state: nil)])
        push(20, [firstPortal(.public, .enabled)])
        XCTAssertEqual(outcomes().count, countBeforeRestart, "reconnecting to the same enabled status is not news")

        // Sequence B: private/off/lastKnown -> public/publishing/lastKnown -> public/publishing/current announces publishing once.
        push(21, [firstPortal(.private, .off, .lastKnown)])
        let countBeforePublish = outcomes().count
        push(22, [firstPortal(.public, .publishing, .lastKnown)])
        XCTAssertEqual(outcomes().count, countBeforePublish, "lastKnown publishing is ignored")
        push(23, [firstPortal(.public, .publishing, .current)])
        XCTAssertEqual(outcomes().count, countBeforePublish + 1)
        XCTAssertEqual(outcomes().last, "Public Access publishing for Portal “first”.")

        // Controller-level history wiring: Public Access mode and status reach diagnosticReport().
        let report = controller.diagnosticReport()
        XCTAssertTrue(report.contains("Portal first: desired enabled, Tailscale online, Public Access public (enabled)"), report)
        XCTAssertTrue(report.contains("Portal first: desired enabled, Tailscale online, Public Access private (off)"), report)
    }

    // MARK: Compact menu

    func testCompactMenuProjection() {
        let cases: [(ServicePortal, PortalActionAvailability.CompactAction?, String)] = [
            (.fixture(), .openPortalURL, "Online • Enabled • Reachable"),
            (.fixture(desiredState: .stopped, state: .stopped), .start, "Stopped • Stopped • Reachable"),
            (.fixture(state: .authenticating), .authenticate, "Authentication required • Enabled • Reachable"),
            (.fixture(freshness: .lastKnown), nil, "Online — Last Known • Enabled • Reachable"),
            (.fixture(state: .awaitingApproval), nil, "Awaiting approval • Enabled • Reachable"),
            (
                .fixture(publicAccess: .public, publicAccessStatus: .enabled), .openPortalURL,
                "Online • Enabled • Reachable • Public — Enabled"
            ),
            (.fixture(lifecycle: .pendingRemoval, state: nil), nil, "Removing"),
            (.fixture(lifecycle: .pendingRemoval, state: nil, problem: .removalFailed), nil, "Removing"),
            (.fixture(lifecycle: .pendingTailnetRejection, state: nil), nil, "Cleanup in progress"),
        ]
        start(.fixture(portals: cases.map(\.0)))
        for (portal, action, state) in cases {
            XCTAssertEqual(controller.actionAvailability(for: portal).compactAction, action, state)
            XCTAssertEqual(PortalPresentation(portal: portal, isStale: controller.isStale(portal)).compactState, state)
        }
        controller.startPortal(id: cases[1].0.id)
        XCTAssertEqual(client.mutations, [.setDesiredState(portalID: cases[1].0.id, state: .enabled)])
    }

    func testCompactCommandsAndAttention() {
        start(.fixture(portals: [first]))
        XCTAssertFalse(controller.requiresAttention)
        let alert = InstallationAlert(
            id: UUID(), kind: .crossTailnetRejection, portalName: "old", assignedName: "old-1",
            expectedMagicDNSSuffix: "a.ts.net", rejectedMagicDNSSuffix: "b.ts.net", createdAt: Date()
        )
        let attention: [ServiceSnapshot] = [
            .fixture(sequence: 2, runtime: .unavailable, portals: [first]),
            .fixture(sequence: 4, portals: [.fixture(lifecycle: .pendingRemoval)]),
            .fixture(sequence: 6, portals: [.fixture(lifecycle: .pendingTailnetRejection)]),
            .fixture(sequence: 8, portals: [.fixture(lifecycle: .pendingRemoval, problem: .removalFailed)]),
            .fixture(sequence: 10, alerts: [alert], portals: [first]),
        ]
        for snapshot in attention {
            push(snapshot)
            XCTAssertTrue(controller.requiresAttention)
            var calm = snapshot
            calm.sequence += 1
            calm.alerts = []
            calm.portals = [first]
            calm.service.runtime = .running
            push(calm)
            controller.removalNotices.forEach { controller.dismissRemovalNotice(id: $0.id) }
            XCTAssertFalse(controller.requiresAttention)
        }
    }

    // MARK: Startup and service state

    func testStartupPresentationDecisions() {
        func opens(_ snapshot: ServiceSnapshot, brandNew: Bool = true) -> Bool {
            StartupPresentation.opensManagementWindow(for: snapshot, isBrandNewInstall: brandNew)
        }
        XCTAssertTrue(opens(.fixture(logging: .undecided)))
        XCTAssertFalse(opens(.fixture(logging: .undecided), brandNew: false), "existing state, logging undecided")
        XCTAssertFalse(opens(.fixture()))
        XCTAssertFalse(opens(.fixture(portals: [first])))
        XCTAssertFalse(opens(.fixture(logging: .undecided, portals: [first])))

        var firstSnapshots = 0
        controller.onFirstSnapshot = { _ in firstSnapshots += 1 }
        client.connect(.fixture(logging: .undecided))
        push(.fixture(sequence: 2, logging: .undecided))
        client.drop()
        client.connect(.fixture(epoch: "b", logging: .undecided))
        XCTAssertEqual(firstSnapshots, 1)

        // A startup failure never auto-opens the overview, even when undecided and empty.
        let failedClient = FakeManagementClient()
        let failedController = makeController(failedClient)
        var failedFirstSnapshots = 0
        failedController.onFirstSnapshot = { _ in failedFirstSnapshots += 1 }
        var failure = ServiceSnapshot.fixture(sequence: 0, runtime: .unavailable, logging: .undecided)
        failure.service.startupFailure = .persistenceUnavailable
        failure.availability = [:]
        failedClient.connect(failure)
        XCTAssertEqual(failedFirstSnapshots, 0)
        XCTAssertTrue(failedController.requiresAttention)
        XCTAssertFalse(failedController.invitesFirstPortal)
    }

    func testPersistenceFailureRouting() {
        for code in [ManagementErrorCode.unsupportedState, .persistenceUnavailable] {
            let client = FakeManagementClient()
            let controller = makeController(client)
            var failure = ServiceSnapshot.fixture(sequence: 0, runtime: .unavailable, logging: .undecided)
            failure.service.startupFailure = code
            failure.availability = [:]
            client.connect(failure)

            XCTAssertEqual(controller.serviceStatus, .startupFailed)
            XCTAssertEqual(controller.serviceStatus.title, "Saved configuration unavailable")
            XCTAssertEqual(controller.serviceStatus.guidance, "Saved Portal configuration could not be loaded.")
            XCTAssertFalse(controller.isLoaded)
            XCTAssertTrue(controller.requiresAttention)
            XCTAssertFalse(controller.serviceStatus.isRetryable)
            controller.retryService()
            controller.setOperationalLogging(.enabled)
            XCTAssertEqual(client.sent, [])
        }
    }

    func testStartupFailureAfterALoadedStateRemovesNothing() {
        start(.fixture(portals: [first, .fixture(name: "removing", lifecycle: .pendingRemoval)]))
        client.drop()
        var failure = ServiceSnapshot.fixture(epoch: "b", sequence: 0)
        failure.service.startupFailure = .unsupportedState
        client.connect(failure)
        XCTAssertEqual(controller.portals.map(\.name), ["first", "removing"])
        XCTAssertTrue(controller.isStale(first))
        XCTAssertEqual(controller.removalNotices, [])

        client.drop()
        client.connect(.fixture(epoch: "c", portals: [first]))
        XCTAssertEqual(controller.serviceStatus, .connected)
        XCTAssertFalse(controller.isStale(first))
    }

    func testConfiguredFailureRouting() {
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        client.reply(.rejected(ManagementError(code: .notAvailable)))
        XCTAssertEqual(controller.message, "The Portal could not be saved.")
        XCTAssertTrue(controller.requiresAttention)
        XCTAssertFalse(controller.invitesFirstPortal)
        controller.stopPortal(id: first.id)
        XCTAssertNil(controller.message, "a new action replaces the old message")

        // Even with zero Portals, a failure message suppresses the empty-state invitation.
        let emptyClient = FakeManagementClient()
        let emptyController = makePortalController(
            emptyClient,
            store: FakePendingRequestStore(),
            scheduler: FakePorticoScheduler(),
            openURL: { _ in }
        )
        emptyController.connect()
        emptyClient.connect(.fixture(suffix: nil))
        XCTAssertTrue(emptyController.invitesFirstPortal)
        emptyController.setOperationalLogging(.disabled)
        emptyClient.reply(.rejected(ManagementError(code: .notAvailable)))
        XCTAssertEqual(emptyController.message, "The operational-support logging setting could not be saved.")
        XCTAssertTrue(emptyController.requiresAttention)
        XCTAssertFalse(emptyController.invitesFirstPortal)
    }

    func testRuntimeRecoveryProjection() {
        start(.fixture(portals: [first]))
        XCTAssertEqual(controller.serviceStatus, .connected)
        controller.setOperationalLogging(.enabled)
        XCTAssertEqual(client.sent, [], "the current choice is not sent again")

        controller.setOperationalLogging(.disabled)
        push(.fixture(sequence: 2, revision: 2, runtime: .starting, logging: .disabled, portals: [first]))
        client.accept(revision: 2)
        XCTAssertEqual(controller.serviceStatus, .restarting)
        push(.fixture(sequence: 3, revision: 2, logging: .disabled, portals: [first]))
        XCTAssertEqual(controller.serviceStatus, .connected)
        XCTAssertEqual(announced.last, "Logging preference restart completed.")

        push(.fixture(sequence: 4, revision: 2, runtime: .unavailable, logging: .disabled, portals: [first]))
        XCTAssertEqual(controller.serviceStatus, .runtimeUnavailable)
        XCTAssertTrue(controller.serviceStatus.isRetryable)
        XCTAssertEqual(announced.last, "Service unavailable.")
        controller.retryService()
        XCTAssertEqual(client.mutations.last, .retryRuntime)
        client.accept(revision: 2)

        push(.fixture(sequence: 5, revision: 2, runtime: .starting, logging: .disabled))
        XCTAssertEqual(controller.serviceStatus, .starting)
        var unhealthy = ServiceSnapshot.fixture(sequence: 6, revision: 2, logging: .disabled)
        unhealthy.service.persistenceHealthy = false
        push(unhealthy)
        XCTAssertEqual(controller.serviceStatus, .persistenceUnavailable)
    }

    func testAFailedLoggingRestartIsAnnouncedOnceAndCanBeRetried() {
        start(.fixture())
        controller.setOperationalLogging(.disabled)
        push(.fixture(sequence: 2, revision: 2, runtime: .starting, logging: .disabled))
        client.accept(revision: 2)
        XCTAssertEqual(controller.serviceStatus, .restarting)
        push(.fixture(sequence: 3, revision: 2, runtime: .unavailable, logging: .disabled))
        XCTAssertEqual(controller.serviceStatus, .runtimeUnavailable)
        XCTAssertEqual(announced.last, "Logging preference restart failed.")
        XCTAssertTrue(controller.requiresAttention)
        XCTAssertEqual(controller.operationalLogging, .disabled, "the choice is saved even so")

        controller.retryService()
        XCTAssertEqual(client.mutations.last, .retryRuntime)
        client.accept(revision: 2)
        push(.fixture(sequence: 4, revision: 2, logging: .disabled))
        XCTAssertEqual(announced.last, "Service connected.", "a later start is not this restart")
    }

    func testRejectedLoggingChangeKeepsThePreference() {
        start(.fixture())
        controller.setOperationalLogging(.disabled)
        client.reply(.rejected(ManagementError(code: .revisionConflict)))
        XCTAssertEqual(controller.operationalLogging, .enabled)
        XCTAssertNotNil(controller.operationalLoggingError)
        push(.fixture(sequence: 2, runtime: .starting))
        XCTAssertEqual(controller.serviceStatus, .starting)
    }

    func testUnreachableServiceBecomesVisibleAfterABoundedWait() {
        _ = controller
        XCTAssertEqual(client.startCount, 1)
        client.drop(.unreachable)
        client.drop(.unreachable)
        XCTAssertEqual(controller.serviceStatus, .connecting)
        XCTAssertEqual(scheduler.pendingDelays, [PortalController.connectionWait])
        scheduler.run(delay: PortalController.connectionWait)
        XCTAssertEqual(controller.serviceStatus, .notRunning)
        client.drop(.unreachable)
        XCTAssertEqual(controller.serviceStatus, .notRunning)

        controller.retryService()
        XCTAssertEqual(client.startCount, 2)
        XCTAssertEqual(controller.serviceStatus, .connecting)
        client.connect(.fixture())
        XCTAssertEqual(controller.serviceStatus, .connected)
        XCTAssertEqual(scheduler.pendingDelays, [])

        for (reason, status) in [(ManagementDisconnection.incompatible, ServiceStatus.incompatible), (.unsafeEndpoint, .unsafeEndpoint)] {
            client.drop(reason)
            XCTAssertEqual(controller.serviceStatus, status)
            XCTAssertTrue(status.isRetryable && status.isTerminalFailure && status.guidance != nil)
        }
    }

    func testPortalOnlineIsAnnouncedOncePerArrival() {
        start(.fixture(portals: [first, second]))
        XCTAssertFalse(announced.contains("Portal online."), "already online before launch")
        var online = second
        online.connection?.state = .online
        push(.fixture(sequence: 2, portals: [first, online]))
        push(.fixture(sequence: 3, portals: [first, online]))
        client.drop()
        client.connect(.fixture(epoch: "b", portals: [first, online]))
        XCTAssertEqual(announced.filter { $0 == "Portal online." }.count, 1)
    }

    // MARK: Request identity

    func testRequestIsDurableBeforeItIsSent() {
        start(.fixture(portals: [first]))
        var savedAtSend: [PendingRequest] = []
        client.onSend = { [store] _ in savedAtSend = store.requests }
        controller.stopPortal(id: first.id)
        XCTAssertEqual(savedAtSend, client.sent)
        XCTAssertEqual(savedAtSend.count, 1)
        client.accept(revision: 1)
        XCTAssertEqual(store.requests, [])

        store.failsToSave = true
        controller.stopPortal(id: first.id)
        XCTAssertEqual(client.sent.count, 1, "an unsaved request is never sent")
        XCTAssertEqual(controller.message, "The Portal could not be saved.")
        fillDraft()
        controller.addPortal()
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertEqual(controller.portalCreationError, "The Portal could not be saved.")
        XCTAssertEqual(controller.portalName, "demo")
    }

    func testLostReplyIsRecoveredWithTheSameRequestAcrossRelaunch() {
        start(.fixture(revision: 4))
        fillDraft()
        controller.addPortal()
        let original = client.sent[0]
        client.drop()
        XCTAssertEqual(controller.creationResult, .uncertain)
        XCTAssertEqual(controller.pendingRequestNotices.map(\.isDismissable), [false])
        XCTAssertTrue(controller.pendingRequestNotices[0].text.contains("creating Portal “demo”"))
        XCTAssertEqual(store.requests, [original])

        // A new app process, and a service that never saw the request.
        let relaunched = FakeManagementClient()
        let controller = makeController(relaunched)
        XCTAssertEqual(controller.pendingRequestNotices.count, 1)
        relaunched.connect(.fixture(epoch: "b", revision: 4))
        XCTAssertEqual(relaunched.asked, [original])
        XCTAssertEqual(relaunched.sent, [], "ask before resending")
        controller.portalName = "demo"
        controller.localAppPort = "3000"
        controller.addPortal()
        XCTAssertEqual(relaunched.sent, [], "an unknown Create blocks another one")
        relaunched.answer(.success(.notAccepted))
        XCTAssertEqual(relaunched.sent, [original])
        relaunched.accept(revision: 5, portalID: first.id)
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
    }

    func testRecoveredReceiptSettlesWithoutResending() {
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        client.drop()
        client.connect(.fixture(epoch: "b", revision: 2, portals: [first]))
        client.answer(.success(.receipt(client.receipt(revision: 2))))
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertEqual(store.requests, [])
        XCTAssertTrue(controller.actionAvailability(for: first).stop)
    }

    func testUncertainReplyIsRecoveredOnTheSameConnection() {
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        client.reply(.uncertain)
        XCTAssertEqual(client.asked, [])
        XCTAssertFalse(controller.actionAvailability(for: first).stop)
        scheduler.run(delay: 2)
        XCTAssertEqual(client.asked, client.sent)

        // A failed commit may still be on disk, so it is not a refusal.
        client.answer(.failure(.service(ManagementError(code: .persistenceUnavailable, retryable: true))))
        XCTAssertEqual(store.requests, client.sent)
        scheduler.run(delay: 5)
        XCTAssertEqual(client.asked.count, 2)
        client.answer(.success(.receipt(client.receipt(revision: 1))))
        XCTAssertEqual(store.requests, [])
    }

    func testExpiredResultNeverCreatesAgain() {
        start(.fixture())
        fillDraft()
        controller.addPortal()
        client.drop()
        client.connect(.fixture(epoch: "b"))
        client.answer(.failure(.service(ManagementError(code: .resultExpired))))
        XCTAssertEqual(client.sent.count, 1)
        let notice = controller.pendingRequestNotices[0]
        XCTAssertTrue(notice.isDismissable)
        XCTAssertTrue(notice.text.contains("Check your Portals"))
        XCTAssertEqual(store.requests, [client.sent[0]], "the uncertainty outlives a relaunch")

        client.drop()
        client.connect(.fixture(epoch: "c"))
        XCTAssertEqual(client.asked.count, 1)
        XCTAssertEqual(client.sent.count, 1)
        controller.dismissPendingRequestNotice(id: notice.id)
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
    }

    func testRequestNotYetValidDropsChangeAndUnblocksPortal() {
        let published = ServicePortal.fixture(name: "published", publicAccess: .public, publicAccessStatus: .enabled)
        let expectedMessage = "This change was not applied because this Mac’s clock moved back. Try again."
        start(.fixture(portals: [first, published]))

        controller.stopPortal(id: first.id)
        client.reply(.rejected(ManagementError(code: .requestNotYetValid)))
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
        XCTAssertEqual(controller.message, expectedMessage)
        XCTAssertTrue(controller.actionAvailability(for: first).stop)
        controller.stopPortal(id: first.id)
        XCTAssertEqual(client.sent.count, 2)
        XCTAssertNotEqual(client.sent[0].requestID, client.sent[1].requestID)
        client.accept(revision: 1)

        controller.makePrivate(id: published.id)
        client.reply(.rejected(ManagementError(code: .requestNotYetValid)))
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
        XCTAssertEqual(controller.message, expectedMessage)
        XCTAssertTrue(controller.actionAvailability(for: published).makePrivate)
        controller.makePrivate(id: published.id)
        XCTAssertEqual(client.mutations.last, .setPublicAccess(portalID: published.id, publicAccess: .private))
        client.accept(revision: 1)
    }

    func testRequestNotYetValidAfterRelaunchDropsRequestAndMessageSurvivesFirstSnapshot() {
        let expectedMessage = "This change was not applied because this Mac’s clock moved back. Try again."
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        let original = client.sent[0]
        client.drop()
        XCTAssertEqual(store.requests, [original])

        let relaunched = FakeManagementClient()
        let controller = makeController(relaunched)
        relaunched.onEvent?(.connected)
        XCTAssertEqual(relaunched.asked, [original])
        relaunched.answer(.failure(.service(ManagementError(code: .requestNotYetValid))))
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
        XCTAssertEqual(controller.message, expectedMessage)

        relaunched.onEvent?(.snapshot(.fixture(epoch: "b", portals: [first])))
        XCTAssertEqual(controller.message, expectedMessage)
        XCTAssertTrue(controller.actionAvailability(for: first).stop)
        controller.stopPortal(id: first.id)
        XCTAssertEqual(relaunched.sent.count, 1)
    }

    func testRequestNotYetValidOnCreationKeepsDraftAndShowsError() {
        let expectedMessage = "This change was not applied because this Mac’s clock moved back. Try again."
        start(.fixture())
        fillDraft()
        controller.addPortal()
        client.reply(.rejected(ManagementError(code: .requestNotYetValid)))
        XCTAssertFalse(controller.isCreatingPortal)
        XCTAssertEqual(controller.portalName, "demo")
        XCTAssertEqual(controller.portalCreationError, expectedMessage)
        XCTAssertNil(controller.creationResult)
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(controller.pendingRequestNotices, [])
    }

    func testRequestNotYetValidWithUnhealthyPersistenceKeepsRequest() {
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        var unhealthy = ServiceSnapshot.fixture(sequence: 2, portals: [first])
        unhealthy.service.persistenceHealthy = false
        push(unhealthy)

        client.reply(.rejected(ManagementError(code: .requestNotYetValid)))
        XCTAssertEqual(store.requests, client.sent)
        XCTAssertEqual(controller.pendingRequestNotices.map(\.isDismissable), [false])
        XCTAssertFalse(controller.actionAvailability(for: first).stop)
        scheduler.run(delay: 30)
        XCTAssertEqual(client.asked, client.sent)
    }

    func testCleanupFailedMessageDoesNotPromiseRestartTiming() {
        let rejected = ServicePortal.fixture(
            name: "rejected",
            lifecycle: .pendingTailnetRejection,
            state: nil,
            problem: .cleanupFailed
        )
        start(.fixture(portals: [rejected]))
        XCTAssertEqual(controller.message, "Local cleanup will be retried.")
    }

    func testRevisionConflictClearsTheRequestAndAsksForANewAction() {
        start(.fixture(portals: [first]))
        controller.stopPortal(id: first.id)
        client.reply(.rejected(ManagementError(code: .revisionConflict)))
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertTrue(controller.message?.contains("Review the current state and try again") == true)
        push(.fixture(sequence: 2, revision: 9, portals: [first]))
        controller.stopPortal(id: first.id)
        XCTAssertEqual(client.sent[1].expectedRevision, 9)
        XCTAssertNotEqual(client.sent[0].requestID, client.sent[1].requestID)
    }

    func testUnreadableRequestFileIsShownAsUncertainty() {
        store.hasUnreadableRequests = true
        start(.fixture())
        XCTAssertEqual(controller.pendingRequestNotices.map(\.id), [nil])
        XCTAssertTrue(controller.hasRecovery)
        controller.dismissPendingRequestNotice(id: nil)
        XCTAssertEqual(controller.pendingRequestNotices, [])
    }

    // MARK: Enrolment

    private func enrolment(
        _ kind: EnrolmentEvent.Kind = .authenticationURL,
        request: UUID,
        portal: UUID,
        url: String? = "https://login.tailscale.com/a/secret"
    ) {
        client.onEvent?(.enrolment(EnrolmentEvent(event: kind, requestID: request, portalID: portal, url: url)))
    }

    func testBrowserOpensOnceForTheMatchingRequestOnly() {
        let one = ServicePortal.fixture(name: "one", state: .authenticating)
        let two = ServicePortal.fixture(name: "two", state: .authenticating)
        start(.fixture(portals: [one, two]))
        controller.authenticate(id: one.id)
        let request = client.sent[0].requestID.uuid
        XCTAssertEqual(client.mutations, [.resumeEnrolment(portalID: one.id)])
        client.accept(revision: 1)

        enrolment(request: UUID(), portal: one.id)
        enrolment(request: request, portal: two.id)
        XCTAssertEqual(opened, [])
        enrolment(request: request, portal: one.id)
        enrolment(request: request, portal: one.id)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://login.tailscale.com/a/secret"])
        controller.refreshDiagnostics()
        client.diagnosticsReplies[0](.success(""))
        XCTAssertFalse(controller.diagnosticReport().contains("secret"))
        XCTAssertFalse("\(announced) \(controller.message ?? "")".contains("secret"))
    }

    func testUnsafeOrFailedSignInOpensNothingAndCanBeRetried() {
        let portal = ServicePortal.fixture(state: .authenticating)
        start(.fixture(portals: [portal]))
        for url in ["http://login.tailscale.com/a", "https:///a", "file:///etc/passwd", "", nil] {
            controller.authenticate(id: portal.id)
            client.accept(revision: 1)
            enrolment(request: client.sent.last!.requestID.uuid, portal: portal.id, url: url)
        }
        controller.authenticate(id: portal.id)
        client.accept(revision: 1)
        enrolment(.failed, request: client.sent.last!.requestID.uuid, portal: portal.id, url: nil)
        XCTAssertEqual(controller.message, "Authentication could not be started.")
        XCTAssertEqual(opened, [])
        XCTAssertEqual(client.sent.count, 6)
        XCTAssertTrue(controller.actionAvailability(for: portal).authenticate)
    }

    func testReconnectionSupersessionAndStopNeverOpenABrowser() {
        let portal = ServicePortal.fixture(state: .authenticating)
        start(.fixture(portals: [portal]))
        controller.authenticate(id: portal.id)
        client.accept(revision: 1)
        let superseded = client.sent[0].requestID.uuid
        controller.authenticate(id: portal.id)
        client.accept(revision: 1)
        enrolment(request: superseded, portal: portal.id)
        XCTAssertEqual(opened, [])

        let interrupted = client.sent[1].requestID.uuid
        client.drop()
        client.connect(.fixture(epoch: "b", portals: [portal]))
        enrolment(request: interrupted, portal: portal.id)
        XCTAssertEqual(opened, [])
        XCTAssertEqual(client.sent.count, 2, "reconnecting starts no sign-in")

        controller.authenticate(id: portal.id)
        client.accept(revision: 1)
        push(.fixture(epoch: "b", sequence: 2, portals: [.fixture(id: portal.id, desiredState: .stopped, state: .stopped)]))
        enrolment(request: client.sent[2].requestID.uuid, portal: portal.id)
        XCTAssertEqual(opened, [])
    }

    func testAPendingSignInIsDroppedInsteadOfResent() {
        let portal = ServicePortal.fixture(state: .authenticating)
        start(.fixture(portals: [portal]))
        controller.authenticate(id: portal.id)
        XCTAssertEqual(store.requests, client.sent)
        let saved = store.requests
        client.drop()
        XCTAssertEqual(store.requests, [])
        client.connect(.fixture(epoch: "b", portals: [portal]))
        XCTAssertEqual(client.asked, [])
        XCTAssertEqual(client.sent.count, 1)

        store.requests = saved
        let relaunched = FakeManagementClient()
        _ = makeController(relaunched)
        relaunched.connect(.fixture(epoch: "c", portals: [portal]))
        XCTAssertEqual(store.requests, [])
        XCTAssertEqual(relaunched.asked + relaunched.sent, [])
    }

    // MARK: Launch at login and variants

    func testLoginOfferCommitsBeforeRegistration() throws {
        let native = FakeLaunchAtLoginService(status: .notRegistered)
        let login = try XCTUnwrap(LaunchAtLoginComposition.available.makeController(service: native, portalController: controller))
        client.connect(.fixture(offer: .notOffered, offerCapable: true, portals: [first]))
        XCTAssertEqual(client.mutations, [.setLaunchAtLoginOffer(.presented)])
        XCTAssertFalse(login.isOffering)
        push(.fixture(sequence: 2, revision: 2, offer: .presented, offerCapable: true, portals: [first]))
        client.accept(revision: 2)
        XCTAssertTrue(login.isOffering)

        // The reply is lost: registration waits for the recovered receipt.
        login.acceptOffer()
        XCTAssertEqual(native.registerCount, 0)
        client.drop()
        XCTAssertEqual(native.registerCount, 0)
        client.connect(.fixture(epoch: "b", revision: 3, offer: .accepted, offerCapable: true, portals: [first]))
        XCTAssertEqual(native.registerCount, 0)
        client.answer(.success(.receipt(client.receipt(revision: 3))))
        XCTAssertEqual(native.registerCount, 1)
        XCTAssertEqual(login.status, .enabled)
        XCTAssertFalse(login.isOffering)
        XCTAssertEqual(client.sent.count, 2)
    }

    func testRefusedLoginOfferPreventsRegistration() throws {
        let native = FakeLaunchAtLoginService(status: .notRegistered)
        let login = try XCTUnwrap(LaunchAtLoginComposition.available.makeController(service: native, portalController: controller))
        client.connect(.fixture(offer: .presented, offerCapable: true))
        login.acceptOffer()
        client.reply(.rejected(ManagementError(code: .notAvailable)))
        XCTAssertEqual(native.registerCount, 0)
        XCTAssertEqual(login.errorMessage, "The launch at login choice could not be saved.")

        store.failsToSave = true
        login.acceptOffer()
        XCTAssertEqual(client.sent.count, 1)
        XCTAssertEqual(native.registerCount, 0)
    }

    func testBrandNewInstallIsAnAbsentStateDirectory() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        XCTAssertTrue(StartupPresentation.isBrandNewInstall(.production, applicationSupport: support))

        try FileManager.default.createDirectory(
            at: support.appendingPathComponent("Portico", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertFalse(StartupPresentation.isBrandNewInstall(.production, applicationSupport: support))
        XCTAssertTrue(StartupPresentation.isBrandNewInstall(.dev, applicationSupport: support), "each variant has its own")
    }

    func testVariantStartupPresentation() {
        XCTAssertFalse(AppVariant.dev.isLaunchAtLoginAvailable)
        XCTAssertEqual(AppVariant.dev.endpointName, "portico-dev")
        XCTAssertEqual(AppVariant.production.endpointName, "portico")
        start(.fixture(offer: .notOffered, portals: [first]))
        XCTAssertFalse(controller.commitLaunchAtLoginOffer(.presented), "a service without the capability is never asked")
        XCTAssertEqual(client.sent, [])
    }

    func testManagementRouteRequestsAndSettingsRoute() {
        let routing = ManagementRouting()
        XCTAssertFalse(routing.presentsWindow)
        routing.requestSettings()
        XCTAssertEqual(routing.destination, .settings)
        XCTAssertEqual(routing.requestRevision, 1)
        routing.requestSettings()
        XCTAssertEqual(routing.requestRevision, 2, "asking again still raises the window")
        routing.requestOverview()
        XCTAssertEqual(routing.destination, .overview)
        routing.recordVisibleDestination(.settings)
        XCTAssertEqual(routing.requestRevision, 3)
    }
}
