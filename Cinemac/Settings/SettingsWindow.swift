import AppKit
import SwiftUI

/// Opens the Settings scene from anywhere, including the AppKit right-click menu, and keeps
/// Cinemac a regular app (Dock, ⌘Tab, main menu) while the Settings window is open.
///
/// Cinemac is an agent app (`LSUIElement`) and is never active on its own, so opening the
/// window without activating first puts it behind the frontmost app. SwiftUI's
/// `openSettings` action only exists in a scene's environment, so the menu-bar label (alive
/// for the app's whole life) hands it over at launch.
@MainActor
enum SettingsWindow {
    private static var openSettings: OpenSettingsAction?
    private static var closeObserver: NSObjectProtocol?

    /// Called by a view that lives in a scene, as soon as it appears.
    static func register(_ action: OpenSettingsAction) {
        openSettings = action
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            // Delivered on the main queue; `object` is the closing window. Only its
            // (Sendable) object identity crosses into the main actor.
            guard let object = note.object as AnyObject? else { return }
            let closing = ObjectIdentifier(object)
            MainActor.assumeIsolated { windowWillClose(closing) }
        }
    }

    /// Activates Cinemac and opens the Settings window, or brings the open one to the front.
    static func show() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
        if let window = settingsWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
        } else {
            openSettings?()
        }
        // macOS 14+ activation is cooperative: the system can turn the request down (the
        // click came too late, another app holds on to focus). Then at least put the window
        // on top; it becomes key as soon as the user clicks it.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard !NSApp.isActive, let window = settingsWindow else { return }
                window.orderFrontRegardless()
            }
        }
    }

    /// The Settings window can also open without `show()` (⌘, in the main menu): keep the
    /// policy in step with it.
    static func didAppear() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// The window of the `Settings` scene, if SwiftUI has made it.
    private static var settingsWindow: NSWindow? {
        NSApp.windows.first { isSettings($0.identifier?.rawValue) }
    }

    /// SwiftUI names the Settings scene's window `com_apple_SwiftUI_Settings_window`.
    private static func isSettings(_ identifier: String?) -> Bool {
        identifier?.contains("Settings") == true
    }

    private static func windowWillClose(_ closing: ObjectIdentifier) {
        guard let window = settingsWindow, ObjectIdentifier(window) == closing else { return }
        // Back to a menu-bar-only app: no Dock icon, no ⌘Tab entry, no main menu.
        NSApp.setActivationPolicy(.accessory)
    }
}

/// Hands the scene's `openSettings` action to `SettingsWindow`. Attach to a view that is on
/// screen from launch (the menu-bar label).
struct RegistersSettingsOpener: ViewModifier {
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear { SettingsWindow.register(openSettings) }
    }
}
