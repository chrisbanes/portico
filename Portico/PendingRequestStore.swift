import Darwin
import Foundation

protocol PendingRequestStoring: AnyObject {
    /// True while a file that could not be read is still unacknowledged, so a
    /// request of unknown outcome may exist.
    var hasUnreadableRequests: Bool { get }

    func load() -> [PendingRequest]
    func save(_ requests: [PendingRequest]) throws
    func acknowledgeUnreadableRequests()
}

/// The mutations whose outcome this app does not know yet. It lives apart from
/// the service's state root, which only the service may touch.
final class PendingRequestStore: PendingRequestStoring {
    private struct File: Codable {
        static let currentVersion = 1
        var version = File.currentVersion
        var requests: [PendingRequest]
    }

    private static let unreadablePrefix = "unreadable-"

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("pending-requests.json") }
    /// Set when an unreadable file could not be moved, so saving would destroy it.
    private var isBlocked = false

    init(directory: URL) {
        self.directory = directory
    }

    static func user(bundleIdentifier: String) -> PendingRequestStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return PendingRequestStore(directory: support.appendingPathComponent(bundleIdentifier, isDirectory: true))
    }

    var hasUnreadableRequests: Bool { isBlocked || !unreadableFiles().isEmpty }

    func load() -> [PendingRequest] {
        isBlocked = false
        do {
            let contents = try JSONDecoder().decode(File.self, from: Data(contentsOf: file))
            guard contents.version == File.currentVersion else { throw CocoaError(.fileReadCorruptFile) }
            return contents.requests
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            let preserved = directory.appendingPathComponent("\(Self.unreadablePrefix)\(UUID().uuidString).json")
            isBlocked = rename(file.path, preserved.path) != 0
            return []
        }
    }

    func save(_ requests: [PendingRequest]) throws {
        guard !isBlocked else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Self.posixError() }
        defer { close(folder) }
        guard fchmod(folder, 0o700) == 0 else { throw Self.posixError() }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(File(requests: requests))
        let temporary = directory.appendingPathComponent(".pending-requests-\(UUID().uuidString)").path
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.posixError() }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            defer { close(descriptor) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            unlink(temporary)
            throw error
        }
        guard rename(temporary, file.path) == 0 else {
            let error = Self.posixError()
            unlink(temporary)
            throw error
        }
        guard fsync(folder) == 0 else { throw Self.posixError() }
    }

    func acknowledgeUnreadableRequests() {
        for url in unreadableFiles() {
            let name = "acknowledged-" + url.lastPathComponent.dropFirst(Self.unreadablePrefix.count)
            rename(url.path, directory.appendingPathComponent(name).path)
        }
        if isBlocked { _ = load() }
    }

    private func unreadableFiles() -> [URL] {
        let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (contents ?? []).filter { $0.lastPathComponent.hasPrefix(Self.unreadablePrefix) }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
