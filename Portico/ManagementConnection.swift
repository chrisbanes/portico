import Darwin
import Foundation

/// Where the management service listens. The checks mirror
/// `helper/internal/ipc/endpoint.go`: nothing is sent to a socket another user
/// could have placed there.
struct ManagementEndpoint: Equatable {
    let base: String
    let variant: String

    init(base: String, variant: String) {
        self.base = base
        self.variant = variant
    }

    /// The endpoint in this user's OS runtime directory, never from `TMPDIR`.
    static func user(variant: String) -> ManagementEndpoint? {
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size) == size else { return nil }
        return ManagementEndpoint(base: String(cString: buffer), variant: variant)
    }

    /// Connects to the socket after checking its directory, type, owner and peer.
    func connect() throws -> Int32 {
        guard geteuid() != 0, base.hasPrefix("/"), let resolved = realpath(base, nil) else {
            throw ManagementTransportError.unsafeEndpoint
        }
        defer { free(resolved) }
        let root = String(cString: resolved)
        try Self.checkBase(root)
        let directory = "\(root)/\(variant)"
        try Self.checkDirectory(directory)
        let path = "\(directory)/management.sock"

        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw errno == ENOENT ? ManagementTransportError.unreachable : .unsafeEndpoint
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
            throw ManagementTransportError.unsafeEndpoint
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ManagementTransportError.unsafeEndpoint
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ManagementTransportError.unreachable }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(descriptor)
            throw ManagementTransportError.unreachable
        }
        var uid = uid_t(0)
        var gid = gid_t(0)
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid() else {
            close(descriptor)
            throw ManagementTransportError.unsafeEndpoint
        }
        return descriptor
    }

    /// The base must be ours alone, under ancestors that no other user can swap.
    private static func checkBase(_ base: String) throws {
        var info = stat()
        guard lstat(base, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw ManagementTransportError.unsafeEndpoint }
        var directory = base
        while directory != "/" {
            directory = (directory as NSString).deletingLastPathComponent
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0 || info.st_mode & S_ISVTX != 0
            else { throw ManagementTransportError.unsafeEndpoint }
        }
    }

    private static func checkDirectory(_ path: String) throws {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? ManagementTransportError.unreachable : .unsafeEndpoint
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw ManagementTransportError.unsafeEndpoint
        }
    }
}

enum ManagementTransportError: Error {
    case unreachable
    case unsafeEndpoint
    case incompatible
    case closed

    var disconnection: ManagementDisconnection {
        switch self {
        case .unreachable: .unreachable
        case .unsafeEndpoint: .unsafeEndpoint
        case .incompatible: .incompatible
        case .closed: .lost
        }
    }
}

/// Four-byte big-endian length, then that many bytes of JSON.
enum ManagementFrame {
    static let maximumLength = 1 << 20

    static func read(from descriptor: Int32) throws -> Data {
        let header = try readExactly(4, from: descriptor)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard (1...maximumLength).contains(length) else { throw ManagementTransportError.incompatible }
        return try readExactly(length, from: descriptor)
    }

    static func write(_ payload: Data, to descriptor: Int32) throws {
        guard (1...maximumLength).contains(payload.count) else { throw ManagementTransportError.incompatible }
        var frame = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) }
        frame.append(payload)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw ManagementTransportError.closed }
                offset += written
            }
        }
    }

    private static func readExactly(_ count: Int, from descriptor: Int32) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                let received = Darwin.read(descriptor, bytes.baseAddress! + offset, count - offset)
                if received < 0, errno == EINTR { continue }
                guard received > 0 else { throw ManagementTransportError.closed }
                offset += received
            }
        }
        return data
    }
}

/// Every member a server frame may carry. Unknown members are tolerated.
struct ManagementServerFrame: Decodable {
    var type: String
    var version: Int?
    var callID: UUID?
    var uncertain: Bool?
    var error: ManagementError?
    var epoch: String?
    var sequence: UInt64?
    var revision: UInt64?
    var pageCount: Int?
    var pageIndex: Int?
    var snapshot: ServiceSnapshot?
    var portals: [ServicePortal]?

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw ManagementTransportError.incompatible
        }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            // Go writes up to nine fractional digits, which Foundation may refuse.
            let seconds = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
            guard let date = ISO8601DateFormatter().date(from: seconds) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid timestamp.")
            }
            return date
        }
        return decoder
    }()
}

/// Rebuilds paged snapshots. A set is returned only when every page arrived in
/// order and its sequence, epoch and revision agree; anything else drops it.
struct SnapshotAssembler {
    private struct PagedSet {
        let begin: ManagementServerFrame
        var snapshot: ServiceSnapshot?
        var pages = 0
    }

    private var sets: [UUID?: PagedSet] = [:]

    mutating func feed(_ frame: ManagementServerFrame) -> ServiceSnapshot? {
        switch frame.type {
        case "snapshotBegin":
            sets[frame.callID] = PagedSet(begin: frame)
        case "snapshotPage":
            guard var set = sets.removeValue(forKey: frame.callID),
                  frame.pageIndex == set.pages, set.pages < min(set.begin.pageCount ?? 0, 64),
                  (set.pages == 0) == (frame.snapshot != nil)
            else { return nil }
            if let snapshot = frame.snapshot {
                set.snapshot = snapshot
                set.snapshot?.portals = []
            }
            set.snapshot?.portals += frame.portals ?? []
            set.pages += 1
            sets[frame.callID] = set
        case "snapshotEnd":
            guard let set = sets.removeValue(forKey: frame.callID), let snapshot = set.snapshot,
                  set.pages == set.begin.pageCount, frame.sequence == set.begin.sequence,
                  snapshot.sequence == set.begin.sequence, snapshot.epoch == set.begin.epoch,
                  snapshot.revision == set.begin.revision
            else { return nil }
            return snapshot
        default:
            break
        }
        return nil
    }
}

/// `ManagementClient` over the service's Unix socket. Blocking I/O stays on a
/// reader thread and a writer queue; everything else is on the main actor.
@MainActor
final class ManagementConnection: ManagementClient {
    var onEvent: ((ManagementEvent) -> Void)?

    private let endpoint: ManagementEndpoint?
    private let callTimeout: TimeInterval
    private let reconnectDelay: TimeInterval
    private var session: ManagementSession?
    private var isStarted = false
    private var attempts = 0
    private var reconnect: DispatchWorkItem?
    private var pending: [UUID: (Result<Data, ManagementTransportError>) -> Void] = [:]

    init(endpoint: ManagementEndpoint?, callTimeout: TimeInterval = 15, reconnectDelay: TimeInterval = 1) {
        self.endpoint = endpoint
        self.callTimeout = callTimeout
        self.reconnectDelay = reconnectDelay
    }

    func start() {
        isStarted = true
        attempts = 0
        guard session == nil else { return }
        reconnect?.cancel()
        connect()
    }

    func stop() {
        isStarted = false
        reconnect?.cancel()
        reconnect = nil
        end(.lost)
    }

    func send(_ request: PendingRequest, completion: @escaping (MutationOutcome) -> Void) {
        struct Reply: Decodable {
            var result: ManagementReceipt?
            var error: ManagementError?
            var uncertain: Bool?
        }
        call(CallFrame(request: request)) { [weak self] result in
            guard case let .success(data) = result else {
                completion(.uncertain)
                return
            }
            guard let reply = try? ManagementServerFrame.decode(Reply.self, from: data) else {
                completion(.uncertain)
                self?.end(.incompatible)
                return
            }
            if let receipt = reply.result, receipt.requestID == request.requestID.uuid {
                completion(.accepted(receipt))
            } else if let error = reply.error {
                completion(.rejected(error))
            } else {
                completion(.uncertain)
            }
        }
    }

    func requestResult(
        for request: PendingRequest,
        completion: @escaping (Result<RequestResult, ManagementCallError>) -> Void
    ) {
        struct Params: Encodable {
            let requestID: WireID
            let issuedAt: String
        }
        struct Outcome: Decodable {
            var receipt: ManagementReceipt?
            var notAccepted: Bool?
        }
        read("getRequestResult", Params(requestID: request.requestID, issuedAt: request.issuedAt)) {
            (result: Result<Outcome, ManagementCallError>) in
            completion(result.flatMap { outcome in
                if let receipt = outcome.receipt, receipt.requestID == request.requestID.uuid {
                    return .success(.receipt(receipt))
                }
                return outcome.notAccepted == true ? .success(.notAccepted) : .failure(.disconnected)
            })
        }
    }

    func discoverLocalApps(completion: @escaping (Result<[LocalAppCandidatePayload], ManagementCallError>) -> Void) {
        struct Candidates: Decodable { let candidates: [LocalAppCandidatePayload] }
        read("discoverLocalApps", NoParams()) { (result: Result<Candidates, ManagementCallError>) in
            completion(result.map(\.candidates))
        }
    }

    func diagnostics(completion: @escaping (Result<String, ManagementCallError>) -> Void) {
        struct Diagnostics: Decodable { let report: String }
        read("getDiagnostics", NoParams()) { (result: Result<Diagnostics, ManagementCallError>) in
            completion(result.map(\.report))
        }
    }

    // MARK: Calls

    private struct NoParams: Encodable {}

    private struct ReadReply<T: Decodable>: Decodable {
        var result: T?
        var error: ManagementError?
    }

    private struct CallFrame: Encodable {
        let callID = WireID()
        var request: PendingRequest?
        var method: String?
        var params: (any Encodable)?

        private enum CodingKeys: String, CodingKey { case type, callID, method, params }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("call", forKey: .type)
            try container.encode(callID, forKey: .callID)
            if let request {
                try request.encode(to: encoder)
            } else if let method, let params {
                try container.encode(method, forKey: .method)
                try params.encode(to: container.superEncoder(forKey: .params))
            }
        }
    }

    private func read<T: Decodable>(
        _ method: String,
        _ params: some Encodable,
        completion: @escaping (Result<T, ManagementCallError>) -> Void
    ) {
        call(CallFrame(method: method, params: params)) { [weak self] result in
            guard case let .success(data) = result else {
                completion(.failure(.disconnected))
                return
            }
            guard let reply = try? ManagementServerFrame.decode(ReadReply<T>.self, from: data) else {
                completion(.failure(.disconnected))
                self?.end(.incompatible)
                return
            }
            if let error = reply.error {
                completion(.failure(.service(error)))
            } else if let result = reply.result {
                completion(.success(result))
            } else {
                completion(.failure(.disconnected))
            }
        }
    }

    private func call(_ frame: CallFrame, completion: @escaping (Result<Data, ManagementTransportError>) -> Void) {
        guard let session, session.isEstablished, let payload = try? JSONEncoder().encode(frame) else {
            completion(.failure(.closed))
            return
        }
        let callID = frame.callID.uuid
        pending[callID] = completion
        session.write(payload)
        // The service answers within its own shorter deadline, so silence means
        // this connection can no longer be trusted to deliver the reply.
        DispatchQueue.main.asyncAfter(deadline: .now() + callTimeout) { [weak self, weak session] in
            guard let self, self.pending[callID] != nil, let session, session === self.session else { return }
            self.end(.lost)
        }
    }

    // MARK: Connection

    private func connect() {
        reconnect = nil
        guard let endpoint else {
            onEvent?(.disconnected(.unsafeEndpoint))
            return
        }
        let session = ManagementSession(endpoint: endpoint)
        self.session = session
        session.run { [weak self, weak session] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, session === self.session else { return }
                    self.receive(message, from: session)
                }
            }
        }
    }

    private func receive(_ message: ManagementSession.Message, from session: ManagementSession) {
        switch message {
        case .established:
            session.isEstablished = true
            onEvent?(.connected)
            subscribe()
        case let .reply(callID, data):
            pending.removeValue(forKey: callID)?(.success(data))
        case let .snapshot(callID, snapshot):
            if let callID { pending[callID] = nil }
            present(snapshot)
        case let .enrolment(event):
            onEvent?(.enrolment(event))
        case let .ended(error):
            end(error.disconnection)
        }
    }

    /// Only a snapshot shows that the service works, so only that ends the backoff.
    private func present(_ snapshot: ServiceSnapshot) {
        attempts = 0
        onEvent?(.snapshot(snapshot))
    }

    private func subscribe() {
        struct Subscribed: Decodable {}
        read("subscribe", NoParams()) { [weak self] (result: Result<Subscribed, ManagementCallError>) in
            // A service whose state could not load refuses the stream but still
            // explains itself in its only snapshot.
            guard let self, case let .failure(.service(error)) = result else { return }
            guard error.code == .unsupportedState || error.code == .persistenceUnavailable else {
                // Without the stream this connection would only look live.
                return self.end(.lost)
            }
            self.read("getSnapshot", NoParams()) { [weak self] (result: Result<ServiceSnapshot, ManagementCallError>) in
                guard let self else { return }
                switch result {
                case let .success(snapshot): self.present(snapshot)
                case .failure: self.end(.lost)
                }
            }
        }
    }

    /// Ends the session once, settling its calls before reporting the loss.
    private func end(_ reason: ManagementDisconnection) {
        guard let session else { return }
        self.session = nil
        session.close()
        let calls = pending.values
        pending = [:]
        calls.forEach { $0(.failure(.closed)) }
        onEvent?(.disconnected(reason))
        guard isStarted, self.session == nil, reconnect == nil, reason != .incompatible else { return }
        attempts += 1
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isStarted, self.session == nil else { return }
                self.connect()
            }
        }
        reconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + reconnectDelay * Double(min(attempts, 5)), execute: work)
    }
}

/// One socket. The descriptor is closed only on the writer queue, so neither
/// thread can touch a descriptor number the system has reused.
private final class ManagementSession {
    enum Message {
        case established
        case reply(UUID, Data)
        case snapshot(UUID?, ServiceSnapshot)
        case enrolment(EnrolmentEvent)
        case ended(ManagementTransportError)
    }

    /// Main actor only.
    var isEstablished = false

    private let endpoint: ManagementEndpoint
    private let writer = DispatchQueue(label: "dev.chrisbanes.portico.management.writer")
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var isClosed = false

    init(endpoint: ManagementEndpoint) {
        self.endpoint = endpoint
    }

    func run(_ deliver: @escaping (Message) -> Void) {
        let thread = Thread { [self] in
            var failure = ManagementTransportError.closed
            do {
                let descriptor = try endpoint.connect()
                guard adopt(descriptor) else { return }
                try exchangeHello(descriptor)
                deliver(.established)
                try readFrames(descriptor, deliver)
            } catch {
                failure = error as? ManagementTransportError ?? .closed
            }
            close()
            writer.async { [self] in
                lock.lock()
                defer { lock.unlock() }
                if descriptor >= 0 { Darwin.close(descriptor) }
                descriptor = -1
            }
            deliver(.ended(failure))
        }
        thread.name = "Portico management reader"
        thread.start()
    }

    func write(_ payload: Data) {
        writer.async { [self] in
            lock.lock()
            let descriptor = isClosed ? -1 : self.descriptor
            lock.unlock()
            guard descriptor >= 0 else { return }
            do {
                try ManagementFrame.write(payload, to: descriptor)
            } catch {
                close()
            }
        }
    }

    /// Unblocks both sides; the reader then releases the descriptor.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        isClosed = true
        if descriptor >= 0 { shutdown(descriptor, SHUT_RDWR) }
    }

    private func adopt(_ descriptor: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else {
            Darwin.close(descriptor)
            return false
        }
        self.descriptor = descriptor
        return true
    }

    private func exchangeHello(_ descriptor: Int32) throws {
        setReceiveTimeout(5, on: descriptor)
        try ManagementFrame.write(Data(#"{"type":"hello","version":\#(managementProtocolVersion)}"#.utf8), to: descriptor)
        let hello = try ManagementServerFrame.decode(
            ManagementServerFrame.self,
            from: try ManagementFrame.read(from: descriptor)
        )
        if hello.type == "error", let error = hello.error, error.code != .incompatibleVersion {
            throw ManagementTransportError.closed
        }
        guard hello.type == "hello", hello.version == managementProtocolVersion else {
            throw ManagementTransportError.incompatible
        }
        setReceiveTimeout(0, on: descriptor)
    }

    private func setReceiveTimeout(_ seconds: Int, on descriptor: Int32) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readFrames(_ descriptor: Int32, _ deliver: (Message) -> Void) throws {
        var assembler = SnapshotAssembler()
        while true {
            let data = try ManagementFrame.read(from: descriptor)
            let frame = try ManagementServerFrame.decode(ManagementServerFrame.self, from: data)
            switch frame.type {
            case "reply":
                guard let callID = frame.callID else { throw ManagementTransportError.incompatible }
                deliver(.reply(callID, data))
            case "snapshot":
                guard let snapshot = frame.snapshot else { throw ManagementTransportError.incompatible }
                deliver(.snapshot(nil, snapshot))
            case "snapshotBegin", "snapshotPage", "snapshotEnd":
                if let snapshot = assembler.feed(frame) {
                    deliver(.snapshot(frame.callID, snapshot))
                }
            case "enrolment":
                deliver(.enrolment(try ManagementServerFrame.decode(EnrolmentEvent.self, from: data)))
            case "error":
                throw ManagementTransportError.closed
            default:
                // A later minor addition; the contract asks clients to tolerate it.
                break
            }
        }
    }
}
