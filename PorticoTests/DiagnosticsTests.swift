import XCTest
@testable import PorticoApplication

final class DiagnosticsTests: XCTestCase {
    func testHistoryEvictsOldestAndReportJoinsLocalAndServiceFacts() {
        var nextTimestamp: TimeInterval = 0
        let history = DiagnosticHistory(dateProvider: {
            defer { nextTimestamp += 1 }
            return Date(timeIntervalSince1970: nextTimestamp)
        })
        history.record(.service(.runtimeUnavailable))
        for index in 0..<200 {
            history.record(.portal(
                name: "hermes",
                desired: .enabled,
                tailscale: .online,
                reachability: .reachable,
                stale: index.isMultiple(of: 2)
            ))
        }

        XCTAssertEqual(history.entries.count, 200)
        XCTAssertEqual(history.entries.first?.timestamp, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(history.entries.last?.timestamp, Date(timeIntervalSince1970: 200))

        let report = DiagnosticReportRenderer.render(
            versions: DiagnosticVersions(porticoShort: "1.2", porticoBuild: "34"),
            status: .runtimeUnavailable,
            serviceReport: "The service's own report",
            history: history.entries
        )
        for value in [
            "Portico 1.2 (34)", "Management protocol 1", "Service: Service unavailable",
            "The service's own report", "Portal hermes: desired enabled, Tailscale online, reachability reachable, facts stale",
        ] {
            XCTAssertTrue(report.contains(value), value)
        }
    }

    func testReportWithoutTheServiceHasOnlyTheLocalPart() {
        let report = DiagnosticReportRenderer.render(
            versions: DiagnosticVersions(appName: "Portico Dev", porticoShort: "1.2", porticoBuild: "34"),
            status: .notRunning,
            serviceReport: nil,
            history: []
        )
        XCTAssertEqual(report, """
        Portico Dev 1.2 (34)
        Management protocol 1
        Service: Service not running

        Service report
        Unavailable

        History
        """)
    }

    func testRecordingTheSamePortalEventTwiceKeepsOneEntry() {
        let history = DiagnosticHistory()

        history.record(portalEvent("hermes"))
        history.record(portalEvent("hermes"))

        XCTAssertEqual(history.entries.count, 1)
    }

    func testInterleavedUnchangedPortalEventsKeepOneEntryPerPortalUntilOneChanges() {
        let history = DiagnosticHistory()

        for name in ["a", "b", "a", "b"] {
            history.record(portalEvent(name))
        }
        XCTAssertEqual(history.entries.count, 2)

        history.record(portalEvent("a", tailscale: .stopped))
        XCTAssertEqual(history.entries.count, 3)
        XCTAssertEqual(history.entries.last?.event, portalEvent("a", tailscale: .stopped))
    }

    func testServiceEventsStillRecordAroundUnchangedPortalEvents() {
        let history = DiagnosticHistory()

        history.record(portalEvent("hermes"))
        history.record(.service(.runtimeUnavailable))
        history.record(portalEvent("hermes"))
        history.record(.service(.runtimeUnavailable))

        XCTAssertEqual(history.entries.map(\.event), [
            portalEvent("hermes"), .service(.runtimeUnavailable), .service(.runtimeUnavailable),
        ])
    }

    private func portalEvent(
        _ name: String,
        tailscale: PortalTailscaleState = .online
    ) -> DiagnosticEvent {
        .portal(
            name: name,
            desired: .enabled,
            tailscale: tailscale,
            reachability: .reachable,
            stale: false
        )
    }
}
