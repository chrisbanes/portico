import Foundation

enum PortalCreationKind: String, CaseIterable, Identifiable {
    case localApp
    case remoteApp

    var id: Self { self }
}

enum PortalCreationResult: Equatable {
    case created(UUID)
    /// The reply was lost; the request stays pending and a notice explains it.
    case uncertain
}

struct PortalDestinationEdit: Equatable {
    var kind: PortalCreationKind
    var localAppPort: String
    var remoteAppScheme: RemoteAppScheme
    var remoteAppHost: String
    var remoteAppPort: String

    init(
        kind: PortalCreationKind,
        localAppPort: String = "",
        remoteAppScheme: RemoteAppScheme = .https,
        remoteAppHost: String = "",
        remoteAppPort: String = ""
    ) {
        self.kind = kind
        self.localAppPort = localAppPort
        self.remoteAppScheme = remoteAppScheme
        self.remoteAppHost = remoteAppHost
        self.remoteAppPort = remoteAppPort
    }

    init(destination: PortalDestination) {
        switch destination {
        case let .localApp(port):
            self.init(kind: .localApp, localAppPort: String(port))
        case let .remoteApp(scheme, host, port):
            self.init(
                kind: .remoteApp,
                remoteAppScheme: scheme,
                remoteAppHost: host,
                remoteAppPort: String(port)
            )
        }
    }

    func validated(name: String) throws -> PortalDestination {
        switch kind {
        case .localApp:
            let port = try PortalInputValidator.validate(name: name, port: localAppPort)
            guard let destination = PortalDestination(localAppPort: port) else {
                throw PortalValidationError.invalidPort
            }
            return destination
        case .remoteApp:
            let port = try PortalInputValidator.validate(name: name, port: remoteAppPort)
            guard let destination = PortalDestination(
                remoteAppScheme: remoteAppScheme,
                host: remoteAppHost,
                port: port
            ) else {
                throw PortalValidationError.invalidRemoteHost
            }
            return destination
        }
    }
}

struct PortalRemovalNotice: Equatable, Identifiable {
    let id: UUID
    let portalName: String
    let assignedName: String?
}

/// A change whose outcome this app does not know.
struct PendingRequestNotice: Equatable, Identifiable {
    /// The request's ID, or nil for a request file that could not be read.
    let id: UUID?
    let text: String
    let isDismissable: Bool
}

/// Projects the service's snapshots and sends it addressed commands. It holds
/// no Portal state of its own beyond the last snapshot.
@MainActor
final class PortalController: ObservableObject {
    static let manualRemovalURL = URL(
        string: "https://tailscale.com/docs/features/access-control/device-management/how-to/remove"
    )!
    static let funnelURL = URL(string: "https://tailscale.com/docs/features/tailscale-funnel")!
    static let recoveryURL = URL(
        string: "https://github.com/chrisbanes/portico/blob/main/docs/service-lifecycle.md#recovery-and-downgrade-macos"
    )!
    /// Longer than launchd's 10-second restart throttle.
    static let connectionWait: TimeInterval = 15

    @Published var portalName = ""
    @Published var localAppPort = ""
    @Published var creationKind: PortalCreationKind = .localApp
    @Published var remoteAppScheme: RemoteAppScheme = .https
    @Published var remoteAppHost = ""
    @Published var remoteAppPort = ""
    @Published private(set) var serviceStatus: ServiceStatus = .connecting
    @Published private(set) var portals: [ServicePortal] = []
    @Published private(set) var alerts: [InstallationAlert] = []
    @Published private(set) var tailnetDisplaySuffix: String?
    @Published private(set) var message: String?
    @Published private(set) var portalCreationError: String?
    @Published private(set) var isCreatingPortal = false
    @Published private(set) var creationResult: PortalCreationResult?
    @Published private(set) var localApps: [LocalAppCandidatePayload] = []
    @Published private(set) var isRefreshingLocalApps = false
    @Published private(set) var localAppsMessage: String?
    @Published private(set) var diagnosticEntries: [DiagnosticEntry] = []
    @Published private(set) var serviceReport: String?
    @Published private(set) var removalNotices: [PortalRemovalNotice] = []
    @Published private(set) var pendingRequestNotices: [PendingRequestNotice] = []
    @Published private(set) var operationalLogging: OperationalLoggingPreference = .undecided
    @Published private(set) var operationalLoggingError: String?
    @Published private(set) var launchAtLoginOffer: LaunchAtLoginOfferState = .notOffered
    @Published private(set) var hasStartupFailure = false
    /// Changes with every fact that action availability depends on.
    @Published private var requests: [TrackedRequest] = []
    @Published private var link = Link.idle

    /// Why the service cannot be expected to answer, while that is so.
    var registrationStatus: ServiceStatus? { didSet { updateServiceStatus() } }
    /// Replaces a plain reconnect when the service may need registering first.
    var onServiceRetry: (() -> Void)?
    var onFreshPortalOnline: (() -> Void)?
    /// The first snapshot of this launch, once.
    var onFirstSnapshot: ((ServiceSnapshot) -> Void)?
    /// A durable receipt for the offer, whether from the first reply or a later recovery.
    var onLaunchAtLoginOfferCommitted: ((LaunchAtLoginOfferState) -> Void)?
    var onLaunchAtLoginOfferFailed: (() -> Void)?
    var onLaunchAtLoginOfferChange: (() -> Void)?

    var isLoaded: Bool { snapshot != nil }
    var canResetTailnet: Bool { snapshot?.availability["resetTailnet"]?.available == true }
    var pendingPortals: [ServicePortal] { portals.filter { $0.lifecycle == .pendingTailnetRejection } }
    var pendingRemovalPortals: [ServicePortal] { portals.filter { $0.lifecycle == .pendingRemoval } }
    /// Whether the overview has something to recover, retry or acknowledge.
    var hasRecovery: Bool {
        serviceStatus.isTerminalFailure || serviceStatus.guidance != nil || !pendingRequestNotices.isEmpty
            || !pendingPortals.isEmpty || !removalNotices.isEmpty || !alerts.isEmpty || canResetTailnet
    }
    var invitesFirstPortal: Bool {
        isLoaded && portals.isEmpty && operationalLogging != .undecided && !hasRecovery && message == nil
    }
    var requiresAttention: Bool {
        serviceStatus.isTerminalFailure || !pendingRequestNotices.isEmpty || !pendingPortals.isEmpty
            || !pendingRemovalPortals.isEmpty || !removalNotices.isEmpty || !alerts.isEmpty || message != nil
    }

    private enum Link {
        case idle
        case connecting
        case notRunning
        case live
        case incompatible
        case unsafeEndpoint
    }

    private struct TrackedRequest {
        enum Phase {
            /// A call carrying the mutation is unanswered on this connection.
            case dispatched
            case uncertain
            /// getRequestResult is unanswered on this connection.
            case checking
            case notYetValid
            case expired
        }

        let request: PendingRequest
        var phase: Phase

        var id: UUID { request.requestID.uuid }
    }

    private let client: ManagementClient
    private let requestStore: PendingRequestStoring
    private let scheduler: PorticoScheduling
    private let uuidProvider: () -> UUID
    private let dateProvider: () -> Date
    private let openURL: (URL) -> Void
    private let copyText: (String) -> Void
    private let announce: (String) -> Void
    private let history: DiagnosticHistory
    private let diagnosticVersions: DiagnosticVersions
    private var snapshot: ServiceSnapshot?
    /// The epoch and sequence last accepted on this connection.
    private var position: (epoch: String, sequence: UInt64)?
    private var connectionDeadline: ScheduledTask?
    private var recoveryTask: ScheduledTask?
    /// Effects of accepted requests, run once their revision is visible or the
    /// connection that would show it ends.
    private var acceptedEffects: [(revision: UInt64, run: () -> Void)] = []
    /// The request behind each Portal's one sign-in this app may open.
    private var authenticationRequests: [UUID: UUID] = [:]
    private var requestedRemovals: Set<UUID> = []
    private var lastPublicAccessStatus: [UUID: PortalPublicAccessStatus] = [:]
    private var creationRequestID: UUID?
    private var loggingRestartPending = false
    private var actionMessage: String?
    private var discoveryGeneration = 0

    init(
        client: ManagementClient,
        requestStore: PendingRequestStoring,
        scheduler: PorticoScheduling,
        uuidProvider: @escaping () -> UUID = UUID.init,
        dateProvider: @escaping () -> Date = Date.init,
        history: DiagnosticHistory? = nil,
        diagnosticVersions: DiagnosticVersions = .current(),
        copyText: @escaping (String) -> Void = { _ in },
        announce: @escaping (String) -> Void = { _ in },
        openURL: @escaping (URL) -> Void
    ) {
        self.client = client
        self.requestStore = requestStore
        self.scheduler = scheduler
        self.uuidProvider = uuidProvider
        self.dateProvider = dateProvider
        self.history = history ?? DiagnosticHistory(dateProvider: dateProvider)
        self.diagnosticVersions = diagnosticVersions
        self.copyText = copyText
        self.announce = announce
        self.openURL = openURL
        self.history.onChange = { [weak self] entries in self?.diagnosticEntries = entries }
        let saved = requestStore.load()
        // Resending a sign-in could open a browser nobody asked for just now.
        requests = saved.filter { !$0.mutation.isEnrolment }.map { TrackedRequest(request: $0, phase: .uncertain) }
        if requests.count != saved.count { persistRequests() }
        updateRequestNotices()
        client.onEvent = { [weak self] event in self?.receive(event) }
    }

    // MARK: Connection

    func connect() {
        setLink(.connecting)
        client.start()
    }

    func disconnect() {
        client.stop()
        connectionLost()
        setLink(.idle)
    }

    func retryService() {
        if link == .live {
            guard actionAvailability().retryRuntime else { return }
            dispatch(.retryRuntime)
        } else if let onServiceRetry {
            onServiceRetry()
        } else {
            connect()
        }
    }

    private func receive(_ event: ManagementEvent) {
        switch event {
        case .connected:
            position = nil
            recoverRequests()
        case let .snapshot(snapshot):
            receive(snapshot)
        case let .enrolment(event):
            receive(event)
        case let .disconnected(reason):
            connectionLost()
            switch reason {
            case .incompatible: setLink(.incompatible)
            case .unsafeEndpoint: setLink(.unsafeEndpoint)
            case .unreachable, .lost: if link != .notRunning { setLink(.connecting) }
            }
        }
    }

    private func connectionLost() {
        position = nil
        authenticationRequests = [:]
        discoveryGeneration += 1
        isRefreshingLocalApps = false
        serviceReport = nil
        // The client has already settled every call, so nothing is dispatched.
        recoveryTask?.cancel()
        recoveryTask = nil
        // A receipt is final, so its effects need no snapshot that may never come.
        runAcceptedEffects { _ in true }
    }

    private func runAcceptedEffects(where isDue: (UInt64) -> Bool) {
        let effects = acceptedEffects.filter { isDue($0.revision) }
        acceptedEffects.removeAll { isDue($0.revision) }
        effects.forEach { $0.run() }
    }

    private func setLink(_ new: Link) {
        link = new
        if new != .connecting {
            connectionDeadline?.cancel()
            connectionDeadline = nil
        } else if connectionDeadline == nil {
            connectionDeadline = scheduler.schedule(after: Self.connectionWait) { [weak self] in
                self?.connectionDeadline = nil
                self?.setLink(.notRunning)
            }
        }
        updateServiceStatus()
        portals.forEach(recordPortalState)
    }

    private func updateServiceStatus() {
        let previous = serviceStatus
        let status = currentServiceStatus
        guard status != previous else { return }
        serviceStatus = status
        history.record(.service(status))
        if status == .connected {
            announce(PorticoAnnouncement.text(for: loggingRestartPending ? .preferenceRestartCompleted : .serviceConnected))
            loggingRestartPending = false
        } else if status.isTerminalFailure, !previous.isTerminalFailure {
            announce(PorticoAnnouncement.text(for: loggingRestartPending ? .preferenceRestartFailed : .serviceTerminalFailure))
            loggingRestartPending = false
        }
    }

    private var currentServiceStatus: ServiceStatus {
        if let registrationStatus { return registrationStatus }
        switch link {
        case .idle, .connecting: return .connecting
        case .notRunning: return .notRunning
        case .incompatible: return .incompatible
        case .unsafeEndpoint: return .unsafeEndpoint
        case .live: break
        }
        guard !hasStartupFailure, let service = snapshot?.service else { return .startupFailed }
        guard service.persistenceHealthy else { return .persistenceUnavailable }
        switch service.runtime {
        case .loggingChoiceRequired: return .awaitingLoggingChoice
        case .starting: return loggingRestartPending ? .restarting : .starting
        case .running: return .connected
        case .unavailable: return .runtimeUnavailable
        }
    }

    // MARK: Snapshots

    private func receive(_ new: ServiceSnapshot) {
        if let position {
            guard new.epoch == position.epoch, new.sequence > position.sequence else { return }
        }
        let isFirstOfConnection = position == nil
        position = (new.epoch, new.sequence)
        guard new.service.startupFailure == nil else {
            // Nothing loaded, so its empty Portal list says nothing about ours.
            hasStartupFailure = true
            setLink(.live)
            return
        }
        hasStartupFailure = false
        let previous = snapshot
        snapshot = new
        portals = new.portals
        alerts = new.alerts
        operationalLogging = new.operationalLogging
        tailnetDisplaySuffix = new.tailnetMagicDNSSuffix
        launchAtLoginOffer = new.launchAtLoginOffer
        // An attempt ends with the state that allowed it.
        authenticationRequests = authenticationRequests.filter { id, _ in
            portals.contains { $0.id == id && $0.lifecycle == .active && $0.desiredState == .enabled }
        }
        if link == .live {
            updateServiceStatus()
            portals.forEach(recordPortalState)
        } else {
            setLink(.live)
        }
        noteRemovals(since: previous)
        updateMessage()

        runAcceptedEffects { $0 <= new.revision }

        if previous == nil { onFirstSnapshot?(new) }
        onLaunchAtLoginOfferChange?()
        noteFreshPortals(since: previous, isFirstOfConnection: isFirstOfConnection)
        notePublicAccess(since: previous)
        if isFirstOfConnection { refreshLocalApps() }
    }

    private func noteRemovals(since previous: ServiceSnapshot?) {
        for portal in previous?.portals ?? [] {
            guard let current = portals.first(where: { $0.id == portal.id }) else {
                guard portal.lifecycle == .pendingRemoval || requestedRemovals.contains(portal.id) else { continue }
                requestedRemovals.remove(portal.id)
                removalNotices.removeAll { $0.id == portal.id }
                removalNotices.append(PortalRemovalNotice(
                    id: portal.id,
                    portalName: portal.name,
                    assignedName: portal.removalAssignedName ?? portal.connection?.assignedName
                ))
                announce(PorticoAnnouncement.text(for: .removalSucceeded))
                continue
            }
            if current.problem == .removalFailed, portal.problem != .removalFailed {
                announce(PorticoAnnouncement.text(for: .removalFailed))
            }
        }
    }

    private func noteFreshPortals(since previous: ServiceSnapshot?, isFirstOfConnection: Bool) {
        let wasOnline = Set((previous?.portals ?? []).filter(\.isFreshOnline).map(\.id))
        let online = portals.filter(\.isFreshOnline)
        let arrivals = online.filter { !wasOnline.contains($0.id) }
        // Portals the service already had online before this launch are not news.
        if previous != nil {
            arrivals.forEach { _ in announce(PorticoAnnouncement.text(for: .portalOnline)) }
        }
        if !arrivals.isEmpty || (isFirstOfConnection && !online.isEmpty) { onFreshPortalOnline?() }
    }

    private func notePublicAccess(since previous: ServiceSnapshot?) {
        let activePortals = portals.filter { $0.lifecycle == .active }
        let activeIDs = Set(activePortals.map(\.id))
        lastPublicAccessStatus = lastPublicAccessStatus.filter { activeIDs.contains($0.key) }

        if previous == nil {
            for portal in activePortals {
                if let status = portal.connection?.publicAccessStatus {
                    lastPublicAccessStatus[portal.id] = status
                }
            }
            return
        }

        for portal in activePortals {
            guard let connection = portal.connection,
                  let status = connection.publicAccessStatus
            else { continue }
            if connection.freshness == .lastKnown, status != .off { continue }
            if portal.publicAccess == .private, status != .off { continue }

            let previousStatus = lastPublicAccessStatus[portal.id]
            guard status != previousStatus else { continue }
            lastPublicAccessStatus[portal.id] = status
            if status == .off, previousStatus == nil { continue }

            switch status {
            case .off: announce(PorticoAnnouncement.text(for: .publicAccessOff(portalName: portal.name)))
            case .publishing: announce(PorticoAnnouncement.text(for: .publicAccessPublishing(portalName: portal.name)))
            case .enabled: announce(PorticoAnnouncement.text(for: .publicAccessEnabled(portalName: portal.name)))
            case .blocked: announce(PorticoAnnouncement.text(for: .publicAccessBlocked(portalName: portal.name)))
            }
        }
    }

    /// Facts are stale once this app stops hearing from the service, or when
    /// the service itself only remembers them.
    func isStale(_ portal: ServicePortal) -> Bool {
        !isLive || portal.connection?.freshness == .lastKnown
    }

    private var isLive: Bool { link == .live && !hasStartupFailure }

    private func updateMessage() {
        message = actionMessage ?? problemMessage
    }

    private var problemMessage: String? {
        guard isLive else { return nil }
        let problems = Set(portals.compactMap(\.problem))
        if problems.contains(.removalFailed) {
            return "Portal removal could not be completed. Retry when ready."
        }
        if problems.contains(.cleanupFailed) {
            return "Local cleanup will be retried the next time the background service starts."
        }
        return problems.isEmpty ? nil : "Some Portals could not be reconciled."
    }

    // MARK: Requests

    /// Whether a mutation may be sent now, apart from the service's own hints.
    private func canSend(portalID: UUID?, method: String) -> Bool {
        isLive && acceptedEffects.isEmpty && !requests.contains {
            // One change at a time keeps the expected revision meaningful, and an
            // unknown outcome blocks another attempt at the same target.
            $0.phase == .dispatched
                || (portalID == nil ? $0.request.mutation.method == method : $0.request.mutation.portalID == portalID)
        }
    }

    private func dispatch(_ mutation: ManagementMutation, requestID: UUID? = nil) {
        guard let snapshot, canSend(portalID: mutation.portalID, method: mutation.method) else { return }
        let request = PendingRequest(
            requestID: requestID ?? uuidProvider(),
            issuedAt: dateProvider(),
            expectedRevision: snapshot.revision,
            mutation: mutation
        )
        requests.append(TrackedRequest(request: request, phase: .dispatched))
        guard persistRequests() else {
            requests.removeLast()
            fail(request, with: nil)
            return
        }
        actionMessage = nil
        updateMessage()
        send(request)
    }

    private func send(_ request: PendingRequest) {
        client.send(request) { [weak self] outcome in
            guard let self, self.isTracked(request) else { return }
            switch outcome {
            case let .accepted(receipt): self.accept(request, receipt)
            case let .rejected(error): self.receive(error, for: request)
            case .uncertain: self.becomeUncertain(request, retryAfter: 2)
            }
        }
    }

    private func receive(_ error: ManagementError, for request: PendingRequest) {
        switch error.code {
        case .resultExpired, .requestConflict:
            setPhase(.expired, for: request)
            creationBecameUncertain(request)
        case .requestNotYetValid:
            setPhase(.notYetValid, for: request)
            creationBecameUncertain(request)
            scheduleRecovery(after: 30)
        case .unsupportedState:
            // Only a restarted service can answer, and that is a new connection.
            becomeUncertain(request, retryAfter: nil)
        default:
            if error.retryable {
                // A failed commit may still be durable, so this is not a refusal.
                becomeUncertain(request, retryAfter: 5)
            } else {
                forget(request)
                fail(request, with: error)
            }
        }
    }

    private func accept(_ request: PendingRequest, _ receipt: ManagementReceipt) {
        let effect: () -> Void = { [weak self] in self?.applyAcceptance(of: request, receipt) }
        // Queue before forgetting, so no moment allows a second change.
        if let revision = snapshot?.revision, revision < receipt.acceptedRevision, isLive {
            acceptedEffects.append((receipt.acceptedRevision, effect))
            forget(request)
        } else {
            forget(request)
            effect()
        }
    }

    private func applyAcceptance(of request: PendingRequest, _ receipt: ManagementReceipt) {
        switch request.mutation {
        case .createPortal:
            guard creationRequestID == receipt.requestID, let portalID = receipt.portalID else { return }
            finishCreation(.created(portalID))
        case let .setLaunchAtLoginOffer(state):
            onLaunchAtLoginOfferCommitted?(state)
        case .setOperationalLogging where receipt.outcome == .noOp:
            loggingRestartPending = false
        default:
            break
        }
    }

    private func fail(_ request: PendingRequest, with error: ManagementError?) {
        let conflict = error?.code == .revisionConflict
            ? "Something else changed first, so this was not done. Review the current state and try again."
            : nil
        switch request.mutation {
        case .createPortal:
            if creationRequestID == request.requestID.uuid {
                creationRequestID = nil
                isCreatingPortal = false
                portalCreationError = conflict ?? (error?.code == .invalidRequest
                    ? "Enter a lower-case DNS label and valid destination details."
                    : "The Portal could not be saved.")
            } else {
                actionMessage = conflict ?? "The Portal could not be saved."
            }
        case .setOperationalLogging:
            loggingRestartPending = false
            operationalLoggingError = conflict ?? "The operational-support logging setting could not be saved."
            actionMessage = operationalLoggingError
        case .setLaunchAtLoginOffer:
            onLaunchAtLoginOfferFailed?()
        case .setDesiredState, .setDestination:
            actionMessage = conflict ?? "The Portal could not be saved."
        case let .removePortal(id):
            requestedRemovals.remove(id)
            actionMessage = conflict ?? "The Portal could not be saved for removal."
        case .retryRemoval:
            actionMessage = conflict ?? "Portal removal could not be completed. Retry when ready."
        case .setPublicAccess:
            actionMessage = conflict ?? "Public Access could not be changed."
        case .retryPublicAccess:
            actionMessage = conflict ?? "Public Access could not be retried."
        case let .resumeEnrolment(id):
            authenticationRequests[id] = nil
            actionMessage = conflict ?? "Authentication could not be started."
        case .dismissAlert:
            actionMessage = conflict ?? "The warning could not be dismissed."
        case .resetTailnet:
            actionMessage = conflict ?? "The tailnet binding could not be reset."
        case .retryRuntime:
            actionMessage = conflict ?? "The background service could not be retried."
        }
        updateMessage()
    }

    private func becomeUncertain(_ request: PendingRequest, retryAfter delay: TimeInterval?) {
        if case let .resumeEnrolment(id) = request.mutation {
            forget(request)
            // The attempt may still deliver its URL while this connection lives.
            if !isLive { authenticationRequests[id] = nil }
            actionMessage = "Authentication could not be confirmed. Authenticate again if your browser does not open."
            updateMessage()
            return
        }
        setPhase(.uncertain, for: request)
        if case .setOperationalLogging = request.mutation { loggingRestartPending = false }
        creationBecameUncertain(request)
        if let delay { scheduleRecovery(after: delay) }
    }

    private func scheduleRecovery(after delay: TimeInterval) {
        recoveryTask?.cancel()
        recoveryTask = scheduler.schedule(after: delay) { [weak self] in
            self?.recoveryTask = nil
            self?.recoverRequests()
        }
    }

    private func recoverRequests() {
        for tracked in requests where tracked.phase == .uncertain || tracked.phase == .notYetValid {
            let request = tracked.request
            setPhase(.checking, for: request)
            client.requestResult(for: request) { [weak self] result in
                guard let self, self.isTracked(request) else { return }
                switch result {
                case let .success(.receipt(receipt)):
                    self.accept(request, receipt)
                case .success(.notAccepted):
                    self.setPhase(.dispatched, for: request)
                    self.send(request)
                case let .failure(.service(error)) where error.code == .invalidRequest:
                    // Asking differently cannot help, and nothing was learned.
                    self.setPhase(.expired, for: request)
                case let .failure(.service(error)):
                    self.receive(error, for: request)
                case .failure(.disconnected):
                    self.setPhase(.uncertain, for: request)
                }
            }
        }
    }

    func dismissPendingRequestNotice(id: UUID?) {
        guard let id else {
            requestStore.acknowledgeUnreadableRequests()
            updateRequestNotices()
            return
        }
        guard let tracked = requests.first(where: { $0.id == id && $0.phase == .expired }) else { return }
        forget(tracked.request)
    }

    private func isTracked(_ request: PendingRequest) -> Bool {
        requests.contains { $0.request == request }
    }

    private func setPhase(_ phase: TrackedRequest.Phase, for request: PendingRequest) {
        guard let index = requests.firstIndex(where: { $0.request == request }) else { return }
        requests[index].phase = phase
        updateRequestNotices()
    }

    private func forget(_ request: PendingRequest) {
        requests.removeAll { $0.request == request }
        // If this save fails, the next launch only recovers a settled request.
        persistRequests()
        updateRequestNotices()
    }

    @discardableResult
    private func persistRequests() -> Bool {
        (try? requestStore.save(requests.map(\.request))) != nil
    }

    private func updateRequestNotices() {
        var notices = requests.compactMap { tracked -> PendingRequestNotice? in
            let subject = describe(tracked.request.mutation)
            switch tracked.phase {
            case .dispatched:
                return nil
            case .uncertain, .checking:
                return PendingRequestNotice(
                    id: tracked.id,
                    text: "Portico does not know yet whether \(subject) took effect. It will check with the background service.",
                    isDismissable: false
                )
            case .notYetValid:
                return PendingRequestNotice(
                    id: tracked.id,
                    text: "The background service cannot confirm \(subject) yet because this Mac’s clock has moved back. Portico will keep checking.",
                    isDismissable: false
                )
            case .expired:
                return PendingRequestNotice(
                    id: tracked.id,
                    text: "Portico cannot find out whether \(subject) took effect. Check your Portals before trying again.",
                    isDismissable: true
                )
            }
        }
        if requestStore.hasUnreadableRequests {
            notices.append(PendingRequestNotice(
                id: nil,
                text: "Portico could not read its record of unfinished changes, so a recent change may or may not have taken effect. Check your Portals before trying again.",
                isDismissable: true
            ))
        }
        if notices != pendingRequestNotices { pendingRequestNotices = notices }
    }

    private func describe(_ mutation: ManagementMutation) -> String {
        let portal = mutation.portalID.flatMap { id in portals.first { $0.id == id }?.name }
        let name = portal.map { "Portal “\($0)”" } ?? "a Portal"
        switch mutation {
        case let .createPortal(name, _, _): return "creating Portal “\(name)”"
        case .setDesiredState(_, .enabled): return "starting \(name)"
        case .setDesiredState(_, .stopped): return "stopping \(name)"
        case .setDestination: return "changing the destination of \(name)"
        case .setLaunchAtLoginOffer: return "saving the launch at login choice"
        case .setOperationalLogging: return "changing operational-support logging"
        case .removePortal, .retryRemoval: return "removing \(name)"
        case .setPublicAccess(_, .public): return "making \(name) public"
        case .setPublicAccess(_, .private): return "making \(name) private"
        case .retryPublicAccess: return "retrying Public Access for \(name)"
        case .resumeEnrolment: return "authenticating \(name)"
        case .dismissAlert: return "dismissing a warning"
        case .resetTailnet: return "resetting the tailnet"
        case .retryRuntime: return "retrying the background service"
        }
    }

    // MARK: Creation

    func selectLocalApp(_ candidate: LocalAppCandidatePayload) {
        guard creationKind == .localApp, localApps.contains(candidate) else { return }
        localAppPort = String(candidate.localAppPort)
        if portalName.isEmpty, let suggestion = candidate.suggestedPortalName {
            portalName = suggestion
        }
    }

    /// Sends the draft. Returns a validation error for the field to correct; the
    /// outcome arrives in `creationResult` or `portalCreationError`.
    @discardableResult
    func addPortal() -> PortalValidationError? {
        guard !isCreatingPortal else { return nil }
        guard operationalLogging != .undecided else {
            actionMessage = "Choose an operational-support logging setting before adding a Portal."
            updateMessage()
            return nil
        }
        let destination: PortalDestination
        do {
            destination = try newPortalDestination()
        } catch {
            portalCreationError = "Enter a lower-case DNS label and valid destination details."
            return error as? PortalValidationError
        }
        guard actionAvailability().addPortal else { return nil }
        creationResult = nil
        portalCreationError = nil
        let requestID = uuidProvider()
        creationRequestID = requestID
        isCreatingPortal = true
        dispatch(.createPortal(name: portalName, destination: destination, publicAccess: .private), requestID: requestID)
        return nil
    }

    private func creationBecameUncertain(_ request: PendingRequest) {
        guard creationRequestID == request.requestID.uuid else { return }
        finishCreation(.uncertain)
    }

    private func finishCreation(_ result: PortalCreationResult) {
        creationRequestID = nil
        isCreatingPortal = false
        discardPortalDraft()
        creationResult = result
    }

    func discardPortalDraft() {
        portalName = ""
        localAppPort = ""
        creationKind = .localApp
        remoteAppScheme = .https
        remoteAppHost = ""
        remoteAppPort = ""
        discoveryGeneration += 1
        localApps = []
        isRefreshingLocalApps = false
        localAppsMessage = nil
        portalCreationError = nil
        creationResult = nil
    }

    func refreshLocalApps() {
        guard actionAvailability().refreshLocalApps else { return }
        discoveryGeneration += 1
        let generation = discoveryGeneration
        isRefreshingLocalApps = true
        localAppsMessage = nil
        client.discoverLocalApps { [weak self] result in
            guard let self, self.discoveryGeneration == generation else { return }
            self.isRefreshingLocalApps = false
            switch result {
            case let .success(candidates):
                self.localApps = candidates
            case .failure:
                self.localAppsMessage = "Local Apps could not be refreshed."
            }
        }
    }

    private func newPortalDestination() throws -> PortalDestination {
        try PortalDestinationEdit(
            kind: creationKind,
            localAppPort: localAppPort,
            remoteAppScheme: remoteAppScheme,
            remoteAppHost: remoteAppHost,
            remoteAppPort: remoteAppPort
        ).validated(name: portalName)
    }

    // MARK: Commands

    func setOperationalLogging(_ preference: OperationalLoggingPreference) {
        guard preference != .undecided, preference != operationalLogging,
              actionAvailability().setOperationalLogging
        else { return }
        operationalLoggingError = nil
        loggingRestartPending = true
        dispatch(.setOperationalLogging(preference))
    }

    /// False means nothing was sent; otherwise the outcome arrives through
    /// `onLaunchAtLoginOfferCommitted` or `onLaunchAtLoginOfferFailed`.
    func commitLaunchAtLoginOffer(_ state: LaunchAtLoginOfferState) -> Bool {
        guard actionAvailability().setLaunchAtLoginOffer else { return false }
        dispatch(.setLaunchAtLoginOffer(state))
        return true
    }

    func startPortal(id: UUID) {
        guard availability(id)?.start == true else { return }
        dispatch(.setDesiredState(portalID: id, state: .enabled))
    }

    func stopPortal(id: UUID) {
        guard availability(id)?.stop == true else { return }
        dispatch(.setDesiredState(portalID: id, state: .stopped))
    }

    func removePortal(id: UUID) {
        guard availability(id)?.remove == true else { return }
        requestedRemovals.insert(id)
        dispatch(.removePortal(portalID: id))
    }

    func retryRemoval(id: UUID) {
        guard availability(id)?.retryRemoval == true else { return }
        dispatch(.retryRemoval(portalID: id))
    }

    /// The user confirmed exposing this one destination, so any other needs a new warning.
    func makePublic(id: UUID, confirmedDestination: PortalDestination) {
        guard portals.first(where: { $0.id == id })?.destination == confirmedDestination,
              availability(id)?.makePublic == true
        else { return }
        dispatch(.setPublicAccess(portalID: id, publicAccess: .public))
    }

    func makePrivate(id: UUID) {
        guard availability(id)?.makePrivate == true else { return }
        dispatch(.setPublicAccess(portalID: id, publicAccess: .private))
    }

    func retryPublicAccess(id: UUID) {
        guard availability(id)?.retryPublicAccess == true else { return }
        dispatch(.retryPublicAccess(portalID: id))
    }

    func dismissRemovalNotice(id: UUID) {
        removalNotices.removeAll { $0.id == id }
    }

    func updateDestination(id: UUID, edit: PortalDestinationEdit) {
        guard let portal = portals.first(where: { $0.id == id && $0.lifecycle == .active }) else { return }
        guard let destination = try? edit.validated(name: portal.name) else {
            actionMessage = "Enter valid destination details."
            updateMessage()
            return
        }
        guard portal.publicAccess != .public || destination.isLocalApp else {
            actionMessage = PortalPresentation.remoteAppNeedsPrivate
            updateMessage()
            return
        }
        guard actionAvailability(for: portal, editedDestination: edit).editDestination else { return }
        dispatch(.setDestination(portalID: id, destination: destination))
    }

    func authenticate(id: UUID) {
        guard availability(id)?.authenticate == true else { return }
        let requestID = uuidProvider()
        authenticationRequests[id] = requestID
        dispatch(.resumeEnrolment(portalID: id), requestID: requestID)
    }

    private func receive(_ event: EnrolmentEvent) {
        guard authenticationRequests[event.portalID] == event.requestID else { return }
        authenticationRequests[event.portalID] = nil
        switch event.event {
        case .cancelled:
            break
        case .failed:
            actionMessage = "Authentication could not be started."
            updateMessage()
        case .authenticationURL:
            guard let url = event.url.flatMap(URL.init(string:)), url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty
            else { return }
            openURL(url)
        }
    }

    func dismissAlert(id: UUID) {
        guard actionAvailability().dismissAlert, alerts.contains(where: { $0.id == id }) else { return }
        dispatch(.dismissAlert(alertID: id))
    }

    func resetTailnet(confirmed: Bool) {
        guard confirmed, actionAvailability().resetTailnet else { return }
        dispatch(.resetTailnet)
    }

    func copyPortalURL(id: UUID) {
        guard availability(id)?.copyPortalURL == true, let url = portalURL(id) else { return }
        copyText(url.absoluteString)
    }

    func openPortalURL(id: UUID) {
        guard availability(id)?.openPortalURL == true, let url = portalURL(id), url.scheme == "https" else { return }
        openURL(url)
    }

    func openExternalURL(_ url: URL) {
        openURL(url)
    }

    private func portalURL(_ id: UUID) -> URL? {
        portals.first { $0.id == id }?.connection?.portalURL
    }

    private func availability(_ id: UUID) -> PortalActionAvailability? {
        portals.first { $0.id == id }.map { actionAvailability(for: $0) }
    }

    func actionAvailability(
        for portal: ServicePortal? = nil,
        editedDestination: PortalDestinationEdit? = nil
    ) -> PortalActionAvailability {
        let destination = portal.flatMap { portal in
            (try? editedDestination?.validated(name: portal.name)).flatMap { $0 == portal.destination ? nil : $0 }
        }
        return PortalActionAvailability(context: PortalActionContext(
            isLive: isLive,
            canSendInstallation: { self.canSend(portalID: nil, method: $0) },
            canSendPortal: portal.map { canSend(portalID: $0.id, method: "") } ?? false,
            installationHints: snapshot?.availability ?? [:],
            portal: portal,
            editedDestination: destination,
            isDraftValid: (try? newPortalDestination()) != nil,
            isRefreshingLocalApps: isRefreshingLocalApps
        ))
    }

    // MARK: Diagnostics

    func refreshDiagnostics() {
        guard link == .live else { return }
        client.diagnostics { [weak self] result in
            guard let self, self.link == .live else { return }
            self.serviceReport = try? result.get()
        }
    }

    func diagnosticReport() -> String {
        DiagnosticReportRenderer.render(
            versions: diagnosticVersions,
            status: serviceStatus,
            serviceReport: serviceReport,
            history: history.entries
        )
    }

    func copyDiagnosticReport() {
        copyText(diagnosticReport())
    }

    private func recordPortalState(_ portal: ServicePortal) {
        guard portal.lifecycle == .active else { return }
        history.record(.portal(
            name: portal.name,
            desired: portal.desiredState,
            tailscale: portal.connection?.state,
            publicAccess: portal.publicAccess,
            publicAccessStatus: portal.connection?.publicAccessStatus,
            reachability: portal.reachability ?? .unknown,
            stale: isStale(portal)
        ))
    }

    // MARK: Wording

    func removalWarningText(for portal: ServicePortal) -> String {
        let assignedName = portal.connection?.assignedName ?? portal.removalAssignedName
        let device = assignedName.map { " The Tailscale device “\($0)”" }
            ?? " Its remote Tailscale device"
        return "Remove Portal “\(portal.name)” from this Mac? This permanently deletes its local configuration and local Tailscale identity state.\(device) may remain in the tailnet and may require manual removal."
    }

    func removalNoticeText(for notice: PortalRemovalNotice) -> String {
        let device = notice.assignedName.map { " The Tailscale device “\($0)”" }
            ?? " Its remote Tailscale device"
        return "Removed Portal “\(notice.portalName)” from this Mac.\(device) may remain in the tailnet and may require manual removal."
    }

    func pendingRemovalWarningText(for portal: ServicePortal) -> String {
        let device = portal.removalAssignedName.map { " The Tailscale device “\($0)”" }
            ?? " Its remote Tailscale device"
        return "Removing Portal “\(portal.name)” from this Mac permanently deletes its local configuration and local Tailscale identity state.\(device) may remain in the tailnet and may require manual removal."
    }

    func pendingWarningText(for portal: ServicePortal) -> String {
        "Removing \(portal.name) from a different tailnet. Local cleanup is in progress; its remote node may still require manual removal."
    }

    func completedWarningText(for alert: InstallationAlert) -> String {
        let node = alert.assignedName.map { " \($0)" } ?? ""
        let expected = alert.expectedMagicDNSSuffix.map { " Expected tailnet: \($0)." } ?? ""
        let rejected = alert.rejectedMagicDNSSuffix.map { " Rejected tailnet: \($0)." } ?? ""
        return "Portico removed \(alert.portalName)'s local configuration and identity state after it joined a different tailnet. The remote node\(node) may remain and may require manual removal.\(expected)\(rejected)"
    }
}

extension ServicePortal {
    var localAppPort: UInt16? { destination.localAppPort }

    /// Saved private, but the service has not closed the public listener yet.
    var isPublicAccessTurningOff: Bool {
        publicAccess == .private
            && (connection?.publicAccessStatus == .enabled || connection?.publicAccessStatus == .publishing)
    }

    var isPublicAccessBlocked: Bool {
        publicAccess == .public && connection?.publicAccessStatus == .blocked
    }

    var isFreshOnline: Bool {
        lifecycle == .active && connection?.state == .online && connection?.freshness == .current
    }
}

private extension ManagementMutation {
    var isEnrolment: Bool {
        if case .resumeEnrolment = self { return true }
        return false
    }
}
