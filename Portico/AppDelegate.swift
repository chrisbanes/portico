import AppKit
import Combine

@MainActor
final class AppWindowActivation {
    private let application: NSApplication

    init() {
        application = .shared
    }

    init(application: NSApplication) {
        self.application = application
    }

    func present(_ openWindow: () -> Void) {
        application.setActivationPolicy(.regular)
        openWindow()
        DispatchQueue.main.async { [application] in
            application.activate(ignoringOtherApps: true)
        }
    }

    func windowDidClose() {
        DispatchQueue.main.async { [application] in
            let hasVisibleApplicationWindow = application.windows.contains { window in
                window.isVisible && window.styleMask.contains(.titled) && !(window is NSPanel)
            }
            if !hasVisibleApplicationWindow {
                application.setActivationPolicy(.accessory)
            }
        }
    }
}

@MainActor
final class ManagementRouting: ObservableObject {
    enum Destination {
        case overview
        case settings
    }

    @Published private(set) var destination = Destination.overview
    @Published private(set) var requestRevision = 0
    /// Set to open the management window without a user action.
    @Published var presentsWindow = false

    func requestOverview() {
        destination = .overview
        requestRevision += 1
    }

    func requestSettings() {
        destination = .settings
        requestRevision += 1
    }

    func recordVisibleDestination(_ destination: Destination) {
        self.destination = destination
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appVariant: AppVariant
    let portalController: PortalController
    let launchAtLoginController: LaunchAtLoginController?
    let managementRouting = ManagementRouting()
    let windowActivation = AppWindowActivation()

    override init() {
        let appVariant: AppVariant
        do {
            appVariant = try AppVariant.current()
        } catch {
            fatalError("Portico app variant metadata is invalid.")
        }
        var client: ManagementClient = ManagementConnection(endpoint: .user(variant: appVariant.endpointName))
        var requestStore = PendingRequestStore.user(bundleIdentifier: appVariant.bundleIdentifier)
        var copyText: (String) -> Void = Self.copyToPasteboard
        var openURL: (URL) -> Void = Self.openWorkspaceURL
#if DEBUG
        if let test = UITestLaunchConfiguration.current {
            client = UITestManagementClient(scenario: test.scenario)
            requestStore = PendingRequestStore(directory: test.rootURL)
            copyText = { _ in }
            openURL = { _ in }
        }
#endif
        let portalController = PortalController(
            client: client,
            requestStore: requestStore,
            scheduler: MainQueueScheduler(),
            diagnosticVersions: .current(appName: appVariant.displayName),
            copyText: copyText,
            announce: { message in
                NSAccessibility.post(
                    element: NSApp as Any,
                    notification: .announcementRequested,
                    userInfo: [
                        .announcement: message,
                        .priority: NSAccessibilityPriorityLevel.medium.rawValue,
                    ]
                )
            },
            openURL: openURL
        )
        let launchAtLoginComposition: LaunchAtLoginComposition = appVariant.isLaunchAtLoginAvailable
            ? .available
            : .unavailable
        launchAtLoginController = launchAtLoginComposition.makeController(
            service: ServiceManagementLaunchAtLoginService(),
            portalController: portalController
        )
        self.appVariant = appVariant
        self.portalController = portalController
        super.init()
        portalController.onFirstSnapshot = { [managementRouting] snapshot in
            managementRouting.presentsWindow = StartupPresentation.opensManagementWindow(for: snapshot)
        }
    }

    private static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private static func openWorkspaceURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWindowDidClose),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        portalController.connect()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        launchAtLoginController?.refreshStatusAfterApplicationActivation()
    }

    @objc private func applicationWindowDidClose(_ notification: Notification) {
        windowActivation.windowDidClose()
    }
}
