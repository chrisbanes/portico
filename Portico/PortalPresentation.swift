import Foundation

struct PortalPresentation {
    static let prerequisiteGuidance = [
        "A tailnet administrator must enable MagicDNS.",
        "A tailnet administrator must enable HTTPS certificates.",
        "Approve the Portal device when your tailnet requires device approval.",
        "Portal names are published to Certificate Transparency logs when certificates are issued.",
    ]

    static let publicAccessWarning = "Anyone on the internet who has the URL can use a public Portal. Your tailnet policy does not protect public traffic, so the Local App needs its own security."
    static let publicAccessGuidance = "Only your tailnet can use this Portal now. To make it public, a tailnet administrator must allow Funnel for the Portal device and enable MagicDNS and HTTPS certificates. Portico cannot change these settings. Then retry."
    static let publicAccessEnabledNote = "Enabled means the public listener is set up; it does not prove that the internet can reach this Portal. Public DNS for a new name can take a while."
    static let remoteAppCannotBePublic = "A Remote App cannot be public."
    static let remoteAppNeedsPrivate = "Make this Portal private before choosing a Remote App."

    let portalName: String
    let assignedName: String?
    let desiredState: String
    let tailscaleState: String
    let publicAccessState: String
    let localAppReachability: String
    let portalURLLabel: String
    let collisionExplanation: String?
    let sidebarState: String
    let compactState: String

    init(
        portal: ServicePortal,
        isStale: Bool
    ) {
        let status = portal.connection
        portalName = portal.name
        assignedName = status?.assignedName
        desiredState = portal.desiredState.title
        let state = status?.state.title ?? "Unknown"
        tailscaleState = isStale ? "\(state) — Last Known" : state
        switch portal.publicAccess {
        case .private:
            publicAccessState = (portal.isPublicAccessTurningOff ? "Private — Turning off" : "Private — Off")
                + (isStale ? " — Last Known" : "")
        case .public:
            guard let listener = status?.publicAccessStatus else {
                publicAccessState = "Public — Status unavailable"
                break
            }
            let listenerState: String
            switch listener {
            case .off: listenerState = "Off"
            case .publishing: listenerState = "Publishing"
            case .enabled: listenerState = "Enabled"
            case .blocked: listenerState = "Blocked"
            }
            publicAccessState = "Public — \(listenerState)"
                + (isStale ? " — Last Known" : "")
        }
        localAppReachability = (portal.reachability ?? .unknown).title
        portalURLLabel = isStale ? "Portal URL — Last Known" : "Portal URL"
        if let assignedName = status?.assignedName, assignedName != portal.name {
            collisionExplanation = "Tailscale assigned “\(assignedName)” because “\(portal.name)” was unavailable. Portal Name remains “\(portal.name)”."
        } else {
            collisionExplanation = nil
        }
        switch portal.lifecycle {
        case .active:
            let publicState = portal.publicAccess == .public || portal.isPublicAccessTurningOff
                ? " • \(publicAccessState)" : ""
            sidebarState = tailscaleState + publicState
            compactState = "\(tailscaleState) • \(desiredState)"
                + (portal.localAppPort == nil ? "" : " • \(localAppReachability)")
                + publicState
        case .pendingRemoval:
            sidebarState = "Removing"
            compactState = sidebarState
        case .pendingTailnetRejection:
            sidebarState = "Cleanup in progress"
            compactState = sidebarState
        }
    }

    static func showsPrerequisiteGuidance(portalCount: Int) -> Bool {
        portalCount == 0
    }
}

/// What this app can say about the background service.
enum ServiceStatus: Equatable {
    case connecting
    case starting
    case awaitingLoggingChoice
    case restarting
    case connected
    case runtimeUnavailable
    case notRunning
    case incompatible
    case unsafeEndpoint
    case persistenceUnavailable
    case startupFailed
    case waitingForPrevious
    case previousStillRunning
    case requiresApproval
    case registrationFailed
    case turningOff
    case turnedOff

    var isTerminalFailure: Bool {
        switch self {
        case .connecting, .starting, .awaitingLoggingChoice, .restarting, .connected,
             .waitingForPrevious, .turningOff, .turnedOff: false
        case .runtimeUnavailable, .notRunning, .incompatible, .unsafeEndpoint, .persistenceUnavailable, .startupFailed,
             .previousStillRunning, .requiresApproval, .registrationFailed: true
        }
    }

    /// Whether asking again can help without the user fixing something first.
    var isRetryable: Bool {
        switch self {
        case .runtimeUnavailable, .notRunning, .incompatible, .unsafeEndpoint, .previousStillRunning, .registrationFailed: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .connecting: "Connecting"
        case .starting: "Starting"
        case .awaitingLoggingChoice: "Awaiting logging choice"
        case .restarting: "Restarting"
        case .connected: "Connected"
        case .runtimeUnavailable: "Service unavailable"
        case .notRunning: "Service not running"
        case .incompatible: "Service version mismatch"
        case .unsafeEndpoint: "Service connection refused"
        case .persistenceUnavailable: "Changes cannot be saved"
        case .startupFailed: "Saved configuration unavailable"
        case .waitingForPrevious: "Waiting for the previous Portico"
        case .previousStillRunning: "Previous Portico still running"
        case .requiresApproval: "Approval required"
        case .registrationFailed: "Service could not be registered"
        case .turningOff: "Turning off"
        case .turnedOff: "Turned off"
        }
    }

    /// Fixed guidance; it never repeats anything the service sent.
    var guidance: String? {
        switch self {
        case .connecting, .starting, .awaitingLoggingChoice, .restarting, .connected, .runtimeUnavailable, .waitingForPrevious, .turningOff: nil
        case .notRunning: "The background service is not answering. macOS restarts it by itself after a failure."
        case .incompatible: "The running background service is from another version of Portico. Turn it off and on again in Settings."
        case .unsafeEndpoint: "Portico did not connect because the service’s private folder does not belong only to you."
        case .persistenceUnavailable: "The background service could not save its state, so changes are off. Check that the disk has free space, then turn the background service off and on again in Settings."
        case .startupFailed: "Saved Portal configuration could not be loaded."
        case .previousStillRunning: "Another copy of Portico is still running your Portals. Quit it, then retry."
        case .requiresApproval: "macOS needs your approval to run Portico in the background. Allow Portico in Login Items. Your Portals are offline until then."
        case .registrationFailed: "macOS did not accept the background service. Keep one copy of Portico in Applications, then retry."
        case .turnedOff: "The background service is off, so your Portals are offline. Turn it on in Settings."
        }
    }

    var symbolName: String {
        switch self {
        case .connecting, .starting, .awaitingLoggingChoice, .restarting, .waitingForPrevious, .turningOff: "ellipsis.circle"
        case .turnedOff: "power.circle"
        case .connected: "checkmark.circle"
        case .runtimeUnavailable, .notRunning, .incompatible, .unsafeEndpoint, .persistenceUnavailable, .startupFailed,
             .previousStillRunning, .requiresApproval, .registrationFailed:
            "exclamationmark.triangle"
        }
    }
}

enum StartupPresentation {
    /// Every release and the service create this directory, and the app never does.
    /// Read it before the service is registered.
    static func isBrandNewInstall(_ variant: AppVariant, applicationSupport: URL) -> Bool {
        let stateRoot = applicationSupport.appendingPathComponent(variant.supportDirectoryName, isDirectory: true)
        return !FileManager.default.fileExists(atPath: stateRoot.path)
    }

    /// Only a brand-new install that nobody has set up yet opens its window by itself.
    static func opensManagementWindow(for snapshot: ServiceSnapshot, isBrandNewInstall: Bool) -> Bool {
        isBrandNewInstall && snapshot.operationalLogging == .undecided && snapshot.portals.isEmpty
    }
}

enum PorticoAnnouncementEvent {
    case serviceConnected
    case serviceTerminalFailure
    case portalOnline
    case publicAccessOff(portalName: String)
    case publicAccessPublishing(portalName: String)
    case publicAccessEnabled(portalName: String)
    case publicAccessBlocked(portalName: String)
    case removalSucceeded
    case removalFailed
    case preferenceRestartCompleted
    case preferenceRestartFailed
}

enum PorticoAnnouncement {
    static func text(for event: PorticoAnnouncementEvent) -> String {
        switch event {
        case .serviceConnected: "Service connected."
        case .serviceTerminalFailure: "Service unavailable."
        case .portalOnline: "Portal online."
        case let .publicAccessOff(portalName): "Public Access off for Portal “\(portalName)”."
        case let .publicAccessPublishing(portalName): "Public Access publishing for Portal “\(portalName)”."
        case let .publicAccessEnabled(portalName): "Public Access enabled for Portal “\(portalName)”."
        case let .publicAccessBlocked(portalName): "Public Access blocked for Portal “\(portalName)”."
        case .removalSucceeded: "Portal removal completed."
        case .removalFailed: "Portal removal failed."
        case .preferenceRestartCompleted: "Logging preference restart completed."
        case .preferenceRestartFailed: "Logging preference restart failed."
        }
    }
}

extension LocalAppReachabilityState {
    var title: String {
        switch self {
        case .unknown: "Unknown"
        case .reachable: "Reachable"
        case .unavailable: "Unavailable"
        }
    }
}

extension PortalTailscaleState {
    var title: String {
        switch self {
        case .authenticating: "Authentication required"
        case .awaitingApproval: "Awaiting approval"
        case .connecting: "Connecting"
        case .online: "Online"
        case .stopped: "Stopped"
        case .error: "Error"
        }
    }
}

extension PortalDesiredState {
    var title: String {
        switch self {
        case .enabled: "Enabled"
        case .stopped: "Stopped"
        }
    }
}
