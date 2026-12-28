import Darwin
import XCTest
@testable import PorticoApplication

@MainActor
final class ManagementConnectionTests: XCTestCase {
    private var server: FakeManagementServer!
    private var connection: ManagementConnection!
    private var events: [ManagementEvent] = []

    override func setUp() async throws {
        server = try FakeManagementServer()
        connection = makeConnection()
    }

    override func tearDown() async throws {
        connection.stop()
        server.stop()
    }

    private func makeConnection(callTimeout: TimeInterval = 5, reconnectDelay: TimeInterval = 0.02) -> ManagementConnection {
        let connection = ManagementConnection(endpoint: server.endpoint, callTimeout: callTimeout, reconnectDelay: reconnectDelay)
        connection.onEvent = { [weak self] in self?.events.append($0) }
        return connection
    }

    // MARK: Handshake

    func testHelloThenSubscribeDeliversOrderedSnapshotsWithUnknownFieldsTolerated() async throws {
        server.onCall = { call, peer in
            peer.send(#"{"type":"reply","callID":"\#(call.id)","result":{},"later":1}"#)
            peer.send(#"{"type":"somethingLater"}"#)
            peer.send(#"{"type":"snapshot","later":[],"snapshot":\#(snapshotJSON(sequence: 1, portals: [portalJSON("one")]))}"#)
            peer.send(#"{"type":"snapshot","snapshot":\#(snapshotJSON(sequence: 2))}"#)
        }
        connection.start()
        await wait { self.snapshots.count == 2 }

        XCTAssertEqual(server.received.first, #"{"type":"hello","version":1}"#)
        XCTAssertEqual(server.calls.map(\.method), ["subscribe"])
        XCTAssertEqual(server.calls[0].id, server.calls[0].id.lowercased())
        XCTAssertEqual(events.first, .connected)
        XCTAssertEqual(snapshots.map(\.sequence), [1, 2])
        let portal = try XCTUnwrap(snapshots[0].portals.first)
        XCTAssertEqual(portal.connection?.portalURL?.absoluteString, "https://one.demo.ts.net")
        XCTAssertEqual(portal.connection?.freshness, .lastKnown)
        XCTAssertEqual(portal.availability["start"], ServiceAvailability(available: false, reason: .notAvailable))
        XCTAssertEqual(snapshots[0].alerts.first?.createdAt, Date(timeIntervalSince1970: 1_767_225_600))
    }

    func testADestinationTheServiceAcceptedIsShownEvenIfTheUserCouldNotTypeIt() async {
        let portal = portalJSON("one").replacingOccurrences(
            of: #"{"kind":"localApp","port":3000}"#,
            with: #"{"kind":"remoteApp","scheme":"https","host":"127.example.com","port":443,"later":true}"#
        )
        server.onCall = { _, peer in
            peer.send(#"{"type":"snapshot","snapshot":\#(snapshotJSON(sequence: 1, portals: [portal]))}"#)
        }
        connection.start()
        await wait { !self.snapshots.isEmpty || self.events.last == .disconnected(.incompatible) }
        XCTAssertEqual(
            snapshots.first?.portals.map(\.destination),
            [.remoteApp(scheme: .https, host: "127.example.com", port: 443)]
        )
        XCTAssertNil(PortalDestination(remoteAppScheme: .https, host: "127.example.com", port: 443))
    }

    func testIncompatibleVersionStopsUntilStartedAgain() async {
        server.hello = #"{"type":"error","error":{"code":"incompatibleVersion","retryable":false},"supportedVersions":[2]}"#
        connection.start()
        await wait { self.events == [.disconnected(.incompatible)] }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(server.accepted, 1)

        server.hello = FakeManagementServer.compatibleHello
        connection.start()
        await wait { self.events.last == .connected }
    }

    func testUnknownSafetyRelevantEnumsAreIncompatible() async {
        let unknown = [
            snapshotJSON(sequence: 1).replacingOccurrences(of: #""runtime":"running""#, with: #""runtime":"paused""#),
            snapshotJSON(sequence: 1, portals: [portalJSON("one").replacingOccurrences(of: #""active""#, with: #""archived""#)]),
        ]
        for snapshot in unknown {
            events = []
            server.onCall = { _, peer in peer.send(#"{"type":"snapshot","snapshot":\#(snapshot)}"#) }
            connection.start()
            await wait { self.events.last == .disconnected(.incompatible) }
            XCTAssertEqual(snapshots, [])
        }
    }

    func testRefusedSubscriptionFallsBackToOneSnapshot() async {
        server.onCall = { call, peer in
            if call.method == "subscribe" {
                peer.send(#"{"type":"reply","callID":"\#(call.id)","error":{"code":"unsupportedState","retryable":false}}"#)
            } else {
                let result = snapshotJSON(sequence: 0)
                    .replacingOccurrences(of: #""persistenceHealthy":true"#, with: #""persistenceHealthy":false,"startupFailure":"unsupportedState""#)
                peer.send(#"{"type":"reply","callID":"\#(call.id)","result":\#(result)}"#)
            }
        }
        connection.start()
        await wait { self.snapshots.first?.service.startupFailure == .unsupportedState }
        XCTAssertEqual(server.calls.map(\.method), ["subscribe", "getSnapshot"])
    }

    func testAnyOtherSubscriptionErrorReconnectsInsteadOfLookingLive() async {
        server.onCall = { call, peer in
            let refused = call.method == "subscribe" && self.server.accepted == 1
            let body = refused
                ? #""error":{"code":"capacityExceeded","retryable":true}"#
                : #""result":\#(call.method == "subscribe" ? "{}" : snapshotJSON(sequence: 0))"#
            peer.send(#"{"type":"reply","callID":"\#(call.id)",\#(body)}"#)
        }
        connection.start()
        await wait { self.server.calls.count == 2 }
        XCTAssertEqual(server.calls.map(\.method), ["subscribe", "subscribe"])
        XCTAssertEqual(events, [.connected, .disconnected(.lost), .connected])
    }

    func testReconnectionBacksOffUntilASnapshotArrives() async {
        connection.stop()
        connection = makeConnection(reconnectDelay: 0.1)
        server.onCall = { call, peer in
            guard self.server.accepted >= 4 else {
                return peer.send(#"{"type":"reply","callID":"\#(call.id)","error":{"code":"capacityExceeded","retryable":true}}"#)
            }
            peer.send(#"{"type":"snapshot","snapshot":\#(snapshotJSON(sequence: 1))}"#)
            if self.server.accepted == 4 { peer.close() }
        }
        let started = Date()
        connection.start()
        await wait { self.server.accepted == 4 }
        // 0.1 + 0.2 + 0.3 s; a handshake alone must not start over at 0.1.
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.6)

        await wait { self.snapshots.count == 1 && self.events.last == .disconnected(.lost) }
        let lost = Date()
        await wait { self.server.accepted == 5 }
        XCTAssertLessThan(Date().timeIntervalSince(lost), 0.35, "not the fourth step, 0.4 s")
    }

    // MARK: Framing

    func testFrameLengthLimits() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let (reader, writer) = (pair[0], pair[1])
        defer {
            close(reader)
            close(writer)
        }
        for length in [0, ManagementFrame.maximumLength + 1] {
            XCTAssertThrowsError(try ManagementFrame.write(Data(count: length), to: writer))
            let header = withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) }
            XCTAssertEqual(header.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, 4) }, 4)
            XCTAssertThrowsError(try ManagementFrame.read(from: reader)) {
                XCTAssertEqual($0 as? ManagementTransportError, .incompatible)
            }
        }
        let largest = Data(repeating: 7, count: ManagementFrame.maximumLength)
        DispatchQueue.global().async { try? ManagementFrame.write(largest, to: writer) }
        XCTAssertEqual(try ManagementFrame.read(from: reader), largest)
    }

    func testFramesSplitAcrossReadsAreReassembled() async {
        server.chunk = 7
        server.onCall = { _, peer in peer.send(#"{"type":"snapshot","snapshot":\#(snapshotJSON(sequence: 1))}"#) }
        connection.start()
        await wait { self.snapshots.count == 1 }
    }

    // MARK: Paging

    func testPagedSnapshotsArePresentedOnlyWhenCompleteAndInOrder() throws {
        func frame(_ json: String) throws -> ManagementServerFrame {
            try ManagementServerFrame.decode(ManagementServerFrame.self, from: Data(json.utf8))
        }
        let begin = #"{"type":"snapshotBegin","epoch":"e","sequence":4,"revision":3,"pageCount":2}"#
        let first = #"{"type":"snapshotPage","pageIndex":0,"snapshot":\#(snapshotJSON(sequence: 4)),"portals":[\#(portalJSON("one"))]}"#
        let second = #"{"type":"snapshotPage","pageIndex":1,"portals":[\#(portalJSON("two"))]}"#
        let end = #"{"type":"snapshotEnd","sequence":4}"#
        func assemble(_ frames: [String]) throws -> [ServiceSnapshot] {
            var assembler = SnapshotAssembler()
            return try frames.compactMap { assembler.feed(try frame($0)) }
        }

        XCTAssertEqual(try assemble([begin, first, second, end]).map { $0.portals.map(\.name) }, [["one", "two"]])
        // A restarted set replaces the interrupted one.
        XCTAssertEqual(try assemble([begin, first, begin, first, second, end]).count, 1)
        for broken in [
            [begin, second, first, end],
            [begin, first, end],
            [begin, first, first, second, end],
            [first, second, end],
            [begin, first, second, end.replacingOccurrences(of: "4", with: "5")],
            [begin.replacingOccurrences(of: #""e""#, with: #""f""#), first, second, end],
            [begin.replacingOccurrences(of: #""revision":3"#, with: #""revision":2"#), first, second, end],
        ] {
            XCTAssertEqual(try assemble(broken), [], "\(broken.map { $0.prefix(40) })")
        }
    }

    // MARK: Mutations

    func testMutationCarriesItsIdentityAndSettlesOnEachReply() async throws {
        let request = PendingRequest(expectedRevision: 7, mutation: .removePortal(portalID: UUID()))
        let id = request.requestID.uuid.uuidString.lowercased()
        var replies = [
            #""result":{"requestID":"\#(id)","acceptedAt":"2026-01-01T00:00:00.123456789Z","recoverUntil":"2026-01-08T00:00:00Z","acceptedRevision":8,"operation":"removePortal","outcome":"accepted"}"#,
            #""error":{"code":"revisionConflict","retryable":false}"#,
            #""uncertain":true"#,
        ]
        server.onCall = { call, peer in
            guard call.method != "subscribe" else { return }
            peer.send(#"{"type":"reply","callID":"\#(call.id)",\#(replies.removeFirst())}"#)
        }
        connection.start()
        await wait { self.events == [.connected] }

        var outcomes: [MutationOutcome] = []
        for count in 1...3 {
            connection.send(request) { outcomes.append($0) }
            await wait { outcomes.count == count }
        }
        XCTAssertEqual(outcomes, [
            .accepted(ManagementReceipt(requestID: request.requestID.uuid, acceptedRevision: 8, outcome: .accepted)),
            .rejected(ManagementError(code: .revisionConflict)),
            .uncertain,
        ])
        let sent = try XCTUnwrap(server.calls.last)
        XCTAssertEqual(sent.json["requestID"] as? String, id)
        XCTAssertEqual(sent.json["issuedAt"] as? String, request.issuedAt)
        XCTAssertTrue(request.issuedAt.hasSuffix("Z"))
        XCTAssertEqual(sent.json["expectedRevision"] as? Int, 7)
        XCTAssertEqual(Set(sent.json.keys), ["type", "callID", "method", "params", "requestID", "issuedAt", "expectedRevision"])
        let params = try XCTUnwrap(sent.json["params"] as? [String: AnyHashable])
        XCTAssertEqual(params, [
            "portalID": try XCTUnwrap(request.mutation.portalID).uuidString.lowercased(),
            "confirmed": true,
        ])
    }

    func testPublicAccessParamsConfirmOnlyPublic() async throws {
        connection.start()
        await wait { self.events == [.connected] }
        let id = UUID()
        let portalID = id.uuidString.lowercased()
        let cases: [(ManagementMutation, String, [String: AnyHashable])] = [
            (.setPublicAccess(portalID: id, publicAccess: .public), "setPublicAccess",
             ["portalID": portalID, "publicAccess": "public", "confirmed": true]),
            (.setPublicAccess(portalID: id, publicAccess: .private), "setPublicAccess",
             ["portalID": portalID, "publicAccess": "private"]),
            (.retryPublicAccess(portalID: id), "retryPublicAccess", ["portalID": portalID]),
        ]
        for (mutation, method, params) in cases {
            let request = PendingRequest(expectedRevision: 7, mutation: mutation)
            let requestID = request.requestID.uuid.uuidString.lowercased()
            connection.send(request) { _ in }
            await wait { self.server.calls.contains { $0.json["requestID"] as? String == requestID } }
            let call = try XCTUnwrap(server.calls.first { $0.json["requestID"] as? String == requestID })
            XCTAssertEqual(call.method, method)
            XCTAssertEqual(call.json["params"] as? [String: AnyHashable], params)
        }
    }

    func testMutationIsUncertainWhenTheConnectionDropsBeforeOrAfterItIsWritten() async {
        let request = PendingRequest(expectedRevision: 7, mutation: .resetTailnet)
        var outcomes: [MutationOutcome] = []
        connection.send(request) { outcomes.append($0) }
        XCTAssertEqual(outcomes, [.uncertain])

        server.onCall = { call, peer in if call.method == "resetTailnet" { peer.close() } }
        connection.start()
        await wait { self.events == [.connected] }
        connection.send(request) { outcomes.append($0) }
        await wait { outcomes == [.uncertain, .uncertain] && self.events.last == .connected && self.events.count == 3 }
        XCTAssertEqual(events, [.connected, .disconnected(.lost), .connected])
        XCTAssertEqual(server.calls.filter { $0.method == "resetTailnet" }.count, 1, "the connection never resends")
    }

    func testSilentServiceTimesOutAsUncertainAndReconnects() async {
        connection.stop()
        connection = makeConnection(callTimeout: 0.1)
        connection.start()
        await wait { self.events == [.connected] }
        var outcome: MutationOutcome?
        connection.send(PendingRequest(expectedRevision: 1, mutation: .retryRuntime)) { outcome = $0 }
        await wait { outcome == .uncertain && self.events.contains(.disconnected(.lost)) }
    }

    func testReads() async throws {
        let request = PendingRequest(expectedRevision: 1, mutation: .retryRuntime)
        server.onCall = { call, peer in
            let result: String
            switch call.method {
            case "getRequestResult": result = #""result":{"notAccepted":true}"#
            case "discoverLocalApps": result = #""result":{"candidates":[{"localAppPort":3000,"processLabel":"node"}]}"#
            case "getDiagnostics": result = #""error":{"code":"runtimeUnavailable","retryable":true}"#
            default: return
            }
            peer.send(#"{"type":"reply","callID":"\#(call.id)",\#(result)}"#)
        }
        connection.start()
        await wait { self.events == [.connected] }

        var result: Result<RequestResult, ManagementCallError>?
        var candidates: Result<[LocalAppCandidatePayload], ManagementCallError>?
        var report: Result<String, ManagementCallError>?
        connection.requestResult(for: request) { result = $0 }
        connection.discoverLocalApps { candidates = $0 }
        connection.diagnostics { report = $0 }
        await wait { report != nil }
        XCTAssertEqual(result, .success(.notAccepted))
        XCTAssertEqual(candidates, .success([LocalAppCandidatePayload(localAppPort: 3000, processLabel: "node", suggestedPortalName: nil)]))
        XCTAssertEqual(report, .failure(.service(ManagementError(code: .runtimeUnavailable, retryable: true))))
        let params = try XCTUnwrap(server.calls.first { $0.method == "getRequestResult" }?.json["params"] as? [String: String])
        XCTAssertEqual(params, ["requestID": request.requestID.uuid.uuidString.lowercased(), "issuedAt": request.issuedAt])
        XCTAssertNil(server.calls.last?.json["requestID"])
    }

    func testEnrolmentURLIsDeliveredButNeverPrinted() async throws {
        let (request, portal) = (UUID(), UUID())
        server.onCall = { _, peer in
            peer.send(#"{"type":"enrolment","event":"authenticationURL","requestID":"\#(request.uuidString.lowercased())","portalID":"\#(portal.uuidString.lowercased())","nonce":"n","url":"https://login.tailscale.com/a/secret"}"#)
        }
        connection.start()
        await wait { self.events.count == 2 }
        guard case let .enrolment(event) = events.last else { return XCTFail("no enrolment event") }
        XCTAssertEqual(event.url, "https://login.tailscale.com/a/secret")
        XCTAssertEqual(event.requestID, request)
        XCTAssertEqual(event.portalID, portal)
        XCTAssertFalse("\(event) \(String(reflecting: event)) \(events)".contains("secret"))
    }

    // MARK: Endpoint

    func testUnsafeEndpointsAreRefusedWithoutConnecting() throws {
        let directory = server.directory
        XCTAssertEqual(chmod(directory, 0o755), 0)
        assertConnect(throws: .unsafeEndpoint)
        XCTAssertEqual(chmod(directory, 0o700), 0)

        let moved = directory + "-moved"
        try FileManager.default.moveItem(atPath: directory, toPath: moved)
        assertConnect(throws: .unreachable)
        try FileManager.default.createSymbolicLink(atPath: directory, withDestinationPath: moved)
        assertConnect(throws: .unsafeEndpoint)
        try FileManager.default.removeItem(atPath: directory)
        try FileManager.default.moveItem(atPath: moved, toPath: directory)

        XCTAssertEqual(chmod(server.base, 0o770), 0)
        assertConnect(throws: .unsafeEndpoint)
        XCTAssertEqual(chmod(server.base, 0o700), 0)

        let socket = directory + "/management.sock"
        try FileManager.default.moveItem(atPath: socket, toPath: socket + ".real")
        assertConnect(throws: .unreachable)
        try Data().write(to: URL(fileURLWithPath: socket))
        assertConnect(throws: .unsafeEndpoint)
        try FileManager.default.removeItem(atPath: socket)
        try FileManager.default.createSymbolicLink(atPath: socket, withDestinationPath: socket + ".real")
        assertConnect(throws: .unsafeEndpoint)
        XCTAssertEqual(server.accepted, 0)
    }

    func testUserEndpointUsesTheSystemDirectoryNotTheEnvironment() throws {
        let previous = getenv("TMPDIR").map { String(cString: $0) }
        setenv("TMPDIR", "/nowhere", 1)
        defer { if let previous { setenv("TMPDIR", previous, 1) } else { unsetenv("TMPDIR") } }
        let endpoint = try XCTUnwrap(ManagementEndpoint.user(variant: "portico-test"))
        XCTAssertTrue(endpoint.base.hasPrefix("/var/folders/"), endpoint.base)
    }

    // MARK: Helpers

    private var snapshots: [ServiceSnapshot] {
        events.compactMap { if case let .snapshot(snapshot) = $0 { snapshot } else { nil } }
    }

    private func assertConnect(throws expected: ManagementTransportError, line: UInt = #line) {
        XCTAssertThrowsError(try server.endpoint.connect(), line: line) {
            XCTAssertEqual($0 as? ManagementTransportError, expected, line: line)
        }
    }

    private func wait(line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; events: \(events)", line: line) }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private func snapshotJSON(sequence: Int, portals: [String] = []) -> String {
    #"{"version":1,"epoch":"e","sequence":\#(sequence),"revision":3,"service":{"runtime":"running","persistenceHealthy":true,"automaticDiscovery":true,"launchAtLoginOfferCapable":false},"operationalLogging":"enabled","launchAtLoginOffer":"notOffered","tailnetBound":true,"alerts":[{"id":"\#(UUID().uuidString.lowercased())","kind":"crossTailnetRejection","portalName":"old","createdAt":"2026-01-01T00:00:00.123456789Z"}],"portals":[\#(portals.joined(separator: ","))],"availability":{"createPortal":{"available":true}}}"#
}

private func portalJSON(_ name: String) -> String {
    #"{"id":"\#(UUID().uuidString.lowercased())","name":"\#(name)","destination":{"kind":"localApp","port":3000},"publicAccess":"private","desiredState":"enabled","lifecycle":"active","connection":{"state":"online","assignedName":"\#(name)","portalURL":"https://\#(name).demo.ts.net","addresses":["100.64.0.1"],"freshness":"lastKnown"},"reachability":"reachable","availability":{"start":{"available":false,"reason":"notAvailable"}}}"#
}

/// A real Unix socket server in a private temporary directory.
private final class FakeManagementServer: @unchecked Sendable {
    static let compatibleHello = #"{"type":"hello","version":1,"epoch":"e","capabilities":{"automaticDiscovery":"available"}}"#

    struct Call {
        let id: String
        let method: String
        let json: [String: Any]
    }

    struct Peer {
        let descriptor: Int32
        let chunk: Int?

        func send(_ json: String) {
            let payload = Data(json.utf8)
            guard let chunk else {
                try? ManagementFrame.write(payload, to: descriptor)
                return
            }
            let frame = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload
            for start in stride(from: 0, to: frame.count, by: chunk) {
                let part = frame[start..<min(start + chunk, frame.count)]
                _ = part.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                usleep(50)
            }
        }

        func close() { shutdown(descriptor, SHUT_RDWR) }
    }

    let base: String
    var directory: String { base + "/portico-test" }
    var endpoint: ManagementEndpoint { ManagementEndpoint(base: base, variant: "portico-test") }

    private let listener: Int32
    private let lock = NSLock()
    private var state = State()

    private struct State {
        var hello = FakeManagementServer.compatibleHello
        var chunk: Int?
        var onCall: (Call, Peer) -> Void = { _, _ in }
        var received: [String] = []
        var calls: [Call] = []
        var accepted = 0
    }

    private func locked<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    var hello: String { get { locked { $0.hello } } set { locked { $0.hello = newValue } } }
    var chunk: Int? { get { locked { $0.chunk } } set { locked { $0.chunk = newValue } } }
    var onCall: (Call, Peer) -> Void { get { locked { $0.onCall } } set { locked { $0.onCall = newValue } } }
    var received: [String] { locked { $0.received } }
    var calls: [Call] { locked { $0.calls } }
    var accepted: Int { locked { $0.accepted } }

    init() throws {
        base = NSTemporaryDirectory() + "p" + UUID().uuidString.prefix(8)
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try FileManager.default.createDirectory(
            atPath: base + "/portico-test",
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(base, 0o700)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array((base + "/portico-test/management.sock").utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw POSIXError(.EIO) }
        Thread.detachNewThread { [self] in
            while true {
                let peer = accept(listener, nil, nil)
                guard peer >= 0 else { return }
                locked { $0.accepted += 1 }
                Thread.detachNewThread { [self] in serve(peer) }
            }
        }
    }

    func stop() {
        close(listener)
        try? FileManager.default.removeItem(atPath: base)
    }

    private func serve(_ descriptor: Int32) {
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        defer { close(descriptor) }
        let peer = Peer(descriptor: descriptor, chunk: chunk)
        guard let greeting = try? ManagementFrame.read(from: descriptor) else { return }
        locked { $0.received.append(String(decoding: greeting, as: UTF8.self)) }
        peer.send(hello)
        while let data = try? ManagementFrame.read(from: descriptor) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = json["callID"] as? String, let method = json["method"] as? String
            else { return }
            let call = Call(id: id, method: method, json: json)
            locked { $0.calls.append(call) }
            onCall(call, peer)
        }
    }
}
