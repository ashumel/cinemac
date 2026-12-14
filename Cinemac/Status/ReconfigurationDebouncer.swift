import CoreGraphics
import Foundation

/// Turns display reconfiguration callbacks into one call of `action` per burst: nothing while a
/// configuration is in progress (a `beginConfiguration` without its end callback), then a short
/// quiet period. A `beginConfiguration` whose end never comes is given up after `maxWait`.
/// Shared by the menu-bar icon and Settings → Displays.
@MainActor
final class ReconfigurationDebouncer {
    let debounce: Duration
    let maxWait: Duration
    private let action: () -> Void
    private let onTimeout: (Set<CGDirectDisplayID>) -> Void

    /// Displays that sent `beginConfiguration` and have not yet sent their post-change callback.
    private var displaysInConfiguration: Set<CGDirectDisplayID> = []
    private var debounceTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(debounce: Duration, maxWait: Duration,
         onTimeout: @escaping (Set<CGDirectDisplayID>) -> Void = { _ in },
         action: @escaping () -> Void) {
        self.debounce = debounce
        self.maxWait = maxWait
        self.onTimeout = onTimeout
        self.action = action
    }

    func handle(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) {
            // CG state is half-updated until the configuration ends: drop any pending run.
            displaysInConfiguration.insert(display)
            debounceTask?.cancel()
            startTimeout()
            return
        }
        displaysInConfiguration.remove(display)
        schedule()
    }

    /// Restarts the quiet period, unless a configuration is still in progress: then its last
    /// end callback schedules the run.
    func schedule() {
        guard displaysInConfiguration.isEmpty else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        debounceTask?.cancel()
        debounceTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            self?.action()
        }
    }

    func cancel() {
        debounceTask?.cancel()
        timeoutTask?.cancel()
        timeoutTask = nil
        displaysInConfiguration.removeAll()
    }

    private func startTimeout() {
        guard timeoutTask == nil else { return }
        timeoutTask = Task { [weak self, maxWait] in
            try? await Task.sleep(for: maxWait)
            guard !Task.isCancelled, let self else { return }
            self.onTimeout(self.displaysInConfiguration)
            self.displaysInConfiguration.removeAll()
            self.timeoutTask = nil
            self.action()
        }
    }
}
