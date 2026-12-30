import Foundation

enum DiagnosticEvent: Equatable {
    case service(ServiceStatus)
    case portal(
        name: String,
        desired: PortalDesiredState,
        tailscale: PortalTailscaleState?,
        publicAccess: PortalPublicAccess,
        publicAccessStatus: PortalPublicAccessStatus?,
        reachability: LocalAppReachabilityState,
        stale: Bool
    )
}

struct DiagnosticEntry: Equatable {
    let timestamp: Date
    let event: DiagnosticEvent
}

final class DiagnosticHistory {
    private(set) var entries: [DiagnosticEntry] = []
    var onChange: (([DiagnosticEntry]) -> Void)?

    private let dateProvider: () -> Date
    private var lastPortalEvents: [String: DiagnosticEvent] = [:]

    init(dateProvider: @escaping () -> Date = Date.init) {
        self.dateProvider = dateProvider
    }

    func record(_ event: DiagnosticEvent) {
        if case let .portal(name, _, _, _, _, _, _) = event {
            guard lastPortalEvents[name] != event else { return }
            lastPortalEvents[name] = event
        }
        entries.append(DiagnosticEntry(timestamp: dateProvider(), event: event))
        if entries.count > 200 {
            entries.removeFirst(entries.count - 200)
        }
        onChange?(entries)
    }
}

struct DiagnosticVersions: Equatable {
    let appName: String
    let porticoShort: String?
    let porticoBuild: String?
    let managementProtocol: Int

    init(
        appName: String = "Portico",
        porticoShort: String?,
        porticoBuild: String?,
        managementProtocol: Int = managementProtocolVersion
    ) {
        self.appName = appName
        self.porticoShort = porticoShort
        self.porticoBuild = porticoBuild
        self.managementProtocol = managementProtocol
    }

    static func current(appName: String = "Portico") -> DiagnosticVersions {
        DiagnosticVersions(
            appName: appName,
            porticoShort: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            porticoBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }
}

enum DiagnosticReportRenderer {
    /// The app's own facts, then the service's report as it sent it. Without a
    /// report only the local part is shown.
    static func render(
        versions: DiagnosticVersions,
        status: ServiceStatus,
        serviceReport: String?,
        history: [DiagnosticEntry]
    ) -> String {
        var lines: [String] = []
        if let short = versions.porticoShort {
            let build = versions.porticoBuild.map { " (\($0))" } ?? ""
            lines.append("\(versions.appName) \(short)\(build)")
        }
        lines.append("Management protocol \(versions.managementProtocol)")
        lines.append("Service: \(status.title)")
        lines.append("")
        lines.append("Service report")
        lines.append(serviceReport ?? "Unavailable")
        lines.append("")
        lines.append("History")
        let formatter = ISO8601DateFormatter()
        for entry in history {
            lines.append("- \(formatter.string(from: entry.timestamp)) \(describe(entry.event))")
        }
        return lines.joined(separator: "\n")
    }

    private static func describe(_ event: DiagnosticEvent) -> String {
        switch event {
        case let .service(status):
            return "Service: \(status.title)"
        case let .portal(name, desired, tailscale, publicAccess, publicAccessStatus, reachability, stale):
            return "Portal \(name): desired \(desired.rawValue), Tailscale \(tailscale?.rawValue ?? "unknown"), Public Access \(publicAccess.rawValue) (\(publicAccessStatus?.rawValue ?? "unknown")), reachability \(reachability.rawValue), facts \(stale ? "stale" : "current")"
        }
    }
}
