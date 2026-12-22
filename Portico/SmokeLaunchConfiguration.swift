import Darwin
import Foundation

#if DEBUG
/// Points a Debug app at a test service for `Scripts/smoke-test-local-app.sh`,
/// so it never registers the bundled one.
struct SmokeLaunchConfiguration: Equatable {
    enum ConfigurationError: Error, Equatable {
        case invalidConsent
        case invalidRoot
        case unsupportedVariant
    }

    static let consentEnvironmentKey = "PORTICO_SMOKE_SERVICE"
    static let rootEnvironmentKey = "PORTICO_SMOKE_ROOT"
    static let consentValue = "accepted-management-v1"

    let rootURL: URL

    var endpoint: ManagementEndpoint {
        ManagementEndpoint(base: rootURL.appendingPathComponent("run").path, variant: "portico-test")
    }

    /// Nil when no smoke was asked for. A partial or unsafe request throws,
    /// because falling back would reach the user's own service.
    static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        variant: AppVariant
    ) throws -> SmokeLaunchConfiguration? {
        guard environment[consentEnvironmentKey] != nil || environment[rootEnvironmentKey] != nil else {
            return nil
        }
        guard variant == .dev else { throw ConfigurationError.unsupportedVariant }
        guard environment[consentEnvironmentKey] == consentValue else { throw ConfigurationError.invalidConsent }
        guard let root = environment[rootEnvironmentKey],
              root.hasPrefix("/private/tmp/PorticoSmoke."),
              let resolved = realpath(root, nil)
        else { throw ConfigurationError.invalidRoot }
        defer { free(resolved) }
        guard String(cString: resolved) == root, root.split(separator: "/").count == 3 else {
            throw ConfigurationError.invalidRoot
        }
        return SmokeLaunchConfiguration(rootURL: URL(fileURLWithPath: root, isDirectory: true))
    }

    /// Records what the app saw, for the script to check.
    func recordSnapshot(_ snapshot: ServiceSnapshot) throws {
        let lines = snapshot.portals.map { "portal \($0.id.uuidString.lowercased()) \($0.name) \($0.desiredState.rawValue)\n" }
        try Data(lines.joined().utf8).write(
            to: rootURL.appendingPathComponent("smoke-snapshot-witness", isDirectory: false),
            options: .atomic
        )
    }
}
#endif
