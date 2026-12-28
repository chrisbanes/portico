import XCTest
@testable import PorticoApplication

final class PortalActionAvailabilityTests: XCTestCase {
    private func availability(
        _ portal: ServicePortal? = nil,
        _ change: (inout PortalActionContext) -> Void = { _ in }
    ) -> PortalActionAvailability {
        var context = PortalActionContext(
            isLive: true,
            canSendInstallation: { _ in true },
            canSendPortal: true,
            installationHints: ServiceSnapshot.fixture(offerCapable: true).availability,
            portal: portal,
            editedDestination: .localApp(port: 9),
            isDraftValid: true,
            isRefreshingLocalApps: false
        )
        change(&context)
        return PortalActionAvailability(context: context)
    }

    func testServiceHintsDecideEveryPortalAction() {
        let online = availability(.fixture())
        XCTAssertTrue(online.stop && online.remove && online.editDestination && online.selectRemoteApp)
        XCTAssertTrue(online.copyPortalURL && online.openPortalURL)
        XCTAssertFalse(online.start || online.authenticate || online.retryRemoval)

        let stopped = availability(.fixture(desiredState: .stopped, state: .stopped))
        XCTAssertTrue(stopped.start && stopped.remove && stopped.editDestination)
        XCTAssertFalse(stopped.stop || stopped.openPortalURL)

        XCTAssertTrue(availability(.fixture(state: .authenticating)).authenticate)
        XCTAssertFalse(availability(.fixture(state: .authenticating, freshness: .lastKnown)).authenticate)

        let failed = availability(.fixture(lifecycle: .pendingRemoval, state: nil, problem: .removalFailed))
        XCTAssertTrue(failed.retryRemoval)
        XCTAssertFalse(failed.start || failed.stop || failed.remove || failed.editDestination || failed.copyPortalURL)
        XCTAssertFalse(availability(.fixture(lifecycle: .pendingRemoval, state: nil)).retryRemoval)
    }

    func testEveryUnavailableReasonDisablesItsAction() {
        let reasons: [ManagementErrorCode] = [
            .notAvailable, .loggingChoiceRequired, .capabilityUnavailable, .persistenceUnavailable, .runtimeUnavailable,
        ]
        for reason in reasons {
            let refused = ServiceAvailability(available: false, reason: reason)
            var portal = ServicePortal.fixture()
            portal.availability = portal.availability.mapValues { _ in refused }
            let none = availability(portal) { $0.installationHints = $0.installationHints.mapValues { _ in refused } }
            XCTAssertEqual(none, onlyCopying(portal), "\(reason)")
        }
        XCTAssertEqual(
            availability(.fixture()) {
                $0.installationHints = [:]
                $0.portal?.availability = [:]
            },
            onlyCopying(.fixture()),
            "a missing hint is a refusal"
        )
    }

    func testLosingTheServiceLeavesOnlyCopying() {
        for portal in [ServicePortal.fixture(), .fixture(desiredState: .stopped), .fixture(state: .authenticating)] {
            let offline = availability(portal) { $0.isLive = false }
            XCTAssertEqual(offline, onlyCopying(portal))
            XCTAssertTrue(offline.copyPortalURL)
            XCTAssertFalse(offline.start || offline.stop || offline.remove || offline.authenticate || offline.openPortalURL)
            XCTAssertFalse(offline.addPortal || offline.setOperationalLogging)
        }
    }

    func testAPendingChangeBlocksChangesButNotEffects() {
        let pending = availability(.fixture()) {
            $0.canSendPortal = false
            $0.canSendInstallation = { _ in false }
        }
        XCTAssertFalse(pending.stop || pending.remove || pending.editDestination || pending.addPortal)
        XCTAssertFalse(pending.setOperationalLogging || pending.setLaunchAtLoginOffer || pending.resetTailnet)
        XCTAssertTrue(pending.copyPortalURL && pending.openPortalURL && pending.refreshLocalApps && pending.selectRemoteApp)
    }

    func testInputsAndPublicAccessLimitEdits() {
        XCTAssertFalse(availability(.fixture()) { $0.editedDestination = nil }.editDestination)
        XCTAssertFalse(availability { $0.isDraftValid = false }.addPortal)
        XCTAssertFalse(availability { $0.isRefreshingLocalApps = true }.refreshLocalApps)

        let remote = PortalDestination.remoteApp(scheme: .https, host: "app.example.com", port: 443)
        XCTAssertTrue(availability(.fixture()) { $0.editedDestination = remote }.editDestination)
        let published = ServicePortal.fixture(publicAccess: .public)
        XCTAssertFalse(availability(published).selectRemoteApp)
        XCTAssertTrue(availability(published).editDestination)
        XCTAssertFalse(availability(published) { $0.editedDestination = remote }.editDestination)
    }

    func testServiceHintsDecidePublicAccess() {
        let remote = PortalDestination.remoteApp(scheme: .https, host: "app.example.com", port: 443)
        let blocked = ServicePortal.fixture(publicAccess: .public, publicAccessStatus: .blocked)
        let cases: [(ServicePortal, makePublic: Bool, makePrivate: Bool, retry: Bool)] = [
            (.fixture(), true, false, false),
            (.fixture(desiredState: .stopped, state: .stopped), true, false, false),
            (.fixture(destination: remote), false, false, false),
            (.fixture(publicAccess: .public, publicAccessStatus: .enabled), false, true, false),
            (blocked, false, true, true),
            (.fixture(publicAccess: .public, publicAccessStatus: .blocked, freshness: .lastKnown), false, true, false),
            (.fixture(publicAccess: .public, lifecycle: .pendingRemoval, publicAccessStatus: .blocked), false, false, false),
        ]
        for (index, (portal, makePublic, makePrivate, retry)) in cases.enumerated() {
            let actions = availability(portal)
            XCTAssertEqual(actions.makePublic, makePublic, "\(index)")
            XCTAssertEqual(actions.makePrivate, makePrivate, "\(index)")
            XCTAssertEqual(actions.retryPublicAccess, retry, "\(index)")
        }
        for portal in [ServicePortal.fixture(), blocked] {
            for disable in [{ $0.isLive = false }, { $0.canSendPortal = false }] as [(inout PortalActionContext) -> Void] {
                let actions = availability(portal, disable)
                XCTAssertFalse(actions.makePublic || actions.makePrivate || actions.retryPublicAccess)
            }
        }
    }

    /// What remains when nothing may be sent: the last-known URL can be copied.
    private func onlyCopying(_ portal: ServicePortal) -> PortalActionAvailability {
        availability(portal) {
            $0.isLive = false
            $0.installationHints = [:]
        }
    }
}
