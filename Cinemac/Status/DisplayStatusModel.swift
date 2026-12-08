import AppKit
import CoreGraphics
import Observation

/// Drives the menu-bar icon. All state is main-actor; display callbacks only schedule work here.
@MainActor
@Observable
final class DisplayStatusModel {
    /// Quiet period after a configuration burst has ended (every `beginConfiguration` got its
    /// end callback) before we recompute. Short, because we no longer recompute mid-burst;
    /// it only absorbs a second burst that follows immediately. Was 300 ms after the last event.
    static let debounce: Duration = .milliseconds(100)
    /// If a `beginConfiguration` never gets its matching end callback, stop waiting after this.
    static let maxConfigurationWait: Duration = .seconds(5)
    /// Two icon changes closer than this are logged as possible flicker, to tune `debounce`.
    static let flickerWindow: Duration = .seconds(1)

    let detection: MacKindDetection
    /// Effective values (real, or simulated in Debug builds).
    private(set) var kind: MacKind
    private(set) var topology: DisplayTopology
    private(set) var symbolName: String
    private(set) var accessibilityDescription: String

    /// The last topology read from CoreGraphics, regardless of simulation.
    @ObservationIgnored private var realTopology: DisplayTopology
    @ObservationIgnored private let eventLog: DisplayEventLog
    /// Displays that sent `beginConfiguration` and have not yet sent their post-change callback.
    /// Only meaningful within one burst; never used to identify a display across reconnects.
    @ObservationIgnored private var displaysInConfiguration: Set<CGDirectDisplayID> = []
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var configurationTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var lastIconChange: ContinuousClock.Instant?
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(eventLog: DisplayEventLog) {
        self.eventLog = eventLog
        detection = MacKindDetector.detect()
        eventLog.note("MacKind = \(detection.kind.rawValue) (\(detection.source.rawValue))")

        // Read synchronously so the very first frame of the icon is already right.
        let topology = DisplayTopology.current()
        realTopology = topology
        kind = detection.kind
        self.topology = topology
        symbolName = StatusIcon.symbol(kind: detection.kind, topology: topology)
        accessibilityDescription = StatusIcon.accessibilityDescription(kind: detection.kind, topology: topology)
        eventLog.note("icon: \(symbolName) (ext \(topology.externalCount), built-in \(topology.builtInActive ? "on" : "off"))")

        eventLog.onReconfiguration { [weak self] display, flags in
            self?.handleReconfiguration(display: display, flags: flags)
        }
        // Safety nets, in case a change arrives without a CG callback we can pair up.
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRecompute()
            }
        }
        observers.append((center, token))
    }

    // MARK: - Event handling

    private func handleReconfiguration(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) {
            // A configuration started: CG state is half-updated until it ends, so drop any
            // pending recompute and wait for the end callbacks.
            displaysInConfiguration.insert(display)
            debounceTask?.cancel()
            startConfigurationTimeout()
            return
        }
        displaysInConfiguration.remove(display)
        scheduleRecompute()
    }

    /// Restarts the short debounce, unless a configuration is still in progress: then its
    /// last end callback will schedule the recompute.
    private func scheduleRecompute() {
        guard displaysInConfiguration.isEmpty else { return }
        configurationTimeoutTask?.cancel()
        configurationTimeoutTask = nil
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            self?.recompute()
        }
    }

    /// Safety valve for a `beginConfiguration` whose end callback never arrives.
    private func startConfigurationTimeout() {
        guard configurationTimeoutTask == nil else { return }
        configurationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.maxConfigurationWait)
            guard !Task.isCancelled, let self else { return }
            self.eventLog.note("status: gave up waiting for end of configuration of displays \(self.displaysInConfiguration.sorted())")
            self.displaysInConfiguration.removeAll()
            self.configurationTimeoutTask = nil
            self.recompute()
        }
    }

    private func recompute() {
        realTopology = DisplayTopology.current()
        let before = symbolName
        apply()
        guard symbolName != before else { return }
        let now = ContinuousClock.now
        if let last = lastIconChange, last.duration(to: now) < Self.flickerWindow {
            let ms = Int(last.duration(to: now) / .milliseconds(1))
            eventLog.note("icon: changed again after \(ms) ms (possible flicker; debounce \(Self.debounce))")
        }
        lastIconChange = now
    }

    /// Publishes effective kind / topology; touches `symbolName` only if the symbol changed.
    private func apply() {
        var newKind = detection.kind
        var newTopology = realTopology
        #if DEBUG
        if let simulation {
            newKind = simulation.kind
            newTopology = DisplayTopology(builtInActive: simulation.builtInActive,
                                          externalCount: simulation.externalCount, virtualCount: 0)
        }
        #endif

        let oldTopology = topology
        if newKind != kind { kind = newKind }
        if newTopology != topology { topology = newTopology }
        let description = StatusIcon.accessibilityDescription(kind: newKind, topology: newTopology)
        if description != accessibilityDescription { accessibilityDescription = description }

        let newSymbol = StatusIcon.symbol(kind: newKind, topology: newTopology)
        guard newSymbol != symbolName else { return }
        var message = "icon: \(symbolName) → \(newSymbol) (ext \(oldTopology.externalCount)→\(newTopology.externalCount)"
        if oldTopology.builtInActive != newTopology.builtInActive {
            message += ", built-in \(oldTopology.builtInActive ? "on" : "off")→\(newTopology.builtInActive ? "on" : "off")"
        }
        #if DEBUG
        if simulation != nil { message += ", simulated \(newKind.rawValue)" }
        #endif
        eventLog.note(message + ")")
        symbolName = newSymbol
    }

    /// Snapshot for the Diagnostics JSON.
    var report: StatusIconReport {
        var simulated = false
        #if DEBUG
        simulated = simulation != nil
        #endif
        return StatusIconReport(macKind: detection, topology: realTopology,
                                symbolName: symbolName, isSimulated: simulated)
    }

    // MARK: - Debug simulation

    #if DEBUG
    struct Simulation: Equatable {
        var kind: MacKind
        var externalCount: Int
        var builtInActive: Bool
    }

    /// Forces the icon state. `nil` means real hardware state.
    var simulation: Simulation? {
        didSet {
            guard simulation != oldValue else { return }
            eventLog.note(simulation.map {
                "simulate: \($0.kind.rawValue), ext \($0.externalCount), built-in \($0.builtInActive ? "on" : "off")"
            } ?? "simulate: reset to real")
            apply()
        }
    }

    /// Changes one field of the simulation, starting from the current effective state.
    func simulate(_ change: (inout Simulation) -> Void) {
        var next = simulation ?? Simulation(kind: kind, externalCount: topology.externalCount,
                                            builtInActive: topology.builtInActive)
        change(&next)
        simulation = next
    }
    #endif
}

nonisolated struct StatusIconReport: Codable, Sendable {
    var macKind: MacKindDetection
    /// Real topology, even while a Debug simulation is active.
    var topology: DisplayTopology
    var symbolName: String
    var isSimulated: Bool
}
