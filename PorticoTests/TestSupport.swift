import Foundation
@testable import PorticoApplication

@MainActor
final class FakePorticoScheduler: PorticoScheduling {
    private struct Entry {
        let delay: TimeInterval
        let task: FakeScheduledTask
        let action: () -> Void
    }

    private var entries: [Entry] = []
    private(set) var recordedDelays: [TimeInterval] = []
    var pendingDelays: [TimeInterval] {
        entries.filter { !$0.task.isCancelled }.map(\.delay)
    }

    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> ScheduledTask {
        let task = FakeScheduledTask()
        recordedDelays.append(delay)
        entries.append(Entry(delay: delay, task: task, action: action))
        return task
    }

    func runNext() {
        while !entries.isEmpty {
            let entry = entries.removeFirst()
            guard !entry.task.isCancelled else { continue }
            entry.action()
            return
        }
    }

    func run(delay: TimeInterval) {
        guard let index = entries.firstIndex(where: { $0.delay == delay && !$0.task.isCancelled }) else {
            return
        }
        let entry = entries.remove(at: index)
        entry.action()
    }
}

final class FakeScheduledTask: ScheduledTask {
    private(set) var isCancelled = false
    func cancel() { isCancelled = true }
}

/// A scripted service. Calls wait until the test answers them.
@MainActor
final class FakeManagementClient: ManagementClient {
    var onEvent: ((ManagementEvent) -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var sent: [PendingRequest] = []
    private(set) var asked: [PendingRequest] = []
    private var mutationReplies: [(MutationOutcome) -> Void] = []
    private var resultReplies: [(Result<RequestResult, ManagementCallError>) -> Void] = []
    private(set) var discoveries: [(Result<[LocalAppCandidatePayload], ManagementCallError>) -> Void] = []
    private(set) var diagnosticsReplies: [(Result<String, ManagementCallError>) -> Void] = []
    var onSend: ((PendingRequest) -> Void)?

    var mutations: [ManagementMutation] { sent.map(\.mutation) }

    func start() { startCount += 1 }
    func stop() { stopCount += 1 }

    func send(_ request: PendingRequest, completion: @escaping (MutationOutcome) -> Void) {
        sent.append(request)
        mutationReplies.append(completion)
        onSend?(request)
    }

    func requestResult(
        for request: PendingRequest,
        completion: @escaping (Result<RequestResult, ManagementCallError>) -> Void
    ) {
        asked.append(request)
        resultReplies.append(completion)
    }

    func discoverLocalApps(completion: @escaping (Result<[LocalAppCandidatePayload], ManagementCallError>) -> Void) {
        discoveries.append(completion)
    }

    func diagnostics(completion: @escaping (Result<String, ManagementCallError>) -> Void) {
        diagnosticsReplies.append(completion)
    }

    func connect(_ snapshot: ServiceSnapshot) {
        onEvent?(.connected)
        onEvent?(.snapshot(snapshot))
    }

    /// Like the real client: unanswered calls settle before the loss is reported.
    func drop(_ reason: ManagementDisconnection = .lost) {
        let (mutations, results) = (mutationReplies, resultReplies)
        (mutationReplies, resultReplies) = ([], [])
        mutations.forEach { $0(.uncertain) }
        results.forEach { $0(.failure(.disconnected)) }
        onEvent?(.disconnected(reason))
    }

    func reply(_ outcome: MutationOutcome) { mutationReplies.removeFirst()(outcome) }

    func accept(revision: UInt64, portalID: UUID? = nil, outcome: ManagementReceipt.Outcome = .accepted) {
        reply(.accepted(receipt(revision: revision, portalID: portalID, outcome: outcome)))
    }

    func receipt(
        revision: UInt64,
        portalID: UUID? = nil,
        outcome: ManagementReceipt.Outcome = .accepted
    ) -> ManagementReceipt {
        ManagementReceipt(
            requestID: (sent.last ?? asked.last)!.requestID.uuid,
            acceptedRevision: revision,
            portalID: portalID,
            outcome: outcome
        )
    }

    func answer(_ result: Result<RequestResult, ManagementCallError>) { resultReplies.removeFirst()(result) }
}

final class FakePendingRequestStore: PendingRequestStoring {
    var requests: [PendingRequest]
    var hasUnreadableRequests = false
    var failsToSave = false

    init(_ requests: [PendingRequest] = []) { self.requests = requests }

    func load() -> [PendingRequest] { requests }

    func save(_ requests: [PendingRequest]) throws {
        if failsToSave { throw CocoaError(.fileWriteOutOfSpace) }
        self.requests = requests
    }

    func acknowledgeUnreadableRequests() { hasUnreadableRequests = false }
}

@MainActor
func makePortalController(
    _ client: FakeManagementClient,
    store: FakePendingRequestStore = FakePendingRequestStore(),
    scheduler: FakePorticoScheduler? = nil,
    copyText: @escaping (String) -> Void = { _ in },
    announce: @escaping (String) -> Void = { _ in },
    openURL: @escaping (URL) -> Void = { _ in }
) -> PortalController {
    PortalController(
        client: client,
        requestStore: store,
        scheduler: scheduler ?? FakePorticoScheduler(),
        copyText: copyText,
        announce: announce,
        openURL: openURL
    )
}
