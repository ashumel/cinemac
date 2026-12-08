import AppKit
import ObjectiveC

/// Keeps the Display panel open through a Dark Mode switch.
///
/// The system's appearance crossfade covers every screen with snapshot windows owned by
/// AquaAppearanceHelper, above all window levels, for about half a second. A click made then
/// (the second click of a double click on the Dark Mode button, say) lands on a snapshot and
/// counts as a click outside the panel. AppKit's and SwiftUI's outside-click monitors then
/// cancel the status item's expanded-interface session, which closes the panel. Control
/// Center's panel stays open, so while a snapshot is up the cancel is ignored, and the panel
/// gets key focus back once the snapshot is gone.
@MainActor
enum PanelKeeper {
    private static var installed = false
    private static var refocus: Task<Void, Never>?

    /// Wraps the session's `cancel` and `_cancelForReason:` (AppKit private API). Does nothing
    /// if this macOS doesn't have them.
    static func install() {
        guard !installed, let session = NSClassFromString("NSStatusItemExpandedInterfaceSession") else { return }
        installed = true

        typealias Cancel = @convention(c) (AnyObject, Selector) -> Void
        let cancel = NSSelectorFromString("cancel")
        if let method = class_getInstanceMethod(session, cancel) {
            let original = unsafeBitCast(method_getImplementation(method), to: Cancel.self)
            let replacement: @convention(block) (AnyObject) -> Void = { object in
                if shouldKeepOpen() { return }
                original(object, cancel)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }

        typealias CancelForReason = @convention(c) (AnyObject, Selector, UnsafePointer<CChar>?) -> Void
        let cancelForReason = NSSelectorFromString("_cancelForReason:")
        if let method = class_getInstanceMethod(session, cancelForReason) {
            let original = unsafeBitCast(method_getImplementation(method), to: CancelForReason.self)
            let replacement: @convention(block) (AnyObject, UnsafePointer<CChar>?) -> Void = { object, reason in
                if shouldKeepOpen() { return }
                original(object, cancelForReason, reason)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }

    /// True while the crossfade is on screen; then also arranges for the panel to take key
    /// focus back afterwards, since the click gave it to the snapshot.
    private nonisolated static func shouldKeepOpen() -> Bool {
        guard appearanceTransitionIsOnScreen() else { return false }
        DispatchQueue.main.async { MainActor.assumeIsolated { refocusAfterTransition() } }
        return true
    }

    private static func refocusAfterTransition() {
        guard refocus == nil else { return }
        refocus = Task {
            defer { refocus = nil }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(50))
                if !appearanceTransitionIsOnScreen() { break }
            }
            NSApp.windows.first { isPanel($0) && $0.isVisible && !$0.isKeyWindow }?.makeKey()
        }
    }

    private static func isPanel(_ window: NSWindow) -> Bool {
        NSStringFromClass(type(of: window)).contains("MenuBarExtraWindow")
    }

    /// Whether the crossfade's snapshot windows are up. Window owners are readable without
    /// screen-recording access.
    private nonisolated static func appearanceTransitionIsOnScreen() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        return windows.contains { $0[kCGWindowOwnerName as String] as? String == "AquaAppearanceHelper" }
    }
}
