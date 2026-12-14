import AppKit
import SwiftUI

@main
struct CinemacApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            StatusIconLabel(status: model.status)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}

/// App-wide state. Lives for the whole app lifetime.
@MainActor
@Observable
final class AppModel {
    enum CopyState: Equatable {
        case idle
        case collecting
        case copied
        case failed(String)
    }

    let eventLog = DisplayEventLog()
    let status: DisplayStatusModel
    let panel = DisplayPanelModel()
    let colorMode: ColorModeService
    let launchAtLogin = LaunchAtLogin()
    /// Right-click menu on the menu-bar icon. Kept for the app's lifetime.
    @ObservationIgnored private var statusItemMenu: StatusItemMenu?
    private(set) var copyState: CopyState = .idle
    private var resetTask: Task<Void, Never>?

    init() {
        eventLog.start()
        status = DisplayStatusModel(eventLog: eventLog)
        colorMode = ColorModeService(eventLog: eventLog)
        colorMode.start()
        statusItemMenu = StatusItemMenu(model: self)
        statusItemMenu?.install()
        PanelKeeper.install()
    }

    var copyMenuTitle: String {
        switch copyState {
        case .idle: String(localized: "Copy Diagnostics")
        case .collecting: String(localized: "Collecting Diagnostics…")
        case .copied: String(localized: "Copied ✓")
        case .failed(let reason): String(localized: "Copy Failed: \(reason)")
        }
    }

    func copyDiagnostics() async {
        guard copyState != .collecting else { return }
        resetTask?.cancel()
        copyState = .collecting
        do {
            let report = await DiagnosticsBuilder.build(eventLog: eventLog, status: status.report)
            let json = try DiagnosticsBuilder.encode(report)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(json, forType: .string)
            copyState = .copied
        } catch {
            copyState = .failed(String(describing: error))
        }
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.copyState = .idle
        }
    }
}

/// The left-click panel: Control Center's Display module. Cinemac's own actions live in the
/// right-click menu (`StatusItemMenu`).
private struct MenuContent: View {
    let model: AppModel

    var body: some View {
        DisplayPanel(model: model.panel) {
            ColorModePanelSection(service: model.colorMode)
        }
    }
}
