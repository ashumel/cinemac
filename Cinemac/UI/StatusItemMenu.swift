import AppKit
import SwiftUI

/// Right-click (or Control-click) on the menu-bar icon: Cinemac's own actions in a standard
/// menu. A left click keeps opening the Display panel. `MenuBarExtra` has no right-click
/// hook, so the click is caught on the way to the icon's window.
@MainActor
final class StatusItemMenu {
    private let model: AppModel
    private var monitor: Any?

    init(model: AppModel) {
        self.model = model
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, let window = event.window, Self.isStatusItemWindow(window),
                  event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return event }
            // Show it after this event is swallowed, so the icon never sees the click.
            DispatchQueue.main.async { self.show(under: window) }
            return nil
        }
    }

    /// The window AppKit puts a status item's button in. Cinemac has only one status item.
    private static func isStatusItemWindow(_ window: NSWindow) -> Bool {
        NSStringFromClass(type(of: window)).contains("StatusBarWindow")
    }

    private func show(under window: NSWindow) {
        guard let content = window.contentView else { return }
        let button = Self.firstButton(in: content)
        let anchor = button ?? content
        let menu = NSHostingMenu(rootView: AppActionsMenu(model: model))
        // A menu takes the appearance of the view it pops up in, and the menu bar is drawn
        // dark over a dark wallpaper. Use the app's (the system's light/dark) appearance, like
        // the menus of other menu-bar icons.
        menu.appearance = NSApp.effectiveAppearance
        button?.highlight(true)
        // Top-left corner of the menu at the icon's bottom-left corner, like any menu-bar menu.
        let origin = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.height : 0)
        menu.popUp(positioning: nil, at: origin, in: anchor)
        button?.highlight(false)
    }

    private static func firstButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton { return button }
        for subview in view.subviews {
            if let button = firstButton(in: subview) { return button }
        }
        return nil
    }
}

/// The right-click menu's items.
private struct AppActionsMenu: View {
    let model: AppModel

    var body: some View {
        Button(model.copyMenuTitle) {
            Task { await model.copyDiagnostics() }
        }
        .disabled(model.copyState == .collecting)

        // Titles resolved here: NSHostingMenu doesn't look up LocalizedStringKey titles in
        // the app's string catalog.
        Button(String(localized: "Show Event Log")) {
            EventLogWindowPresenter.show(log: model.eventLog)
        }

        Divider()

        #if DEBUG
        DebugMenu(status: model.status)
        Divider()
        #endif

        Button(String(localized: "Settings…")) {
            SettingsWindow.show()
        }
        .keyboardShortcut(",")

        Button(String(localized: "Quit Cinemac")) {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

/// The Event Log window, opened from AppKit (the right-click menu has no SwiftUI scene to
/// call `openWindow` from). One window, reused.
@MainActor
enum EventLogWindowPresenter {
    private static var window: NSWindow?

    static func show(log: DisplayEventLog) {
        let window = window ?? make(log: log)
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private static func make(log: DisplayEventLog) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Event Log")
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: EventLogWindow(log: log))
        window.setContentSize(NSSize(width: 960, height: 520))
        window.center()
        return window
    }
}
