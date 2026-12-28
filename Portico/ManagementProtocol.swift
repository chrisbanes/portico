import Foundation

let managementProtocolVersion = 1

// Decoding is strict for every enum here: a value this build does not know is
// an incompatibility, never a silent default.

enum ManagementErrorCode: String, Codable {
    case invalidRequest
    case notFound
    case notAvailable
    case revisionConflict
    case loggingChoiceRequired
    case confirmationRequired
    case capabilityUnavailable
    case requestConflict
    case requestNotYetValid
    case resultExpired
    case capacityExceeded
    case persistenceUnavailable
    case unsupportedState
    case ownershipBusy
    case runtimeUnavailable
    case incompatibleVersion
    case slowConsumer
}

struct ManagementError: Error, Codable, Equatable {
    let code: ManagementErrorCode
    var field: String?
    var retryable = false
}

enum LocalAppReachabilityState: String, Codable, Equatable {
    case unknown
    case reachable
    case unavailable
}

enum PortalTailscaleState: String, Codable, Equatable {
    case authenticating
    case awaitingApproval
    case connecting
    case online
    case stopped
    case error
}

enum PortalPublicAccessStatus: String, Codable, Equatable {
    case off
    case publishing
    case enabled
    case blocked
}

struct LocalAppCandidatePayload: Codable, Equatable {
    let localAppPort: UInt16
    let processLabel: String
    let suggestedPortalName: String?
}

// MARK: - Mutations

/// A mutating method with its parameters. The encoding is shared by the wire
/// and the pending-request file, so a resend cannot differ from the original.
enum ManagementMutation: Equatable {
    case createPortal(name: String, destination: PortalDestination, publicAccess: PortalPublicAccess)
    case setDesiredState(portalID: UUID, state: PortalDesiredState)
    case setDestination(portalID: UUID, destination: PortalDestination)
    /// Encoding `public` always confirms it, so only a confirmed choice may build it.
    case setPublicAccess(portalID: UUID, publicAccess: PortalPublicAccess)
    case retryPublicAccess(portalID: UUID)
    case setLaunchAtLoginOffer(LaunchAtLoginOfferState)
    case setOperationalLogging(OperationalLoggingPreference)
    case removePortal(portalID: UUID)
    case retryRemoval(portalID: UUID)
    case resumeEnrolment(portalID: UUID)
    case dismissAlert(alertID: UUID)
    case resetTailnet
    case retryRuntime

    var portalID: UUID? {
        switch self {
        case let .setDesiredState(id, _), let .setDestination(id, _), let .removePortal(id),
             let .retryRemoval(id), let .resumeEnrolment(id), let .setPublicAccess(id, _), let .retryPublicAccess(id):
            return id
        case .createPortal, .setLaunchAtLoginOffer, .setOperationalLogging, .dismissAlert, .resetTailnet, .retryRuntime:
            return nil
        }
    }

    var method: String { encoded.method.rawValue }
}

extension ManagementMutation: Codable {
    private enum Method: String, Codable {
        case createPortal, setDesiredState, setDestination, setLaunchAtLoginOffer, setOperationalLogging
        case removePortal, retryRemoval, resumeEnrolment, dismissAlert, resetTailnet, retryRuntime
        case setPublicAccess, retryPublicAccess
    }

    private struct Params: Codable {
        var name: String?
        var destination: PortalDestination?
        var publicAccess: PortalPublicAccess?
        var portalID: WireID?
        var state: String?
        var logging: OperationalLoggingPreference?
        var alertID: WireID?
        var confirmed: Bool?
    }

    private enum CodingKeys: String, CodingKey { case method, params }

    private var encoded: (method: Method, params: Params) {
        switch self {
        case let .createPortal(name, destination, publicAccess):
            return (.createPortal, Params(name: name, destination: destination, publicAccess: publicAccess))
        case let .setDesiredState(id, state):
            return (.setDesiredState, Params(portalID: WireID(id), state: state.rawValue))
        case let .setDestination(id, destination):
            return (.setDestination, Params(destination: destination, portalID: WireID(id)))
        case let .setPublicAccess(id, publicAccess):
            return (.setPublicAccess, Params(
                publicAccess: publicAccess,
                portalID: WireID(id),
                confirmed: publicAccess == .public ? true : nil
            ))
        case let .retryPublicAccess(id):
            return (.retryPublicAccess, Params(portalID: WireID(id)))
        case let .setLaunchAtLoginOffer(state):
            return (.setLaunchAtLoginOffer, Params(state: state.rawValue))
        case let .setOperationalLogging(logging):
            return (.setOperationalLogging, Params(logging: logging))
        case let .removePortal(id):
            return (.removePortal, Params(portalID: WireID(id), confirmed: true))
        case let .retryRemoval(id):
            return (.retryRemoval, Params(portalID: WireID(id)))
        case let .resumeEnrolment(id):
            return (.resumeEnrolment, Params(portalID: WireID(id)))
        case let .dismissAlert(id):
            return (.dismissAlert, Params(alertID: WireID(id)))
        case .resetTailnet:
            return (.resetTailnet, Params(confirmed: true))
        case .retryRuntime:
            return (.retryRuntime, Params())
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let (method, params) = encoded
        try container.encode(method, forKey: .method)
        try container.encode(params, forKey: .params)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let params = try container.decode(Params.self, forKey: .params)
        func require<T>(_ value: T?) throws -> T {
            guard let value else {
                throw DecodingError.dataCorruptedError(forKey: .params, in: container, debugDescription: "Missing or invalid parameter.")
            }
            return value
        }
        switch try container.decode(Method.self, forKey: .method) {
        case .createPortal:
            self = .createPortal(
                name: try require(params.name),
                destination: try require(params.destination),
                publicAccess: try require(params.publicAccess)
            )
        case .setDesiredState:
            self = .setDesiredState(
                portalID: try require(params.portalID).uuid,
                state: try require(params.state.flatMap(PortalDesiredState.init))
            )
        case .setDestination:
            self = .setDestination(portalID: try require(params.portalID).uuid, destination: try require(params.destination))
        case .setPublicAccess:
            self = .setPublicAccess(portalID: try require(params.portalID).uuid, publicAccess: try require(params.publicAccess))
        case .retryPublicAccess:
            self = .retryPublicAccess(portalID: try require(params.portalID).uuid)
        case .setLaunchAtLoginOffer:
            self = .setLaunchAtLoginOffer(try require(params.state.flatMap(LaunchAtLoginOfferState.init)))
        case .setOperationalLogging:
            self = .setOperationalLogging(try require(params.logging))
        case .removePortal:
            self = .removePortal(portalID: try require(params.portalID).uuid)
        case .retryRemoval:
            self = .retryRemoval(portalID: try require(params.portalID).uuid)
        case .resumeEnrolment:
            self = .resumeEnrolment(portalID: try require(params.portalID).uuid)
        case .dismissAlert:
            self = .dismissAlert(alertID: try require(params.alertID).uuid)
        case .resetTailnet:
            self = .resetTailnet
        case .retryRuntime:
            self = .retryRuntime
        }
    }
}

/// The service accepts only lowercase UUIDs, and Foundation encodes uppercase.
struct WireID: Codable, Hashable {
    let uuid: UUID

    init(_ uuid: UUID = UUID()) { self.uuid = uuid }

    init(from decoder: Decoder) throws {
        uuid = try decoder.singleValueContainer().decode(UUID.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuid.uuidString.lowercased())
    }
}

/// One mutation's durable identity. Every field is resent unchanged.
struct PendingRequest: Codable, Equatable {
    let requestID: WireID
    let issuedAt: String
    let expectedRevision: UInt64
    let mutation: ManagementMutation

    private enum CodingKeys: String, CodingKey { case requestID, issuedAt, expectedRevision }

    init(requestID: UUID = UUID(), issuedAt: Date = Date(), expectedRevision: UInt64, mutation: ManagementMutation) {
        self.requestID = WireID(requestID)
        self.issuedAt = Self.format(issuedAt)
        self.expectedRevision = expectedRevision
        self.mutation = mutation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try container.decode(WireID.self, forKey: .requestID)
        issuedAt = try container.decode(String.self, forKey: .issuedAt)
        expectedRevision = try container.decode(UInt64.self, forKey: .expectedRevision)
        mutation = try ManagementMutation(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(requestID, forKey: .requestID)
        try container.encode(issuedAt, forKey: .issuedAt)
        try container.encode(expectedRevision, forKey: .expectedRevision)
        try mutation.encode(to: encoder)
    }

    private static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

struct ManagementReceipt: Decodable, Equatable {
    enum Outcome: String, Decodable { case accepted, noOp }

    let requestID: UUID
    let acceptedRevision: UInt64
    var portalID: UUID?
    let outcome: Outcome
}

enum MutationOutcome: Equatable {
    case accepted(ManagementReceipt)
    case rejected(ManagementError)
    /// The outcome is unknown; recover it with the same request.
    case uncertain
}

enum RequestResult: Equatable {
    case receipt(ManagementReceipt)
    case notAccepted
}

// MARK: - Snapshots

struct ServiceAvailability: Decodable, Equatable {
    let available: Bool
    var reason: ManagementErrorCode?
}

struct ServiceState: Decodable, Equatable {
    enum Runtime: String, Decodable {
        case loggingChoiceRequired
        case starting
        case running
        case unavailable
    }

    var runtime: Runtime
    var persistenceHealthy: Bool
    var automaticDiscovery: Bool
    var launchAtLoginOfferCapable: Bool
    var startupFailure: ManagementErrorCode?
}

struct PortalConnection: Decodable, Equatable {
    enum Freshness: String, Decodable { case current, lastKnown }

    var state: PortalTailscaleState
    var publicAccessStatus: PortalPublicAccessStatus?
    var assignedName: String?
    var magicDNSSuffix: String?
    var portalURL: URL?
    var addresses: [String]?
    var freshness: Freshness
}

struct PortalEnrolment: Decodable, Equatable {
    enum Status: String, Decodable { case active, interrupted }

    let requestID: UUID
    let status: Status
}

struct ServicePortal: Decodable, Equatable {
    enum Problem: String, Decodable {
        case startFailed
        case closeFailed
        case removalFailed
        case cleanupFailed
    }

    let id: UUID
    let name: String
    var destination: PortalDestination
    var publicAccess: PortalPublicAccess
    var desiredState: PortalDesiredState
    var lifecycle: PortalLifecycle
    var connection: PortalConnection?
    var problem: Problem?
    var reachability: LocalAppReachabilityState?
    var removalAssignedName: String?
    var enrolment: PortalEnrolment?
    var availability: [String: ServiceAvailability]
}

struct ServiceSnapshot: Decodable, Equatable {
    var version = managementProtocolVersion
    var epoch: String
    var sequence: UInt64
    var revision: UInt64
    var service: ServiceState
    var operationalLogging: OperationalLoggingPreference
    var launchAtLoginOffer: LaunchAtLoginOfferState
    var tailnetMagicDNSSuffix: String?
    var tailnetBound: Bool
    var alerts: [InstallationAlert]
    var portals: [ServicePortal]
    var availability: [String: ServiceAvailability]
}

struct EnrolmentEvent: Decodable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Kind: String, Decodable { case authenticationURL, cancelled, failed }

    let event: Kind
    let requestID: UUID
    let portalID: UUID
    var url: String?

    // The URL is a sign-in capability, so interpolating an event never prints it.
    var description: String { "enrolment \(event.rawValue)" }
    var debugDescription: String { description }
}

// MARK: - Client

enum ManagementDisconnection: Equatable {
    /// Nothing answers at the endpoint.
    case unreachable
    /// The endpoint or its peer failed a safety check, so nothing was sent.
    case unsafeEndpoint
    /// The service speaks another version, or sent something this build cannot interpret.
    case incompatible
    /// An established connection ended.
    case lost
}

enum ManagementEvent: Equatable {
    /// A new connection. Sequences restart with it.
    case connected
    case snapshot(ServiceSnapshot)
    case enrolment(EnrolmentEvent)
    case disconnected(ManagementDisconnection)
}

enum ManagementCallError: Error, Equatable {
    case service(ManagementError)
    case disconnected
}

/// A connection to the management service. It reconnects by itself while
/// started, except after `.incompatible`, which needs a new `start()`.
@MainActor
protocol ManagementClient: AnyObject {
    var onEvent: ((ManagementEvent) -> Void)? { get set }

    func start()
    func stop()
    func send(_ request: PendingRequest, completion: @escaping (MutationOutcome) -> Void)
    func requestResult(for request: PendingRequest, completion: @escaping (Result<RequestResult, ManagementCallError>) -> Void)
    func discoverLocalApps(completion: @escaping (Result<[LocalAppCandidatePayload], ManagementCallError>) -> Void)
    func diagnostics(completion: @escaping (Result<String, ManagementCallError>) -> Void)
}
