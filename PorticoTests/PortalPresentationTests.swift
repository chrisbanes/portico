import XCTest
@testable import PorticoApplication

final class PortalPresentationTests: XCTestCase {
    func testFirstRunGuidance() {
        XCTAssertEqual(
            PortalPresentation.prerequisiteGuidance,
            [
                "A tailnet administrator must enable MagicDNS.",
                "A tailnet administrator must enable HTTPS certificates.",
                "Approve the Portal device when your tailnet requires device approval.",
                "Portal names are published to Certificate Transparency logs when certificates are issued.",
            ]
        )
        XCTAssertTrue(PortalPresentation.showsPrerequisiteGuidance(portalCount: 0))
        XCTAssertFalse(PortalPresentation.showsPrerequisiteGuidance(portalCount: 1))
    }

    func testPortalIdentityStatesCollisionAndLastKnownURLRemainSeparate() {
        var portal = ServicePortal.fixture(name: "hermes")
        portal.reachability = .unavailable
        let presentation = PortalPresentation(portal: portal, isStale: true)

        XCTAssertEqual(presentation.portalName, "hermes")
        XCTAssertEqual(presentation.assignedName, "hermes-1")
        XCTAssertEqual(presentation.desiredState, "Enabled")
        XCTAssertEqual(presentation.tailscaleState, "Online — Last Known")
        XCTAssertEqual(presentation.localAppReachability, "Unavailable")
        XCTAssertEqual(presentation.portalURLLabel, "Portal URL — Last Known")
        XCTAssertEqual(
            presentation.collisionExplanation,
            "Tailscale assigned “hermes-1” because “hermes” was unavailable. Portal Name remains “hermes”."
        )
    }

    func testOnlineRemoteAppHasOnlyFixedPortalPresentation() {
        var portal = ServicePortal.fixture(
            name: "hermes",
            destination: .remoteApp(scheme: .https, host: "app.example.com", port: 443)
        )
        portal.connection?.assignedName = "hermes"
        let presentation = PortalPresentation(portal: portal, isStale: false)

        XCTAssertNil(portal.localAppPort)
        XCTAssertEqual(presentation.assignedName, "hermes")
        XCTAssertEqual(presentation.tailscaleState, "Online")
        XCTAssertEqual(presentation.portalURLLabel, "Portal URL")
        XCTAssertNil(presentation.collisionExplanation)
        XCTAssertEqual(presentation.compactState, "Online • Enabled")
    }

    func testPublicAccessProjection() {
        let cases: [(PortalPublicAccess, PortalPublicAccessStatus?, Bool, String)] = [
            (.private, nil, false, "Private — Off"),
            (.private, nil, true, "Private — Off — Last Known"),
            (.private, .off, false, "Private — Off"),
            (.private, .off, true, "Private — Off — Last Known"),
            (.private, .blocked, false, "Private — Off"),
            (.private, .blocked, true, "Private — Off — Last Known"),
            (.private, .enabled, false, "Private — Turning off"),
            (.private, .publishing, false, "Private — Turning off"),
            (.private, .enabled, true, "Private — Turning off — Last Known"),
            (.private, .publishing, true, "Private — Turning off — Last Known"),
            (.public, .publishing, false, "Public — Publishing"),
            (.public, .publishing, true, "Public — Publishing — Last Known"),
            (.public, .enabled, false, "Public — Enabled"),
            (.public, .enabled, true, "Public — Enabled — Last Known"),
            (.public, .blocked, false, "Public — Blocked"),
            (.public, .blocked, true, "Public — Blocked — Last Known"),
            (.public, nil, false, "Public — Status unavailable"),
            (.public, nil, true, "Public — Status unavailable"),
            (.public, .off, false, "Public — Off"),
            (.public, .off, true, "Public — Off — Last Known"),
        ]
        for desiredState in [PortalDesiredState.enabled, .stopped] {
            for state in [PortalTailscaleState.online, .connecting, .error] {
                for reachability in [LocalAppReachabilityState.reachable, .unavailable] {
                    for (publicAccess, listener, isStale, expected) in cases {
                        var portal = ServicePortal.fixture(publicAccess: publicAccess, desiredState: desiredState, state: state)
                        portal.reachability = reachability
                        portal.connection?.publicAccessStatus = listener
                        XCTAssertEqual(PortalPresentation(portal: portal, isStale: isStale).publicAccessState, expected)
                    }
                }
            }
        }
    }

    func testSummariesNamePublicAccessOnlyWhileItMatters() {
        func sidebar(_ access: PortalPublicAccess, _ status: PortalPublicAccessStatus, isStale: Bool = false) -> String {
            PortalPresentation(portal: .fixture(publicAccess: access, publicAccessStatus: status), isStale: isStale).sidebarState
        }
        XCTAssertEqual(sidebar(.private, .off), "Online")
        XCTAssertEqual(sidebar(.private, .enabled), "Online • Private — Turning off")
        XCTAssertEqual(sidebar(.public, .blocked), "Online • Public — Blocked")
        XCTAssertEqual(
            sidebar(.public, .enabled, isStale: true),
            "Online — Last Known • Public — Enabled — Last Known"
        )
    }

    func testPublicAccessWordingStatesTheFacts() {
        for fact in ["Anyone on the internet who has the URL", "tailnet policy does not protect", "needs its own security"] {
            XCTAssertTrue(PortalPresentation.publicAccessWarning.contains(fact), fact)
        }
        for fact in ["Only your tailnet", "tailnet administrator", "allow Funnel", "MagicDNS", "HTTPS certificates", "Portico cannot change", "retry"] {
            XCTAssertTrue(PortalPresentation.publicAccessGuidance.contains(fact), fact)
        }
        for fact in ["public listener is set up", "does not prove", "internet can reach", "public DNS", "take a while"] {
            XCTAssertTrue(PortalPresentation.publicAccessEnabledNote.localizedCaseInsensitiveContains(fact), fact)
        }
    }

    func testAnnouncementsAreFixedAndContainNoRuntimeFacts() {
        XCTAssertEqual(PorticoAnnouncement.text(for: .serviceConnected), "Service connected.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .serviceTerminalFailure), "Service unavailable.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .portalOnline), "Portal online.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .publicAccessOff(portalName: "first")), "Public Access off for Portal “first”.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .publicAccessPublishing(portalName: "first")), "Public Access publishing for Portal “first”.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .publicAccessEnabled(portalName: "first")), "Public Access enabled for Portal “first”.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .publicAccessBlocked(portalName: "first")), "Public Access blocked for Portal “first”.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .removalSucceeded), "Portal removal completed.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .removalFailed), "Portal removal failed.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .preferenceRestartCompleted), "Logging preference restart completed.")
        XCTAssertEqual(PorticoAnnouncement.text(for: .preferenceRestartFailed), "Logging preference restart failed.")
    }
}
