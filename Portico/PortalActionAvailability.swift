import Foundation

/// The service's own hints plus what only this app knows: whether it hears from
/// the service, whether a change is already pending, and whether input is valid.
struct PortalActionContext {
    var isLive: Bool
    /// Whether an installation-wide method has nothing pending in its way.
    var canSendInstallation: (String) -> Bool
    var canSendPortal: Bool
    var installationHints: [String: ServiceAvailability]
    var portal: ServicePortal?
    /// The edited destination, when it is valid and differs from the Portal's.
    var editedDestination: PortalDestination?
    var isDraftValid: Bool
    var isRefreshingLocalApps: Bool
}

struct PortalActionAvailability: Equatable {
    enum CompactAction {
        case authenticate
        case start
        case openPortalURL
    }

    /// The one action the compact menu offers for a Portal.
    var compactAction: CompactAction? {
        if authenticate { return .authenticate }
        if start { return .start }
        return openPortalURL ? .openPortalURL : nil
    }

    let addPortal: Bool
    let refreshLocalApps: Bool
    let setOperationalLogging: Bool
    let setLaunchAtLoginOffer: Bool
    let dismissAlert: Bool
    let resetTailnet: Bool
    let retryRuntime: Bool
    let start: Bool
    let stop: Bool
    let editDestination: Bool
    let selectRemoteApp: Bool
    let authenticate: Bool
    let copyPortalURL: Bool
    let openPortalURL: Bool
    let remove: Bool
    let retryRemoval: Bool
    let makePublic: Bool
    let makePrivate: Bool
    let retryPublicAccess: Bool

    init(context: PortalActionContext) {
        func installation(_ method: String) -> Bool {
            context.isLive && context.installationHints[method]?.available == true
        }
        func change(_ method: String) -> Bool {
            installation(method) && context.canSendInstallation(method)
        }
        addPortal = change("createPortal") && context.isDraftValid
        refreshLocalApps = installation("discoverLocalApps") && !context.isRefreshingLocalApps
        setOperationalLogging = change("setOperationalLogging")
        setLaunchAtLoginOffer = change("setLaunchAtLoginOffer")
        dismissAlert = change("dismissAlert")
        resetTailnet = change("resetTailnet")
        retryRuntime = change("retryRuntime")

        func hint(_ operation: String) -> Bool {
            context.portal?.availability[operation]?.available == true
        }
        func portalChange(_ operation: String) -> Bool {
            context.isLive && context.canSendPortal && hint(operation)
        }
        start = portalChange("start")
        stop = portalChange("stop")
        // Choosing the editor kind is local; submitting it is the change.
        selectRemoteApp = context.isLive && hint("selectRemoteApp")
        editDestination = portalChange("setDestination") && context.editedDestination.map {
            $0.isLocalApp || hint("selectRemoteApp")
        } == true
        authenticate = portalChange("resumeEnrolment")
        remove = portalChange("removePortal")
        retryRemoval = portalChange("retryRemoval")
        makePublic = portalChange("makePublic")
        makePrivate = portalChange("makePrivate")
        retryPublicAccess = portalChange("retryPublicAccess")
        // A last-known URL is still worth copying, but not worth opening.
        copyPortalURL = context.portal?.connection?.portalURL != nil
        openPortalURL = context.isLive && hint("openPortalURL")
    }
}
