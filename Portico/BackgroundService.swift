import AppKit
import CryptoKit
import Darwin
import ServiceManagement

@MainActor
protocol BackgroundServiceAgent: AnyObject {
    var status: LaunchAtLoginStatus { get }
    /// SHA-256 hex digest of the bundled service executable, or nil if unreadable.
    var bundledServiceIdentity: String? { get }

    func register() throws
    /// Completes once the service process has ended, so registering again is safe.
    func unregister(completion: @escaping @MainActor () -> Void)
    func unregisterWithoutWaiting()
    func openSystemSettingsLoginItems()
}

/// Copies of Portico from before the service, which own Portals themselves.
@MainActor
protocol PreviousPortico: AnyObject {
    func runningApps() -> [pid_t]
    func askToQuit(_ app: pid_t)
    func isHelperRunning() -> Bool
}

/// Registers the bundled service, and only after every process that could still
/// write the same state has exited.
@MainActor
final class BackgroundService: ObservableObject {
    enum State: Equatable {
        case waitingForPrevious
        case previousStillRunning
        case requiresApproval
        case registrationFailed
        /// Eligible to run, which says nothing about whether it is running.
        case registered
        case turningOff
        case turnedOff
    }

    static let turnedOffKey = "BackgroundServiceTurnedOff"
    static let registeredIdentityKey = "BackgroundServiceRegisteredIdentity"
    static let quitPollInterval: TimeInterval = 0.5
    static let quitPollLimit = 40
    static let approvalPollInterval: TimeInterval = 2

    @Published private(set) var state = State.waitingForPrevious
    @Published private(set) var errorMessage: String?
    /// The user has to do something before Portals can run.
    var onNeedsAttention: (() -> Void)?

    var canTurnOff: Bool {
        switch state {
        case .previousStillRunning, .requiresApproval, .registrationFailed, .registered: true
        case .waitingForPrevious, .turningOff, .turnedOff: false
        }
    }

    private let agent: BackgroundServiceAgent
    private let previous: PreviousPortico
    private let controller: PortalController
    private let scheduler: PorticoScheduling
    private let defaults: UserDefaults
    private var poll: ScheduledTask?
    private var askedToQuit: Set<pid_t> = []

    init(
        agent: BackgroundServiceAgent,
        previous: PreviousPortico,
        controller: PortalController,
        scheduler: PorticoScheduling,
        defaults: UserDefaults = .standard
    ) {
        self.agent = agent
        self.previous = previous
        self.controller = controller
        self.scheduler = scheduler
        self.defaults = defaults
        controller.onServiceRetry = { [weak self] in self?.retry() }
    }

    func start() {
        if defaults.bool(forKey: Self.turnedOffKey) {
            // An earlier turn-off may not have finished.
            if isRegistered { turnOff() } else { enter(.turnedOff) }
        } else {
            activate()
        }
    }

    func retry() {
        switch state {
        case .registered where agent.status == .enabled: controller.connect()
        case .registered, .previousStillRunning, .registrationFailed: activate()
        case .requiresApproval: checkApproval()
        case .waitingForPrevious, .turningOff, .turnedOff: break
        }
    }

    /// Call when the app becomes active, since approval changes in System Settings.
    func refresh() {
        if state == .requiresApproval {
            checkApproval()
        } else if state == .registered, agent.status == .requiresApproval {
            enter(.requiresApproval)
        }
    }

    func turnOff() {
        guard state != .turningOff else { return }
        errorMessage = nil
        defaults.set(true, forKey: Self.turnedOffKey)
        enter(.turningOff)
        agent.unregister { [weak self] in
            guard let self else { return }
            if self.isRegistered {
                self.defaults.set(false, forKey: Self.turnedOffKey)
                self.enter(self.agent.status == .enabled ? .registered : .requiresApproval)
                self.errorMessage = "The background service could not be turned off."
            } else {
                self.enter(.turnedOff)
            }
        }
    }

    func turnOn() {
        guard state == .turnedOff else { return }
        defaults.set(false, forKey: Self.turnedOffKey)
        activate()
    }

    func openLoginItemsSettings() {
        agent.openSystemSettingsLoginItems()
    }

    /// Nothing watches for an older Portico once this app quits, so an approval
    /// given after that must not start the service.
    func applicationWillTerminate() {
        if state == .requiresApproval { agent.unregisterWithoutWaiting() }
    }

    private var isRegistered: Bool { agent.status == .enabled || agent.status == .requiresApproval }

    private var hasCurrentIdentity: Bool {
        guard let bundled = agent.bundledServiceIdentity,
              let recorded = defaults.string(forKey: Self.registeredIdentityKey)
        else { return false }
        return recorded == bundled
    }

    private func activate() {
        errorMessage = nil
        // Registration already followed a completed cutover for this bundled service.
        if agent.status == .enabled, hasCurrentIdentity { return enter(.registered) }
        cutOver()
    }

    private func cutOver() {
        enter(.waitingForPrevious)
        askedToQuit = []
        guard isRegistered else { return waitForPrevious() }
        agent.unregister { [weak self] in
            guard let self else { return }
            guard !self.isRegistered else { return self.enter(.registrationFailed) }
            self.waitForPrevious()
        }
    }

    private func waitForPrevious(polls: Int = 0) {
        // Apps first: a helper outlives its app, never the reverse.
        let apps = previous.runningApps()
        for app in apps where askedToQuit.insert(app).inserted { previous.askToQuit(app) }
        guard !apps.isEmpty || previous.isHelperRunning() else { return register() }
        guard polls < Self.quitPollLimit else { return enter(.previousStillRunning) }
        poll = scheduler.schedule(after: Self.quitPollInterval) { [weak self] in
            self?.waitForPrevious(polls: polls + 1)
        }
    }

    private func register() {
        // A service that needs approval also throws, so the status decides.
        let threw: Bool
        do {
            try agent.register()
            threw = false
        } catch {
            threw = true
        }
        switch agent.status {
        case .enabled:
            if !threw { recordBundledIdentity() }
            enter(.registered)
        case .requiresApproval:
            recordBundledIdentity()
            enter(.requiresApproval)
        case .notRegistered, .notFound:
            enter(.registrationFailed)
        }
    }

    private func recordBundledIdentity() {
        if let identity = agent.bundledServiceIdentity {
            defaults.set(identity, forKey: Self.registeredIdentityKey)
        } else {
            defaults.removeObject(forKey: Self.registeredIdentityKey)
        }
    }

    private func checkApproval() {
        guard previous.runningApps().isEmpty, !previous.isHelperRunning() else { return cutOver() }
        switch agent.status {
        case .enabled: enter(.registered)
        case .requiresApproval: scheduleApprovalCheck()
        case .notRegistered, .notFound: enter(.registrationFailed)
        }
    }

    private func scheduleApprovalCheck() {
        poll?.cancel()
        poll = scheduler.schedule(after: Self.approvalPollInterval) { [weak self] in self?.checkApproval() }
    }

    private func enter(_ new: State) {
        poll?.cancel()
        poll = nil
        let wasRegistered = state == .registered
        state = new
        controller.registrationStatus = new.serviceStatus
        if new == .registered {
            controller.connect()
        } else if wasRegistered {
            controller.disconnect()
        }
        if new == .requiresApproval { scheduleApprovalCheck() }
        if new.serviceStatus?.isTerminalFailure == true { onNeedsAttention?() }
    }
}

extension BackgroundService.State {
    /// What to show instead of the connection, or nil when the connection says it.
    var serviceStatus: ServiceStatus? {
        switch self {
        case .waitingForPrevious: .waitingForPrevious
        case .previousStillRunning: .previousStillRunning
        case .requiresApproval: .requiresApproval
        case .registrationFailed: .registrationFailed
        case .registered: nil
        case .turningOff: .turningOff
        case .turnedOff: .turnedOff
        }
    }
}

final class ServiceManagementBackgroundServiceAgent: BackgroundServiceAgent {
    private let service: SMAppService
    private let bundle: Bundle

    init(variant: AppVariant, bundle: Bundle = .main) {
        service = .agent(plistName: variant.servicePlistName)
        self.bundle = bundle
    }

    var status: LaunchAtLoginStatus { LaunchAtLoginStatus(service.status) }

    private(set) lazy var bundledServiceIdentity: String? = Self.fileSHA256(
        at: bundle.bundleURL.appendingPathComponent("Contents/Helpers/portico-service")
    )

    static func fileSHA256(at url: URL) -> String? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            return nil
        }
    }

    func register() throws { try service.register() }

    func unregister(completion: @escaping @MainActor () -> Void) {
        service.unregister { _ in DispatchQueue.main.async { completion() } }
    }

    func unregisterWithoutWaiting() { try? service.unregister() }

    func openSystemSettingsLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

final class RunningPreviousPortico: PreviousPortico {
    private let variant: AppVariant

    init(variant: AppVariant) {
        self.variant = variant
    }

    func runningApps() -> [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: variant.bundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier != getpid() }
            .map(\.processIdentifier)
    }

    func askToQuit(_ app: pid_t) {
        guard let application = NSRunningApplication(processIdentifier: app),
              application.bundleIdentifier == variant.bundleIdentifier
        else { return }
        application.terminate()
    }

    func isHelperRunning() -> Bool {
        guard let processes = Self.userProcesses() else { return true }
        return processes.contains { process in
            Self.isHelper(name: process.name, supportDirectory: variant.supportDirectoryName) {
                Self.arguments(of: process.id)
            }
        }
    }

    /// Whether a process is a released helper for this variant's state. One
    /// whose arguments cannot be read counts, because it may be.
    static func isHelper(name: String, supportDirectory: String, arguments: () -> [String]?) -> Bool {
        guard name == "portico-helper" else { return false }
        guard let arguments = arguments() else { return true }
        return arguments.contains { $0.hasSuffix("/Application Support/\(supportDirectory)/tsnet") }
    }

    /// This user's live processes, or nil when the system will not list them.
    static func userProcesses() -> [(id: pid_t, name: String)]? {
        var request = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        let stride = MemoryLayout<kinfo_proc>.stride
        var size = 0
        guard sysctl(&request, 4, nil, &size, nil, 0) == 0 else { return nil }
        // Room for processes that start between the two calls.
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = processes.count * stride
        guard sysctl(&request, 4, &processes, &size, nil, 0) == 0 else { return nil }
        return processes.prefix(size / stride).filter { Int32($0.kp_proc.p_stat) != SZOMB }.map { process in
            let name = withUnsafeBytes(of: process.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return (process.kp_proc.p_pid, name)
        }
    }

    static func arguments(of process: pid_t) -> [String]? {
        var request = [CTL_KERN, KERN_PROCARGS2, process]
        var size = 0
        guard sysctl(&request, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // Layout: argument count, executable path, NUL padding, then the arguments.
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        let strings = bytes[MemoryLayout<Int32>.size..<size]
            .drop { $0 != 0 }
            .drop { $0 == 0 }
            .split(separator: 0, omittingEmptySubsequences: false)
        guard count > 0, strings.count >= count else { return nil }
        return strings.prefix(Int(count)).map { String(decoding: $0, as: UTF8.self) }
    }
}
