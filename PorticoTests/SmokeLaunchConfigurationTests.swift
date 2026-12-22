import Foundation
import XCTest
@testable import PorticoApplication

final class SmokeLaunchConfigurationTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        root = "/private/tmp/PorticoSmoke.\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: root)
    }

    private func current(
        consent: String? = SmokeLaunchConfiguration.consentValue,
        root: String?,
        variant: AppVariant = .dev
    ) throws -> SmokeLaunchConfiguration? {
        var environment: [String: String] = [:]
        environment[SmokeLaunchConfiguration.consentEnvironmentKey] = consent
        environment[SmokeLaunchConfiguration.rootEnvironmentKey] = root
        return try SmokeLaunchConfiguration.current(environment: environment, variant: variant)
    }

    func testAdmitsOnlyTheTestEndpointUnderTheTemporaryRoot() throws {
        let configuration = try XCTUnwrap(try current(root: root))
        XCTAssertEqual(configuration.endpoint, ManagementEndpoint(base: "\(root!)/run", variant: "portico-test"))
        XCTAssertNil(try current(consent: nil, root: nil))
    }

    func testPartialOrUnsafeRequestsThrowRatherThanFallBack() throws {
        XCTAssertThrowsError(try current(consent: nil, root: root))
        XCTAssertThrowsError(try current(consent: "yes", root: root))
        XCTAssertThrowsError(try current(root: root, variant: .production))
        let link = "/private/tmp/PorticoSmoke.\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: root)
        defer { try? FileManager.default.removeItem(atPath: link) }
        for unsafe in [nil, "", "/private/tmp", link, "\(root!)/", "\(root!)/..", "\(root!)-missing", NSHomeDirectory()] {
            XCTAssertThrowsError(try current(root: unsafe), unsafe ?? "nil")
        }
    }

    func testWitnessRecordsThePortalsTheAppSaw() throws {
        let portal = ServicePortal.fixture(name: "hermes")
        try XCTUnwrap(try current(root: root)).recordSnapshot(.fixture(portals: [portal]))
        XCTAssertEqual(
            try String(contentsOfFile: "\(root!)/smoke-snapshot-witness", encoding: .utf8),
            "portal \(portal.id.uuidString.lowercased()) hermes enabled\n"
        )
    }
}
