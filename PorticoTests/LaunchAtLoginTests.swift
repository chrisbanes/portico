import XCTest
@testable import PorticoApplication

@MainActor
final class LaunchAtLoginTests: XCTestCase {
    func testUnavailableCompositionNeverConsultsServiceOrController() {
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        let portalController = makePortalController(FakeManagementClient())

        XCTAssertNil(LaunchAtLoginComposition.unavailable.makeController(
            service: service,
            portalController: portalController
        ))
        XCTAssertEqual(service.statusReadCount, 0)
        XCTAssertNil(portalController.onFreshPortalOnline)
        XCTAssertNil(portalController.onLaunchAtLoginOfferCommitted)
    }

    func testFirstFreshOnlineOfferIsSavedBeforePresentation() {
        let offers = FakeOffers()
        let controller = makeController(FakeLaunchAtLoginService(status: .notRegistered), offers)

        controller.offerStateChanged()
        XCTAssertEqual(offers.requested, [])
        controller.considerOfferAfterFreshOnline()
        XCTAssertEqual(offers.requested, [.presented])
        XCTAssertFalse(controller.isOffering)

        offers.commit(on: controller)
        XCTAssertTrue(controller.isOffering)
        controller.considerOfferAfterFreshOnline()
        XCTAssertEqual(offers.requested, [.presented])
    }

    func testAnOfferThatHadToWaitIsSentOnce() {
        let offers = FakeOffers()
        offers.canRequest = false
        let controller = makeController(FakeLaunchAtLoginService(status: .notRegistered), offers)
        controller.considerOfferAfterFreshOnline()
        XCTAssertEqual(offers.requested, [])
        XCTAssertNil(controller.errorMessage)

        offers.canRequest = true
        controller.offerStateChanged()
        controller.offerStateChanged()
        XCTAssertEqual(offers.requested, [.presented])
    }

    func testAlreadyEnabledAcceptsWithoutPromptOrRegistration() {
        for state in [LaunchAtLoginOfferState.notOffered, .presented] {
            let service = FakeLaunchAtLoginService(status: .enabled)
            let offers = FakeOffers(state)
            let controller = makeController(service, offers)
            controller.considerOfferAfterFreshOnline()
            controller.offerStateChanged()
            XCTAssertEqual(offers.requested.first, .accepted)
            offers.commit(on: controller)
            XCTAssertFalse(controller.isOffering)
            XCTAssertEqual(service.registerCount, 0)
        }
    }

    func testAnswersRestoreFromTheServiceAndDeclineNeverRegisters() {
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        for (state, isOffering) in [(LaunchAtLoginOfferState.presented, true), (.declined, false), (.accepted, false)] {
            let offers = FakeOffers(state)
            let controller = makeController(service, offers)
            controller.offerStateChanged()
            XCTAssertEqual(controller.isOffering, isOffering)
            XCTAssertEqual(offers.requested, [])
        }

        let offers = FakeOffers(.presented)
        let controller = makeController(service, offers)
        controller.offerStateChanged()
        controller.declineOffer()
        offers.commit(on: controller)
        XCTAssertFalse(controller.isOffering)
        XCTAssertEqual(service.registerCount, 0)
    }

    func testRegistrationWaitsForTheCommitAndFailureHasExplicitRetry() {
        struct ExpectedFailure: Error {}
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        service.registerError = ExpectedFailure()
        let offers = FakeOffers(.presented)
        let controller = makeController(service, offers)
        controller.offerStateChanged()

        controller.acceptOffer()
        XCTAssertEqual(offers.requested, [.accepted])
        XCTAssertEqual(service.registerCount, 0)

        offers.commit(on: controller)
        XCTAssertEqual(service.registerCount, 1)
        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertEqual(controller.errorMessage, "Launch at login could not be enabled.")
        service.registerError = nil
        controller.retryRegistration()
        XCTAssertEqual(service.registerCount, 2)
        XCTAssertEqual(controller.status, .enabled)

        controller.setEnabled(false)
        XCTAssertEqual(service.unregisterCount, 1)
        XCTAssertEqual(offers.requested, [.accepted], "disabling leaves the offer spent")
        controller.setEnabled(true)
        XCTAssertEqual(service.registerCount, 3)
        XCTAssertEqual(offers.requested, [.accepted])
    }

    func testAChoiceThatCannotBeSavedNeverRegisters() {
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        let offers = FakeOffers(.presented)
        let controller = makeController(service, offers)
        controller.offerStateChanged()

        controller.acceptOffer()
        controller.offerFailed()
        XCTAssertEqual(controller.errorMessage, "The launch at login choice could not be saved.")
        XCTAssertTrue(controller.isOffering)

        offers.canRequest = false
        controller.setEnabled(true)
        XCTAssertEqual(controller.errorMessage, "The launch at login choice could not be saved.")
        XCTAssertEqual(service.registerCount, 0)
    }

    func testApprovalAndUnavailableStatesExposeOnlyTheirFixedActions() {
        let service = FakeLaunchAtLoginService(status: .requiresApproval)
        let offers = FakeOffers(.accepted)
        let controller = makeController(service, offers)

        controller.refreshStatus()
        controller.setEnabled(true)
        controller.retryRegistration()
        controller.openLoginItemsSettings()

        XCTAssertEqual(controller.status, .requiresApproval)
        XCTAssertEqual(service.registerCount, 0)
        XCTAssertEqual(service.openSettingsCount, 1)

        service.status = .notFound
        controller.refreshStatus()
        controller.openLoginItemsSettings()
        XCTAssertEqual(controller.status, .notFound)
        XCTAssertEqual(service.openSettingsCount, 2)

        service.status = .notRegistered
        controller.openLoginItemsSettings()
        XCTAssertEqual(service.openSettingsCount, 2)
    }

    func testNotFoundCanEnableAfterDecline() {
        let service = FakeLaunchAtLoginService(status: .notFound)
        let offers = FakeOffers(.declined)
        let controller = makeController(service, offers)

        XCTAssertTrue(LaunchAtLoginStatus.notFound.canRegister)
        XCTAssertTrue(LaunchAtLoginStatus.notRegistered.canRegister)
        XCTAssertFalse(LaunchAtLoginStatus.enabled.canRegister)
        XCTAssertFalse(LaunchAtLoginStatus.requiresApproval.canRegister)

        controller.setEnabled(true)
        XCTAssertEqual(offers.requested, [.accepted])
        XCTAssertEqual(service.registerCount, 0)

        offers.commit(on: controller)
        XCTAssertEqual(service.registerCount, 1)
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertNil(controller.errorMessage)
    }

    func testNotFoundReportsRegistrationFailureAndSupportsRetryAndSettings() {
        struct ExpectedFailure: Error {}
        let service = FakeLaunchAtLoginService(status: .notFound)
        service.registerError = ExpectedFailure()
        let offers = FakeOffers(.accepted)
        let controller = makeController(service, offers)

        controller.setEnabled(true)
        XCTAssertEqual(service.registerCount, 1)
        XCTAssertEqual(controller.status, .notFound)
        XCTAssertEqual(controller.errorMessage, "Launch at login could not be enabled.")

        controller.refreshStatusAfterApplicationActivation()
        XCTAssertEqual(controller.status, .notFound)
        XCTAssertEqual(controller.errorMessage, "Launch at login could not be enabled.")

        controller.openLoginItemsSettings()
        XCTAssertEqual(service.openSettingsCount, 1)

        service.registerError = nil
        controller.retryRegistration()
        XCTAssertEqual(service.registerCount, 2)
        XCTAssertEqual(controller.status, .enabled)
        XCTAssertNil(controller.errorMessage)
    }

    func testApplicationActivationRefreshPreservesRegistrationFailure() {
        struct ExpectedFailure: Error {}
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        service.registerError = ExpectedFailure()
        let controller = makeController(service, FakeOffers(.accepted))
        controller.offerCommitted(.accepted)

        controller.refreshStatusAfterApplicationActivation()

        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertEqual(controller.errorMessage, "Launch at login could not be enabled.")
    }

    func testApplicationActivationRefreshClearsRegistrationFailureAfterExternalStatusChange() {
        struct ExpectedFailure: Error {}
        let service = FakeLaunchAtLoginService(status: .notRegistered)
        service.registerError = ExpectedFailure()
        let controller = makeController(service, FakeOffers(.accepted))
        controller.offerCommitted(.accepted)

        service.status = .enabled
        controller.refreshStatusAfterApplicationActivation()

        XCTAssertEqual(controller.status, .enabled)
        XCTAssertNil(controller.errorMessage)
    }

    func testDisableFailureKeepsLiveStatusAndExternalRefreshDoesNotMutateOfferHistory() {
        struct ExpectedFailure: Error {}
        let service = FakeLaunchAtLoginService(status: .enabled)
        service.unregisterError = ExpectedFailure()
        let offers = FakeOffers(.accepted)
        let controller = makeController(service, offers)

        controller.setEnabled(false)

        XCTAssertEqual(controller.status, .enabled)
        XCTAssertEqual(controller.errorMessage, "Launch at login could not be disabled.")
        service.status = .notRegistered
        controller.refreshStatus()
        XCTAssertEqual(controller.status, .notRegistered)
        XCTAssertTrue(offers.requested.isEmpty)
    }

    private func makeController(_ service: FakeLaunchAtLoginService, _ offers: FakeOffers) -> LaunchAtLoginController {
        LaunchAtLoginController(
            service: service,
            offerState: { offers.state },
            requestOfferState: { offers.request($0) }
        )
    }
}

@MainActor
private final class FakeOffers {
    private(set) var state: LaunchAtLoginOfferState
    var canRequest = true
    private(set) var requested: [LaunchAtLoginOfferState] = []

    init(_ state: LaunchAtLoginOfferState = .notOffered) { self.state = state }

    func request(_ state: LaunchAtLoginOfferState) -> Bool {
        guard canRequest else { return false }
        requested.append(state)
        return true
    }

    /// The service accepts the last request: its snapshot, then the receipt.
    func commit(on controller: LaunchAtLoginController) {
        state = requested.last!
        controller.offerStateChanged()
        controller.offerCommitted(state)
    }
}

final class FakeLaunchAtLoginService: LaunchAtLoginServicing {
    private var storedStatus: LaunchAtLoginStatus
    var status: LaunchAtLoginStatus {
        get {
            statusReadCount += 1
            return storedStatus
        }
        set { storedStatus = newValue }
    }
    private(set) var statusReadCount = 0
    var registerError: Error?
    var unregisterError: Error?
    var onRegister: (() -> Void)?
    private(set) var registerCount = 0
    private(set) var unregisterCount = 0
    private(set) var openSettingsCount = 0

    init(status: LaunchAtLoginStatus) {
        storedStatus = status
    }

    func register() throws {
        registerCount += 1
        onRegister?()
        if let registerError { throw registerError }
        status = .enabled
    }

    func unregister() throws {
        unregisterCount += 1
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }

    func openSystemSettingsLoginItems() {
        openSettingsCount += 1
    }
}
