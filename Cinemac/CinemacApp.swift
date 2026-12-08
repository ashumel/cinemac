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

        Window("Event Log", id: EventLogWindow.windowID) {
            EventLogWindow(log: model.eventLog)
        }
        .defaultSize(width: 960, height: 520)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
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
    private(set) var copyState: CopyState = .idle
    private var resetTask: Task<Void, Never>?

    init() {
        eventLog.start()
        status = DisplayStatusModel(eventLog: eventLog)
    }

    var copyMenuTitle: String {
        switch copyState {
        case .idle: "Copy Diagnostics"
        case .collecting: "Collecting Diagnostics…"
        case .copied: "Copied ✓"
        case .failed(let reason): "Copy Failed: \(reason)"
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

private struct MenuContent: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.copyMenuTitle) {
            Task { await model.copyDiagnostics() }
        }
        .disabled(model.copyState == .collecting)

        Button("Show Event Log") {
            openWindow(id: EventLogWindow.windowID)
            NSApp.activate()
        }

        #if DEBUG
        Divider()
        DebugMenu(status: model.status)
        #endif

        Divider()

        Button("Quit Cinemac") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
