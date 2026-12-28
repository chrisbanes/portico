import XCTest
@testable import PorticoApplication

final class PendingRequestStoreTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("pending-requests.json") }
    private let request = PendingRequest(
        expectedRevision: 7,
        mutation: .createPortal(name: "demo", destination: .localApp(port: 3000), publicAccess: .private)
    )

    override func setUp() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("requests", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    func testRequestsSurviveReloadUnchangedWithPrivateModes() throws {
        XCTAssertEqual(PendingRequestStore(directory: directory).load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let mutations: [ManagementMutation] = [
            request.mutation,
            .setDesiredState(portalID: UUID(), state: .stopped),
            .setDestination(portalID: UUID(), destination: .remoteApp(scheme: .https, host: "example.com", port: 443)),
            .setLaunchAtLoginOffer(.accepted), .setOperationalLogging(.disabled), .removePortal(portalID: UUID()),
            .retryRemoval(portalID: UUID()), .resumeEnrolment(portalID: UUID()), .dismissAlert(alertID: UUID()),
            .resetTailnet, .retryRuntime,
            .setPublicAccess(portalID: UUID(), publicAccess: .public),
            .setPublicAccess(portalID: UUID(), publicAccess: .private),
            .retryPublicAccess(portalID: UUID()),
        ]
        let requests = mutations.map { PendingRequest(expectedRevision: 7, mutation: $0) }
        try PendingRequestStore(directory: directory).save(requests)

        XCTAssertEqual(PendingRequestStore(directory: directory).load(), requests)
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["pending-requests.json"])
    }

    func testFailedSaveThrowsAndLeavesNoTemporaryFile() throws {
        let store = PendingRequestStore(directory: directory)
        try store.save([request])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)

        XCTAssertThrowsError(try store.save([]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["pending-requests.json"])
    }

    func testUnreadableRequestsArePreservedAndReportedUntilAcknowledged() throws {
        try PendingRequestStore(directory: directory).save([request])
        for corrupt in [Data("{".utf8), Data(#"{"version":2,"requests":[]}"#.utf8)] {
            try corrupt.write(to: file)
            let store = PendingRequestStore(directory: directory)
            XCTAssertEqual(store.load(), [])
            XCTAssertTrue(store.hasUnreadableRequests)

            let relaunched = PendingRequestStore(directory: directory)
            XCTAssertEqual(relaunched.load(), [])
            XCTAssertTrue(relaunched.hasUnreadableRequests)
            let preserved = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertTrue(try preserved.contains { try Data(contentsOf: $0) == corrupt })

            relaunched.acknowledgeUnreadableRequests()
            XCTAssertFalse(relaunched.hasUnreadableRequests)
            try relaunched.save([request])
        }
    }

    func testUnreadableRequestsThatCannotBeMovedBlockSaving() throws {
        try PendingRequestStore(directory: directory).save([request])
        try Data("{".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)

        let store = PendingRequestStore(directory: directory)
        XCTAssertEqual(store.load(), [])
        XCTAssertTrue(store.hasUnreadableRequests)
        XCTAssertThrowsError(try store.save([request]))
        XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
    }

    private func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }
}
