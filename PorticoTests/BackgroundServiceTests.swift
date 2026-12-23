import Darwin
import XCTest
@testable import PorticoApplication

@MainActor
final class BackgroundServiceTests: XCTestCase {
    private let agent = FakeBackgroundServiceAgent()
    private let previous = FakePreviousPortico()
    private let client = FakeManagementClient()
    private var scheduler: FakePorticoScheduler!
    private var controller: PortalController!
    private var service: BackgroundService!
    private var defaults: UserDefaults!
    private var attentionCount = 0
    private let suite = "BackgroundServiceTests-\(UUID().uuidString)"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        makeService()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    /// A new launch of the app with the same agent and settings.
    private func makeService() {
        scheduler = FakePorticoScheduler()
        controller = makePortalController(client, scheduler: scheduler)
        service = BackgroundService(
            agent: agent,
            previous: previous,
            controller: controller,
            scheduler: scheduler,
            defaults: defaults
        )
        service.onNeedsAttention = { [unowned self] in attentionCount += 1 }
    }

    func testFirstLaunchRegistersAndConnects() {
        for status in [LaunchAtLoginStatus.notFound, .notRegistered] {
            agent.status = status
            makeService()
            let starts = client.startCount
            service.start()
            XCTAssertEqual(agent.log.last, "register")
            XCTAssertEqual(service.state, .registered)
            XCTAssertEqual(client.startCount, starts + 1)
            XCTAssertEqual(controller.serviceStatus, .connecting)
        }
        XCTAssertEqual(attentionCount, 0)
    }

    func testRegistersOnlyAfterThePreviousAppAndItsHelperExit() {
        previous.apps = [41]
        previous.helperRunning = true
        service.start()
        XCTAssertEqual(previous.asked, [41])
        XCTAssertEqual(controller.serviceStatus, .waitingForPrevious)

        pollQuit()
        XCTAssertEqual(previous.asked, [41])
        previous.apps = []
        pollQuit()
        XCTAssertEqual(agent.log, [])
        XCTAssertEqual(client.startCount, 0)

        previous.helperRunning = false
        pollQuit()
        XCTAssertEqual(agent.log, ["register"])
        XCTAssertEqual(client.startCount, 1)
    }

    func testAnOrphanedHelperIsWaitedFor() {
        previous.helperRunning = true
        service.start()
        XCTAssertEqual(agent.log, [])
        previous.helperRunning = false
        pollQuit()
        XCTAssertEqual(agent.log, ["register"])
    }

    func testAPreviousPorticoThatStaysIsNeverRegisteredOver() {
        for (apps, helper) in [([pid_t(41)], false), ([], true)] {
            previous.apps = apps
            previous.helperRunning = helper
            makeService()
            attentionCount = 0
            service.start()
            for _ in 0..<BackgroundService.quitPollLimit { pollQuit() }

            XCTAssertEqual(service.state, .previousStillRunning)
            XCTAssertEqual(scheduler.pendingDelays, [])
            XCTAssertEqual(controller.serviceStatus, .previousStillRunning)
            XCTAssertTrue(controller.hasRecovery && controller.requiresAttention)
            XCTAssertEqual(attentionCount, 1)
            controller.retryService()
            XCTAssertEqual(service.state, .waitingForPrevious)
            XCTAssertEqual(agent.log, [])
            XCTAssertEqual(client.startCount, 0)
        }
        XCTAssertEqual(previous.asked, [41, 41])
        previous.helperRunning = false
        pollQuit()
        XCTAssertEqual(service.state, .registered)
    }

    func testApprovalLeadsToConnection() {
        agent.statusAfterRegister = .requiresApproval
        agent.registerFails = true
        service.start()
        XCTAssertEqual(controller.serviceStatus, .requiresApproval)
        XCTAssertNotNil(controller.serviceStatus.guidance)
        XCTAssertEqual(attentionCount, 1)
        service.openLoginItemsSettings()
        XCTAssertEqual(agent.log, ["register", "openSettings"])

        scheduler.run(delay: BackgroundService.approvalPollInterval)
        XCTAssertEqual(client.startCount, 0)
        agent.status = .enabled
        scheduler.run(delay: BackgroundService.approvalPollInterval)
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 1)
    }

    func testAPorticoLaunchedDuringApprovalWithdrawsTheRegistration() {
        agent.statusAfterRegister = .requiresApproval
        service.start()
        previous.apps = [52]
        // Approved and launched together: the registration still goes first.
        agent.status = .enabled
        service.refresh()
        XCTAssertEqual(service.state, .waitingForPrevious)
        XCTAssertEqual(agent.log, ["register", "unregister"])
        XCTAssertEqual(previous.asked, [])

        agent.finishUnregister()
        XCTAssertEqual(previous.asked, [52])
        for _ in 0..<BackgroundService.quitPollLimit { pollQuit() }
        XCTAssertEqual(service.state, .previousStillRunning)
        XCTAssertEqual(agent.status, .notRegistered)
        XCTAssertEqual(agent.log, ["register", "unregister"])
        XCTAssertEqual(client.startCount, 0)
    }

    func testAPendingApprovalDoesNotOutliveTheApp() {
        agent.statusAfterRegister = .requiresApproval
        service.start()
        service.applicationWillTerminate()
        XCTAssertEqual(agent.log, ["register", "unregisterNow"])

        // One left behind by a crash is withdrawn before anything else.
        agent.status = .requiresApproval
        makeService()
        service.start()
        XCTAssertEqual(agent.log.last, "unregister")
        agent.finishUnregister()
        XCTAssertEqual(agent.log.last, "register")
    }

    func testQuitLeavesTheRegisteredServiceAlone() {
        service.start()
        service.applicationWillTerminate()
        XCTAssertEqual(agent.log, ["register"])
    }

    func testRegistrationFailureIsShownAndRetried() {
        agent.statusAfterRegister = .notFound
        agent.registerFails = true
        service.start()
        XCTAssertEqual(controller.serviceStatus, .registrationFailed)
        XCTAssertTrue(controller.serviceStatus.isRetryable)
        XCTAssertEqual(client.startCount, 0)
        agent.statusAfterRegister = .enabled
        controller.retryService()
        XCTAssertEqual(service.state, .registered)
    }

    func testEnabledIsNotShownAsRunning() {
        agent.status = .enabled
        defaults.set(agent.bundledServiceIdentity, forKey: BackgroundService.registeredIdentityKey)
        service.start()
        XCTAssertEqual(agent.log, [])
        XCTAssertEqual(controller.serviceStatus, .connecting)
        scheduler.run(delay: PortalController.connectionWait)
        XCTAssertEqual(controller.serviceStatus, .notRunning)
        controller.retryService()
        XCTAssertEqual(client.startCount, 2)
        XCTAssertEqual(agent.log, [])
    }

    func testChangedBundledIdentityRestartsServiceAfterUnregisterCompletes() {
        agent.bundledServiceIdentity = "service-v1"
        service.start()
        XCTAssertEqual(agent.log, ["register"])
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v1")

        agent.bundledServiceIdentity = "service-v2"
        makeService()
        service.start()
        XCTAssertEqual(service.state, .waitingForPrevious)
        XCTAssertEqual(agent.log, ["register", "unregister"])
        XCTAssertEqual(client.startCount, 1)

        agent.finishUnregister()
        XCTAssertEqual(agent.log, ["register", "unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 2)
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v2")

        makeService()
        service.start()
        XCTAssertEqual(agent.log, ["register", "unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 3)
    }

    func testSameBundledIdentityDoesNotRestart() {
        agent.bundledServiceIdentity = "service-v1"
        service.start()
        XCTAssertEqual(agent.log, ["register"])

        makeService()
        service.start()
        XCTAssertEqual(agent.log, ["register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 2)
    }

    func testMissingRecordedIdentityRestartsOnce() {
        agent.status = .enabled
        agent.bundledServiceIdentity = "service-v1"
        service.start()
        XCTAssertEqual(service.state, .waitingForPrevious)
        XCTAssertEqual(agent.log, ["unregister"])
        XCTAssertEqual(client.startCount, 0)

        agent.finishUnregister()
        XCTAssertEqual(agent.log, ["unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 1)
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v1")

        makeService()
        service.start()
        XCTAssertEqual(agent.log, ["unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(client.startCount, 2)
    }

    func testTurnedOffStaysOffAcrossBundledIdentityChange() {
        agent.bundledServiceIdentity = "service-v1"
        service.start()
        service.turnOff()
        agent.finishUnregister()
        XCTAssertEqual(service.state, .turnedOff)

        agent.bundledServiceIdentity = "service-v2"
        makeService()
        service.start()
        XCTAssertEqual(service.state, .turnedOff)
        XCTAssertEqual(agent.log, ["register", "unregister"])
        XCTAssertEqual(client.startCount, 1)
    }

    func testFailedUnregisterDoesNotRecordNewIdentityAndRetriesNextLaunch() {
        agent.bundledServiceIdentity = "service-v1"
        service.start()
        XCTAssertEqual(agent.log, ["register"])

        agent.bundledServiceIdentity = "service-v2"
        agent.registerFails = true
        makeService()
        service.start()
        XCTAssertEqual(agent.log, ["register", "unregister"])

        agent.finishUnregister(succeeds: false)
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(agent.log, ["register", "unregister", "register"])
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v1")
        XCTAssertEqual(client.startCount, 2)

        agent.registerFails = false
        makeService()
        service.start()
        XCTAssertEqual(service.state, .waitingForPrevious)
        XCTAssertEqual(agent.log, ["register", "unregister", "register", "unregister"])

        agent.finishUnregister(succeeds: true)
        XCTAssertEqual(agent.log, ["register", "unregister", "register", "unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v2")
        XCTAssertEqual(client.startCount, 3)
    }

    func testFailedUnregisterWhileApprovalPendingStaysRequiresApproval() {
        agent.status = .requiresApproval
        agent.statusAfterRegister = .requiresApproval
        agent.registerFails = true
        service.start()
        XCTAssertEqual(service.state, .waitingForPrevious)
        XCTAssertEqual(agent.log, ["unregister"])

        agent.finishUnregister(succeeds: false)
        XCTAssertEqual(service.state, .requiresApproval)
        XCTAssertEqual(agent.log, ["unregister", "register"])
        XCTAssertEqual(controller.serviceStatus, .requiresApproval)
    }

    func testThrowingRegisterOnlyRecordsIdentityWhenApprovalIsRequired() {
        agent.bundledServiceIdentity = "service-v1"
        agent.registerFails = true
        agent.statusAfterRegister = .enabled
        service.start()
        XCTAssertEqual(service.state, .registered)
        XCTAssertNil(defaults.string(forKey: BackgroundService.registeredIdentityKey))

        agent.status = .notRegistered
        agent.statusAfterRegister = .requiresApproval
        makeService()
        service.start()
        XCTAssertEqual(service.state, .requiresApproval)
        XCTAssertEqual(defaults.string(forKey: BackgroundService.registeredIdentityKey), "service-v1")
    }

    func testFileSHA256HashesBundledExecutableAndDetectsChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("portico-service")
        XCTAssertNil(ServiceManagementBackgroundServiceAgent.fileSHA256(at: file))

        try Data("v1".utf8).write(to: file)
        let v1Hash = try XCTUnwrap(ServiceManagementBackgroundServiceAgent.fileSHA256(at: file))
        XCTAssertEqual(v1Hash, ServiceManagementBackgroundServiceAgent.fileSHA256(at: file))

        try Data("v2".utf8).write(to: file)
        let v2Hash = try XCTUnwrap(ServiceManagementBackgroundServiceAgent.fileSHA256(at: file))
        XCTAssertNotEqual(v1Hash, v2Hash)
    }

    func testApprovalWithdrawnInSystemSettingsIsNoticed() {
        service.start()
        client.connect(.fixture(portals: [.fixture()]))
        agent.status = .requiresApproval
        service.refresh()
        XCTAssertEqual(controller.serviceStatus, .requiresApproval)
        XCTAssertEqual(client.stopCount, 1)
        XCTAssertTrue(controller.isStale(controller.portals[0]))
    }

    func testTurnOffPersistsAndTurnOnRegistersAgain() {
        service.start()
        service.turnOff()
        XCTAssertEqual(controller.serviceStatus, .turningOff)
        XCTAssertEqual(client.stopCount, 1)
        XCTAssertFalse(service.canTurnOff)
        agent.finishUnregister()
        XCTAssertEqual(controller.serviceStatus, .turnedOff)
        XCTAssertNotNil(controller.serviceStatus.guidance)
        XCTAssertFalse(controller.requiresAttention)

        makeService()
        service.start()
        XCTAssertEqual(service.state, .turnedOff)
        service.refresh()
        controller.retryService()
        XCTAssertEqual(agent.log, ["register", "unregister"])
        XCTAssertEqual(client.startCount, 1)

        previous.apps = [41]
        service.turnOn()
        XCTAssertEqual(service.state, .waitingForPrevious)
        previous.apps = []
        pollQuit()
        XCTAssertEqual(agent.log, ["register", "unregister", "register"])
        XCTAssertEqual(service.state, .registered)
        makeService()
        service.start()
        XCTAssertEqual(service.state, .registered)
    }

    func testAnInterruptedTurnOffIsFinishedAndAFailedOneIsUndone() {
        service.start()
        service.turnOff()
        makeService()
        service.start()
        XCTAssertEqual(agent.log, ["register", "unregister", "unregister"])

        agent.finishUnregister(succeeds: false)
        XCTAssertEqual(service.state, .registered)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertEqual(client.startCount, 2)
        XCTAssertFalse(defaults.bool(forKey: BackgroundService.turnedOffKey))
    }

    func testUnavailableServiceCreatesNoStoreHelperOrFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let connection = ManagementConnection(endpoint: ManagementEndpoint(base: root.path, variant: "portico-dev"))
        let controller = PortalController(
            client: connection,
            requestStore: PendingRequestStore(directory: root.appendingPathComponent("requests", isDirectory: true)),
            scheduler: scheduler,
            openURL: { _ in }
        )
        let unreachable = expectation(description: "unreachable")
        unreachable.assertForOverFulfill = false
        let forward = connection.onEvent
        connection.onEvent = { event in
            forward?(event)
            if case .disconnected(.unreachable) = event { unreachable.fulfill() }
        }
        let service = BackgroundService(
            agent: agent, previous: previous, controller: controller, scheduler: scheduler, defaults: defaults
        )
        service.start()
        wait(for: [unreachable], timeout: 5)
        scheduler.run(delay: PortalController.connectionWait)
        XCTAssertEqual(controller.serviceStatus, .notRunning)
        controller.setOperationalLogging(.enabled)
        controller.disconnect()
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(controller.portals, [])
    }

    func testOnlyAHelperOfThisVariantCounts() {
        let production = ["portico-helper", "--state-root", "/Users/a/Library/Application Support/Portico/tsnet"]
        func isHelper(_ name: String, _ directory: String, _ arguments: [String]?) -> Bool {
            RunningPreviousPortico.isHelper(name: name, supportDirectory: directory) { arguments }
        }
        XCTAssertTrue(isHelper("portico-helper", "Portico", production))
        XCTAssertFalse(isHelper("portico-helper", "Portico Dev", production))
        XCTAssertFalse(isHelper("portico-service", "Portico", production))
        XCTAssertTrue(isHelper("portico-helper", "Portico", nil))
    }

    func testProcessTableReadsThisProcess() throws {
        XCTAssertEqual(RunningPreviousPortico.arguments(of: getpid()), CommandLine.arguments)
        let own = try XCTUnwrap(RunningPreviousPortico.userProcesses()?.first { $0.id == getpid() })
        XCTAssertFalse(own.name.isEmpty)
    }

    func testEachVariantNamesItsOwnLaunchAgent() {
        XCTAssertEqual(AppVariant.production.servicePlistName, "dev.chrisbanes.Portico.Service.plist")
        XCTAssertEqual(AppVariant.dev.servicePlistName, "dev.chrisbanes.Portico.Debug.Service.plist")
    }

    private func pollQuit() { scheduler.run(delay: BackgroundService.quitPollInterval) }
}

@MainActor
private final class FakeBackgroundServiceAgent: BackgroundServiceAgent {
    var status = LaunchAtLoginStatus.notRegistered
    var bundledServiceIdentity: String? = "test-service-identity"
    var statusAfterRegister = LaunchAtLoginStatus.enabled
    var registerFails = false
    private(set) var log: [String] = []
    private var completion: (@MainActor () -> Void)?

    func register() throws {
        log.append("register")
        status = statusAfterRegister
        if registerFails { throw CocoaError(.featureUnsupported) }
    }

    func unregister(completion: @escaping @MainActor () -> Void) {
        log.append("unregister")
        self.completion = completion
    }

    func finishUnregister(succeeds: Bool = true) {
        if succeeds { status = .notRegistered }
        completion?()
    }

    func unregisterWithoutWaiting() {
        log.append("unregisterNow")
        status = .notRegistered
    }

    func openSystemSettingsLoginItems() { log.append("openSettings") }
}

@MainActor
private final class FakePreviousPortico: PreviousPortico {
    var apps: [pid_t] = []
    var helperRunning = false
    private(set) var asked: [pid_t] = []

    func runningApps() -> [pid_t] { apps }
    func askToQuit(_ app: pid_t) { asked.append(app) }
    func isHelperRunning() -> Bool { helperRunning }
}
