import AppKit
import IOKit
import Observation
import os
import UniformTypeIdentifiers

/// Color mode of every external display: what WindowServer offers and uses, what actually goes
/// over the cable, and whether macOS drives a monitor like a TV.
///
/// The rules, from the experiments on the AOC 27B1:
/// - A change is one `SLSConfigureDisplayOutputMode` transaction completed permanently: one link
///   retrain (one blink). WindowServer stores the choice per display and restores it itself on
///   connect, wake, unlock and reboot without an extra retrain.
/// - So Cinemac never re-applies. On those events the reconciler only reads the live link and
///   compares it with what the user chose; a mismatch is shown, not "fixed".
/// - Nothing is applied without the user: the banner or the picker starts a change, and a change
///   the user doesn't keep within 15 s goes back to the previous link.
@MainActor
@Observable
final class ColorModeService {
    /// Vendor + product + serial from the EDID. Stable across ports and EDID-derived UUID changes.
    struct DisplayKey: Hashable, Sendable, CustomStringConvertible {
        var vendor: UInt32
        var product: UInt32
        var serial: UInt32

        var description: String { String(format: "%04X-%04X-%u", vendor, product, serial) }
    }

    struct DisplayState: Identifiable, Equatable {
        var id: CGDirectDisplayID
        var key: DisplayKey
        var name: String
        var outputModes: ColorModeSystem.OutputModes?
        var live: LinkObservation
        var edid: EDIDParser.Info?
        var edidBytes: [UInt8]?
        var verdict: DisplayClassifier.Verdict
        /// What the user chose and kept, if anything.
        var desired: ColorFormat?
        var decision: ColorModeReconciler.Decision
        var bannerDismissed: Bool

        /// The RGB full-range SDR entry WindowServer offers for the current mode.
        var rgbFullLink: WindowServerLink? {
            outputModes?.links.filter { $0.format.isRGBFull && $0.format.isSDR }.max { $0.bitDepth < $1.bitDepth }
        }

        /// Something is not readable yet: the link, or the EDID the classifier needs.
        var isIncomplete: Bool { live == .noLink || edid == nil }

        var showsTVBanner: Bool {
            verdict.isLikelyMonitorMisdetectedAsTV && !bannerDismissed && rgbFullLink != nil
        }

        var mismatch: (expected: ColorFormat, actual: ColorFormat)? {
            if case .mismatch(let expected, let actual) = decision { return (expected, actual) }
            return nil
        }
    }

    /// A change waiting for Keep; `previous` comes back when time runs out.
    struct Pending: Equatable {
        var display: CGDirectDisplayID
        var key: DisplayKey
        var previous: WindowServerLink
        var chosen: WindowServerLink
        var secondsLeft: Int
        /// Live link after the change, once it has settled. nil while retraining.
        var verified: ColorFormat?
    }

    static let confirmationSeconds = 15
    /// After our own change, events are ours for this long (retrain, reconfiguration callbacks).
    static let ownChangeSettle: Duration = .seconds(4)
    /// The proxies and the port's EDID come back a little after the display does (the EDID can
    /// lag the link by over a second); retry reading them this often.
    static let linkRetries = 12
    static let linkRetryInterval: Duration = .milliseconds(500)

    private(set) var displays: [DisplayState] = []
    private(set) var pending: Pending?
    var lastError: String?

    var isAvailable: Bool { ColorModeSystem.isAvailable }

    @ObservationIgnored private let eventLog: DisplayEventLog
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var debouncer: ReconfigurationDebouncer?
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private var verifyTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var ownChangeUntil: ContinuousClock.Instant?
    @ObservationIgnored private var proxyWatcher: ProxyWatcher?
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// Last summary logged per display, so the log shows changes, not every check.
    @ObservationIgnored private var loggedSummaries: [DisplayKey: String] = [:]
    /// Last decision logged per display, so the log shows changes, not every check.
    @ObservationIgnored private var loggedDecisions: [DisplayKey: ColorModeReconciler.Decision] = [:]

    init(eventLog: DisplayEventLog, defaults: UserDefaults = .standard) {
        self.eventLog = eventLog
        self.defaults = defaults
    }

    // MARK: - Lifecycle

    func start() {
        guard debouncer == nil else { return }
        guard isAvailable else {
            note("color mode: private API missing, feature off")
            return
        }
        let debouncer = ReconfigurationDebouncer(debounce: DisplayStatusModel.debounce,
                                                 maxWait: DisplayStatusModel.maxConfigurationWait) { [weak self] in
            self?.reconcile(reason: "reconfiguration")
        }
        self.debouncer = debouncer
        eventLog.onReconfiguration { [weak debouncer] display, flags in
            debouncer?.handle(display: display, flags: flags)
        }
        // The link becomes readable when its video interface proxy is published again.
        proxyWatcher = ProxyWatcher { [weak self] in self?.reconcile(reason: "link up") }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.didWakeNotification, reason: "wake")
        observe(workspace, NSWorkspace.screensDidWakeNotification, reason: "screens wake")
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"), reason: "unlock")
        reconcile(reason: "launch")
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, reason: String) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile(reason: reason) }
        }
        observers.append((center, token))
    }

    // MARK: - Reading and reconciling

    /// Re-reads every external display and compares the live link with the user's choice.
    /// Read-only: never changes a mode. While the link is unreadable, tries again a few times.
    func reconcile(reason: String) {
        refresh()
        let waiting = displays.filter(\.isIncomplete)
        retryTask?.cancel()
        guard !waiting.isEmpty else { return }
        retryTask = Task { [weak self] in
            for _ in 0..<Self.linkRetries {
                try? await Task.sleep(for: Self.linkRetryInterval)
                guard !Task.isCancelled, let self else { return }
                self.refresh()
                if !self.displays.contains(where: \.isIncomplete) { return }
            }
        }
        _ = reason
    }

    func refresh() {
        let ownChange = ownChangeUntil.map { ContinuousClock.now < $0 } ?? false
        let ids = DisplayArrangement.activeDisplays().filter { CGDisplayIsBuiltin($0) == 0 }
        var states: [DisplayState] = []
        for id in ids {
            let key = DisplayKey(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id),
                                 serial: CGDisplaySerialNumber(id))
            let nodes = ColorModeSystem.nodes(vendor: key.vendor, product: key.product, serial: key.serial, displayID: id)
            let live = nodes.videoInterfaceEntryID.map(ColorModeSystem.liveLink(videoInterfaceEntryID:)) ?? .noLink
            let modes = ColorModeSystem.outputModes(of: id)
            let edid = nodes.edid.flatMap { try? EDIDParser.parse($0).get() }
            let liveFormat: ColorFormat? = if case .link(let format) = live { format } else { nil }
            let offersRGBFull = modes?.links.contains { $0.format.isRGBFull && $0.format.isSDR } ?? false
            let desired = desiredFormat(for: key)
            let decision = ColorModeReconciler.decide(desired: desired, observation: live, ownChangeInFlight: ownChange)
            states.append(DisplayState(
                id: id, key: key, name: DisplayConfiguration.snapshot(of: id)?.name ?? String(localized: "Display"),
                outputModes: modes, live: live, edid: edid, edidBytes: nodes.edid,
                verdict: DisplayClassifier.classify(edid: edid, link: liveFormat, offersRGBFull: offersRGBFull),
                desired: desired, decision: decision,
                bannerDismissed: defaults.bool(forKey: Self.dismissedKey(key))
            ))
            logSummary(states.last!)
            logDecision(decision, for: key)
        }
        if states != displays { displays = states }
    }

    func state(of id: CGDirectDisplayID) -> DisplayState? {
        displays.first { $0.id == id }
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Cinemac", category: "color-mode")

    /// To the Event Log and the unified log (`log stream --predicate 'category == "color-mode"'`).
    private func note(_ message: String) {
        eventLog.note(message)
        Self.logger.notice("\(message, privacy: .public)")
    }

    private func logSummary(_ state: DisplayState) {
        let signal: String = if case .link(let format) = state.live { format.title } else { "unreadable" }
        let options = state.outputModes?.links.map { link in
            (link == state.outputModes?.current ? "*" : "") + link.format.title
        }.joined(separator: ", ") ?? "none"
        let summary = "color mode: \(state.key) signal \(signal); WindowServer offers [\(options)]; "
            + "TV misdetection \(state.verdict.isLikelyMonitorMisdetectedAsTV ? "likely" : "no") "
            + "(\(state.verdict.reasons.count) signs)"
        guard loggedSummaries[state.key] != summary else { return }
        loggedSummaries[state.key] = summary
        note(summary)
    }

    private func logDecision(_ decision: ColorModeReconciler.Decision, for key: DisplayKey) {
        guard loggedDecisions[key] != decision else { return }
        loggedDecisions[key] = decision
        switch decision {
        case .nothingToCheck, .ignoredOwnChange:
            return
        case .waitingForLink:
            note("color mode: \(key) link not readable yet")
        case .matches:
            note("color mode: \(key) link matches the chosen mode, nothing to do")
        case .mismatch(let expected, let actual):
            note("color mode: \(key) link is \(actual.title), expected \(expected.title); not re-applying")
        }
    }

    // MARK: - Changing

    /// Switches `id` to `link` now; the user has 15 s to keep it.
    func select(_ link: WindowServerLink, on id: CGDirectDisplayID) {
        guard let state = state(of: id), let modes = state.outputModes, let current = modes.current else { return }
        guard link != current else { return }
        // One change at a time: another display's change must be kept or reverted first.
        if let pending, pending.display != id { return }
        // Choosing the link we would revert to ends the countdown.
        if let pending, pending.previous == link {
            revert()
            return
        }
        let previous = pending?.previous ?? current
        guard apply(link, on: id, key: state.key) else { return }
        pending = Pending(display: id, key: state.key, previous: previous, chosen: link,
                          secondsLeft: Self.confirmationSeconds, verified: nil)
        startCountdown()
        verify(id)
    }

    /// The banner's Fix: RGB full range at the deepest bit depth WindowServer offers.
    func fixTVMode(on id: CGDirectDisplayID) {
        guard let link = state(of: id)?.rgbFullLink else { return }
        select(link, on: id)
    }

    func keep() {
        countdown?.cancel()
        guard let pending else { return }
        self.pending = nil
        setDesired(pending.chosen.format, for: pending.key)
        note("color mode: \(pending.key) kept \(pending.chosen.format.title)")
        refresh()
    }

    func revert() {
        countdown?.cancel()
        verifyTask?.cancel()
        guard let pending else { return }
        self.pending = nil
        note("color mode: \(pending.key) reverting to \(pending.previous.format.title)")
        apply(pending.previous, on: pending.display, key: pending.key)
        refresh()
    }

    func dismissBanner(for key: DisplayKey) {
        defaults.set(true, forKey: Self.dismissedKey(key))
        refresh()
    }

    /// Forget the user's choice: the reconciler stops checking this display. The link stays as
    /// it is; macOS keeps using its own stored choice.
    func forgetChoice(for key: DisplayKey) {
        defaults.removeObject(forKey: Self.desiredKey(key))
        defaults.removeObject(forKey: Self.dismissedKey(key))
        refresh()
    }

    @discardableResult
    private func apply(_ link: WindowServerLink, on id: CGDirectDisplayID, key: DisplayKey) -> Bool {
        ownChangeUntil = .now + Self.ownChangeSettle
        let result = ColorModeSystem.configure(link, on: id)
        note("color mode: \(key) → \(link.format.title) [\(link.words.map(String.init).joined(separator: " "))] "
            + "permanently: \(result == .success ? "ok" : "error \(result.rawValue)")")
        guard result == .success else {
            ownChangeUntil = nil
            lastError = String(localized: "macOS didn't accept this color mode (error \(result.rawValue)).")
            refresh()
            return false
        }
        return true
    }

    private func startCountdown() {
        countdown?.cancel()
        countdown = Task { [weak self] in
            for _ in 0..<Self.confirmationSeconds {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.pending?.secondsLeft -= 1
            }
            guard !Task.isCancelled else { return }
            self?.note("color mode: not kept within \(Self.confirmationSeconds) s")
            self?.revert()
        }
    }

    /// Reads the live link until it is back after the retrain, and records what it shows.
    private func verify(_ id: CGDirectDisplayID) {
        verifyTask?.cancel()
        verifyTask = Task { [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self else { return }
                self.refresh()
                guard let state = self.state(of: id), case .link(let format) = state.live,
                      let chosen = self.pending?.chosen, self.pending?.display == id else { continue }
                if ColorModeReconciler.matches(chosen.format, format) {
                    self.pending?.verified = format
                    self.note("color mode: \(state.key) verified on the link: \(format.title)")
                    return
                }
            }
            if let self, let pending = self.pending, pending.display == id {
                self.note("color mode: \(pending.key) link doesn't show \(pending.chosen.format.title) yet")
            }
        }
    }

    // MARK: - EDID export

    /// The display's EDID with the TV flags cleared, for a hardware EDID emulator. Cinemac never
    /// loads it into macOS.
    func exportFixedEDID(for id: CGDirectDisplayID) {
        guard let state = state(of: id), let bytes = state.edidBytes, let info = state.edid else { return }
        let patched: Data
        switch EDIDPatcher.patch(Data(bytes)) {
        case .success(let data): patched = data
        case .failure(let error):
            lastError = String(localized: "Couldn't make a fixed EDID: \(String(describing: error))")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = EDIDPatcher.exportFileName(for: info)
        panel.allowedContentTypes = [.data]
        panel.message = String(localized: "An EDID with the TV flags cleared, for a hardware EDID emulator. Vendor, product and serial are unchanged.")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try patched.write(to: url)
            note("color mode: \(state.key) exported fixed EDID to \(url.lastPathComponent)")
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Stored choice (keyed by vendor + product + serial)

    private static func desiredKey(_ key: DisplayKey) -> String { "colorMode.desired.\(key)" }
    private static func dismissedKey(_ key: DisplayKey) -> String { "colorMode.bannerDismissed.\(key)" }

    private func desiredFormat(for key: DisplayKey) -> ColorFormat? {
        guard let words = defaults.array(forKey: Self.desiredKey(key)) as? [Int], words.count == 4 else { return nil }
        return WindowServerLink(words: words.map { UInt32(truncatingIfNeeded: $0) }).format
    }

    private func setDesired(_ format: ColorFormat, for key: DisplayKey) {
        guard let link = state(ofKey: key)?.outputModes?.links.first(where: { $0.format == format }) else { return }
        defaults.set(link.words.map(Int.init), forKey: Self.desiredKey(key))
    }

    private func state(ofKey key: DisplayKey) -> DisplayState? {
        displays.first { $0.key == key }
    }
}

// MARK: - Titles

extension ColorFormat {
    /// "8-bit RGB Full", "8-bit YCbCr 4:4:4 Limited", as BetterDisplay and System Information say it.
    var title: String {
        let encoding: String = switch self.encoding {
        case .rgb: "RGB"
        case .ycbcr444: "YCbCr 4:4:4"
        case .ycbcr422: "YCbCr 4:2:2"
        case .ycbcr420: "YCbCr 4:2:0"
        case .other(let raw): "encoding \(raw)"
        }
        let range: String = switch self.range {
        case .full: String(localized: "Full")
        case .limited: String(localized: "Limited")
        case .other(let raw): "range \(raw)"
        }
        let depth = bitDepth > 0 ? "\(bitDepth)-bit " : ""
        return "\(depth)\(encoding) \(range)" + (isSDR ? "" : " HDR")
    }
}

// MARK: - IOKit: video interface proxies coming up

/// Calls back whenever a `DCPAVVideoInterfaceProxy` is published: the DCP rebuilds it on every
/// link bring-up (connect, wake, display sleep), and only then is the live link readable.
@MainActor
private final class ProxyWatcher {
    nonisolated(unsafe) private let port: IONotificationPortRef?
    nonisolated(unsafe) private var iterator: io_iterator_t = IO_OBJECT_NULL
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        port = IONotificationPortCreate(kIOMainPortDefault)
        guard let port else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let result = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification,
                                                      IOServiceMatching("DCPAVVideoInterfaceProxy"),
                                                      { refcon, iterator in
                                                          ProxyWatcher.drain(iterator)
                                                          guard let refcon else { return }
                                                          let watcher = Unmanaged<ProxyWatcher>.fromOpaque(refcon).takeUnretainedValue()
                                                          MainActor.assumeIsolated { watcher.action() }
                                                      }, refcon, &iterator)
        // Arms the notification; the proxies that exist now are not news.
        if result == KERN_SUCCESS { Self.drain(iterator) }
    }

    nonisolated private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            IOObjectRelease(service)
        }
    }

    deinit {
        if iterator != IO_OBJECT_NULL { IOObjectRelease(iterator) }
        if let port { IONotificationPortDestroy(port) }
    }
}
