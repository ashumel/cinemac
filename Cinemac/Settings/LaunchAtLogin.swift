import AppKit
import Observation
import ServiceManagement

/// "Launch at login", backed by `SMAppService.mainApp`. The status is always read from the
/// system, never stored by us: the user can change it in System Settings → General → Login
/// Items at any time.
@MainActor
@Observable
final class LaunchAtLogin {
    private(set) var status: SMAppService.Status
    /// The last register/unregister failure, shown under the toggle.
    private(set) var errorMessage: String?

    @ObservationIgnored private var activationObserver: NSObjectProtocol?

    init() {
        status = SMAppService.mainApp.status
        // Coming back from System Settings activates Cinemac again: pick up changes made there.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// On, or on but waiting for the user's approval in Login Items.
    var isEnabled: Bool {
        get { status == .enabled || status == .requiresApproval }
        set { setEnabled(newValue) }
    }

    var requiresApproval: Bool { status == .requiresApproval }

    func refresh() {
        let current = SMAppService.mainApp.status
        if current != status { status = current }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }
}
