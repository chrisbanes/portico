import Foundation

#if DEBUG

/// Scenarios for the native UI tests. Each one starts a fake service boundary
/// in a known state; the domain matrices are tested without a window.
enum UITestScenario: String {
    case firstRun = "first-run"
    case serviceUnavailable = "service-unavailable"
    case creation
    case management
    case online
    case resetEligible = "reset-eligible"
}

struct UITestLaunchConfiguration {
    let scenario: UITestScenario
    let rootURL: URL

    static var current: UITestLaunchConfiguration? {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("--ui-testing"),
              let rawScenario = process.environment["PORTICO_UI_TEST_SCENARIO"],
              let scenario = UITestScenario(rawValue: rawScenario),
              let root = process.environment["PORTICO_UI_TEST_ROOT"]
        else { return nil }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        guard rootURL.deletingLastPathComponent().path == "/private/tmp",
              rootURL.lastPathComponent.hasPrefix("PorticoUITests-")
        else { return nil }
        return UITestLaunchConfiguration(scenario: scenario, rootURL: rootURL)
    }
}

extension ServicePortal {
    /// A Portal with the hints the service would send for it.
    static func fixture(
        id: UUID = UUID(),
        name: String = "portal-one",
        destination: PortalDestination = .localApp(port: 8080),
        publicAccess: PortalPublicAccess = .private,
        desiredState: PortalDesiredState = .enabled,
        lifecycle: PortalLifecycle = .active,
        state: PortalTailscaleState? = .online,
        publicAccessStatus: PortalPublicAccessStatus? = .off,
        freshness: PortalConnection.Freshness = .current,
        problem: Problem? = nil,
        removalAssignedName: String? = nil
    ) -> ServicePortal {
        var portal = ServicePortal(
            id: id,
            name: name,
            destination: destination,
            publicAccess: publicAccess,
            desiredState: desiredState,
            lifecycle: lifecycle,
            connection: state.map {
                PortalConnection(
                    state: $0,
                    publicAccessStatus: publicAccessStatus,
                    assignedName: "\(name)-1",
                    magicDNSSuffix: "example.ts.net",
                    portalURL: URL(string: "https://\(name)-1.example.ts.net"),
                    addresses: ["100.64.0.10"],
                    freshness: freshness
                )
            },
            problem: problem,
            reachability: destination.isLocalApp ? .reachable : nil,
            removalAssignedName: removalAssignedName,
            availability: [:]
        )
        portal.updateHints()
        return portal
    }

    mutating func updateHints() {
        let active = lifecycle == .active
        let current = connection?.freshness == .current
        func hint(_ available: Bool) -> ServiceAvailability {
            ServiceAvailability(available: available, reason: available ? nil : .notAvailable)
        }
        availability = [
            "start": hint(active && desiredState == .stopped),
            "stop": hint(active && desiredState == .enabled),
            "setDestination": hint(active),
            "selectRemoteApp": hint(active && publicAccess == .private),
            "makePublic": hint(active && publicAccess == .private && destination.isLocalApp),
            "makePrivate": hint(active && publicAccess == .public),
            "retryPublicAccess": hint(active && desiredState == .enabled && current && isPublicAccessBlocked),
            "removePortal": hint(active),
            "retryRemoval": hint(lifecycle == .pendingRemoval && problem == .removalFailed),
            "copyPortalURL": hint(connection?.portalURL != nil),
            "openPortalURL": hint(connection?.portalURL != nil && current && connection?.state == .online),
            "resumeEnrolment": hint(active && desiredState == .enabled && current && connection?.state == .authenticating),
        ]
    }
}

extension ServiceSnapshot {
    /// A snapshot with the hints the service would send for it.
    static func fixture(
        epoch: String = "epoch",
        sequence: UInt64 = 1,
        revision: UInt64 = 1,
        runtime: ServiceState.Runtime = .running,
        logging: OperationalLoggingPreference = .enabled,
        offer: LaunchAtLoginOfferState = .declined,
        offerCapable: Bool = false,
        suffix: String? = "example.ts.net",
        alerts: [InstallationAlert] = [],
        portals: [ServicePortal] = []
    ) -> ServiceSnapshot {
        var snapshot = ServiceSnapshot(
            epoch: epoch,
            sequence: sequence,
            revision: revision,
            service: ServiceState(
                runtime: logging == .undecided ? .loggingChoiceRequired : runtime,
                persistenceHealthy: true,
                automaticDiscovery: true,
                launchAtLoginOfferCapable: offerCapable
            ),
            operationalLogging: logging,
            launchAtLoginOffer: offer,
            tailnetMagicDNSSuffix: suffix,
            tailnetBound: suffix != nil,
            alerts: alerts,
            portals: portals,
            availability: [:]
        )
        snapshot.updateHints()
        return snapshot
    }

    mutating func updateHints() {
        func hint(_ available: Bool, _ reason: ManagementErrorCode = .notAvailable) -> ServiceAvailability {
            ServiceAvailability(available: available, reason: available ? nil : reason)
        }
        for index in portals.indices { portals[index].updateHints() }
        availability = [
            "createPortal": hint(operationalLogging != .undecided, .loggingChoiceRequired),
            "discoverLocalApps": hint(true),
            "setOperationalLogging": hint(true),
            "setLaunchAtLoginOffer": hint(service.launchAtLoginOfferCapable, .capabilityUnavailable),
            "resetTailnet": hint(tailnetBound && portals.isEmpty),
            "retryRuntime": hint(service.runtime == .unavailable),
            "dismissAlert": hint(!alerts.isEmpty),
        ]
    }
}

/// An in-memory service: enough behaviour for the retained native flows.
@MainActor
final class UITestManagementClient: ManagementClient {
    var onEvent: ((ManagementEvent) -> Void)?

    private let scenario: UITestScenario
    private var snapshot: ServiceSnapshot

    init(scenario: UITestScenario) {
        self.scenario = scenario
        switch scenario {
        case .firstRun:
            snapshot = .fixture(logging: .undecided, offer: .notOffered, suffix: nil)
        case .creation:
            snapshot = .fixture(suffix: nil)
        case .management:
            snapshot = .fixture(portals: [
                .fixture(name: "first-portal"),
                .fixture(name: "second-portal", state: .connecting),
                .fixture(
                    name: "durable-removing",
                    lifecycle: .pendingRemoval,
                    state: nil,
                    problem: .removalFailed,
                    removalAssignedName: "durable-removing-1"
                ),
                .fixture(name: "durable-rejected", lifecycle: .pendingTailnetRejection, state: nil),
            ])
        case .online:
            snapshot = .fixture(portals: [.fixture()])
        case .resetEligible:
            snapshot = .fixture()
        case .serviceUnavailable:
            snapshot = .fixture(runtime: .unavailable)
        }
    }

    func start() {
        DispatchQueue.main.async { [self] in
            onEvent?(.connected)
            onEvent?(.snapshot(snapshot))
        }
    }

    func stop() {}

    func send(_ request: PendingRequest, completion: @escaping (MutationOutcome) -> Void) {
        var createdID: UUID?
        change { snapshot in
            snapshot.revision += 1
            let index = snapshot.portals.firstIndex { $0.id == request.mutation.portalID }
            switch request.mutation {
            case let .createPortal(name, destination, publicAccess):
                let portal = ServicePortal.fixture(
                    name: name,
                    destination: destination,
                    publicAccess: publicAccess,
                    state: .authenticating
                )
                createdID = portal.id
                snapshot.portals.append(portal)
            case let .setDesiredState(_, state):
                index.map {
                    snapshot.portals[$0].desiredState = state
                    snapshot.portals[$0].connection?.state = state == .enabled ? .online : .stopped
                }
            case let .setDestination(_, destination):
                index.map { snapshot.portals[$0].destination = destination }
            case let .setPublicAccess(_, publicAccess):
                index.map {
                    snapshot.portals[$0].publicAccess = publicAccess
                    snapshot.portals[$0].connection?.publicAccessStatus = publicAccess == .public ? .blocked : .off
                }
            case .retryPublicAccess:
                index.map { snapshot.portals[$0].connection?.publicAccessStatus = .enabled }
            case .removePortal:
                index.map {
                    snapshot.portals[$0].lifecycle = .pendingRemoval
                    snapshot.portals[$0].removalAssignedName = snapshot.portals[$0].connection?.assignedName
                }
            case .retryRemoval:
                index.map {
                    snapshot.portals[$0].lifecycle = .pendingRemoval
                    snapshot.portals[$0].problem = nil
                }
            case let .dismissAlert(id):
                snapshot.alerts.removeAll { $0.id == id }
            case .resetTailnet:
                snapshot.tailnetBound = false
                snapshot.tailnetMagicDNSSuffix = nil
            case let .setOperationalLogging(logging):
                snapshot.operationalLogging = logging
                snapshot.service.runtime = .running
            case .retryRuntime:
                snapshot.service.runtime = .running
            case let .setLaunchAtLoginOffer(offer):
                snapshot.launchAtLoginOffer = offer
            case .resumeEnrolment:
                break
            }
        }
        let receipt = ManagementReceipt(
            requestID: request.requestID.uuid,
            acceptedRevision: snapshot.revision,
            portalID: createdID ?? request.mutation.portalID,
            outcome: .accepted
        )
        DispatchQueue.main.async { [self] in
            onEvent?(.snapshot(snapshot))
            completion(.accepted(receipt))
        }
        if case let .removePortal(id) = request.mutation {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
                change { $0.portals.removeAll { $0.id == id } }
                onEvent?(.snapshot(snapshot))
            }
        }
    }

    private func change(_ body: (inout ServiceSnapshot) -> Void) {
        body(&snapshot)
        snapshot.sequence += 1
        snapshot.updateHints()
    }

    func requestResult(
        for request: PendingRequest,
        completion: @escaping (Result<RequestResult, ManagementCallError>) -> Void
    ) {
        completion(.success(.notAccepted))
    }

    func discoverLocalApps(completion: @escaping (Result<[LocalAppCandidatePayload], ManagementCallError>) -> Void) {
        completion(.success(scenario == .creation ? [
            LocalAppCandidatePayload(localAppPort: 9342, processLabel: "node", suggestedPortalName: "detected-portal"),
        ] : []))
    }

    func diagnostics(completion: @escaping (Result<String, ManagementCallError>) -> Void) {
        completion(.success("Service report for UI tests"))
    }
}
#endif
