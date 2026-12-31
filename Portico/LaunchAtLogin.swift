import Foundation
import ServiceManagement

enum LaunchAtLoginStatus: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    var canRegister: Bool {
        self == .notRegistered || self == .notFound
    }

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .notFound
        }
    }
}

protocol LaunchAtLoginServicing: AnyObject {
    var status: LaunchAtLoginStatus { get }

    func register() throws
    func unregister() throws
    func openSystemSettingsLoginItems()
}

@MainActor
enum LaunchAtLoginComposition {
    case unavailable
    case available

    /// Wires the offer to the service's durable record of it.
    func makeController(
        service: @autoclosure () -> LaunchAtLoginServicing,
        portalController: PortalController
    ) -> LaunchAtLoginController? {
        guard self == .available else { return nil }
        let controller = LaunchAtLoginController(
            service: service(),
            offerState: { portalController.launchAtLoginOffer },
            requestOfferState: { portalController.commitLaunchAtLoginOffer($0) }
        )
        portalController.onFreshPortalOnline = { controller.considerOfferAfterFreshOnline() }
        portalController.onLaunchAtLoginOfferChange = { controller.offerStateChanged() }
        portalController.onLaunchAtLoginOfferCommitted = { controller.offerCommitted($0) }
        portalController.onLaunchAtLoginOfferFailed = { controller.offerFailed() }
        return controller
    }
}

final class ServiceManagementLaunchAtLoginService: LaunchAtLoginServicing {
    private let service: SMAppService

    init(service: SMAppService = .mainApp) {
        self.service = service
    }

    var status: LaunchAtLoginStatus { LaunchAtLoginStatus(service.status) }

    func register() throws {
        try service.register()
    }

    func unregister() throws {
        try service.unregister()
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

@MainActor
final class LaunchAtLoginController: ObservableObject {
    @Published private(set) var status: LaunchAtLoginStatus
    @Published private(set) var isOffering = false
    @Published private(set) var errorMessage: String?

    private let service: LaunchAtLoginServicing
    private let offerState: () -> LaunchAtLoginOfferState
    /// Asks the service to save the offer; false when nothing was sent. Native
    /// registration waits for `offerCommitted`.
    private let requestOfferState: (LaunchAtLoginOfferState) -> Bool
    private var wantsOffer = false

    init(
        service: LaunchAtLoginServicing,
        offerState: @escaping () -> LaunchAtLoginOfferState,
        requestOfferState: @escaping (LaunchAtLoginOfferState) -> Bool
    ) {
        self.service = service
        self.offerState = offerState
        self.requestOfferState = requestOfferState
        status = service.status
    }

    func considerOfferAfterFreshOnline() {
        guard offerState() == .notOffered else { return }
        wantsOffer = true
        offerStateChanged()
    }

    /// Call after each snapshot, so a change that had to wait is sent once it can be.
    func offerStateChanged() {
        switch offerState() {
        case .notOffered:
            isOffering = false
            guard wantsOffer else { return }
            refreshStatus()
            if requestOfferState(status == .enabled ? .accepted : .presented) { wantsOffer = false }
        case .presented:
            let status = service.status
            isOffering = status != .enabled
            if status == .enabled { _ = requestOfferState(.accepted) }
        case .accepted, .declined:
            isOffering = false
        }
    }

    func acceptOffer() {
        guard isOffering else { return }
        request(.accepted)
    }

    func declineOffer() {
        guard isOffering else { return }
        request(.declined)
    }

    /// The service holds the choice durably, so registration may follow it.
    func offerCommitted(_ state: LaunchAtLoginOfferState) {
        refreshStatus()
        guard state == .accepted, status.canRegister else { return }
        register()
    }

    func offerFailed() {
        errorMessage = "The launch at login choice could not be saved."
    }

    func retryRegistration() {
        refreshStatus()
        guard status.canRegister else { return }
        register()
    }

    func setEnabled(_ enabled: Bool) {
        refreshStatus()
        if enabled {
            guard status.canRegister else { return }
            guard offerState() == .accepted else {
                request(.accepted)
                return
            }
            register()
        } else {
            guard status == .enabled || status == .requiresApproval else { return }
            do {
                try service.unregister()
                errorMessage = nil
            } catch {
                errorMessage = "Launch at login could not be disabled."
            }
            refreshStatus(preservingError: true)
        }
    }

    func openLoginItemsSettings() {
        refreshStatus()
        guard status == .requiresApproval || status == .notFound else { return }
        service.openSystemSettingsLoginItems()
    }

    func refreshStatus() {
        refreshStatus(preservingError: false)
    }

    func refreshStatusAfterApplicationActivation() {
        let previousStatus = status
        refreshStatus(preservingError: true)
        if status != previousStatus {
            errorMessage = nil
        }
    }

    private func register() {
        do {
            try service.register()
            errorMessage = nil
        } catch {
            errorMessage = "Launch at login could not be enabled."
        }
        refreshStatus(preservingError: true)
    }

    private func request(_ state: LaunchAtLoginOfferState) {
        errorMessage = nil
        if !requestOfferState(state) { offerFailed() }
    }

    private func refreshStatus(preservingError: Bool) {
        status = service.status
        if !preservingError {
            errorMessage = nil
        }
    }
}
