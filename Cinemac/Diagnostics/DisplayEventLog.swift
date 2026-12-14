import AppKit
import CoreGraphics
import Foundation

nonisolated struct DisplayEvent: Codable, Sendable, Identifiable {
    /// Monotonic sequence number within this app run.
    var id: Int
    /// Wall-clock time, Unix epoch milliseconds.
    var timestampMs: Int64
    /// Milliseconds since the event log started (monotonic, unaffected by clock changes).
    var sinceStartMs: Int64
    /// `cg` (display reconfiguration callback), `workspace` (NSWorkspace) or `distributed`.
    var source: String
    var name: String
    var displayID: UInt32?
    var rawFlags: UInt32?
    var flags: [String]?
}

/// Records display reconfiguration callbacks and sleep / wake / lock notifications.
/// Used to count how many reconfigurations actually happen, e.g. after unlock.
@MainActor
@Observable
final class DisplayEventLog {
    static let capacity = 1000

    private(set) var events: [DisplayEvent] = []
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private let startUptime = ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var reconfigurationHandlers: [Int: (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void] = [:]
    @ObservationIgnored private var nextHandlerID = 0

    /// Called on the main actor for every display reconfiguration callback, after it is recorded.
    /// Lets other models reuse this log's single `CGDisplayRegisterReconfigurationCallback`.
    /// Returns a token for `removeReconfigurationHandler(_:)`.
    @discardableResult
    func onReconfiguration(_ handler: @escaping (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void) -> Int {
        nextHandlerID += 1
        reconfigurationHandlers[nextHandlerID] = handler
        return nextHandlerID
    }

    func removeReconfigurationHandler(_ token: Int) {
        reconfigurationHandlers.removeValue(forKey: token)
    }

    fileprivate func handleReconfiguration(display: CGDirectDisplayID, rawFlags: UInt32, at time: Timestamp) {
        record(source: "cg", name: "reconfiguration", displayID: display, rawFlags: rawFlags, at: time)
        let flags = CGDisplayChangeSummaryFlags(rawValue: rawFlags)
        for (_, handler) in reconfigurationHandlers.sorted(by: { $0.key < $1.key }) {
            handler(display, flags)
        }
    }

    /// Records an app-level message, e.g. `MacKind = macBook (product-name)`.
    func note(_ message: String) {
        record(source: "app", name: message, at: Self.now())
    }

    func start() {
        guard !started else { return }
        started = true

        let info = Unmanaged.passUnretained(self).toOpaque()
        let status = CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, info)
        record(
            source: "app",
            name: status == .success
                ? "eventLogStarted"
                : "eventLogStarted (CGDisplayRegisterReconfigurationCallback failed: \(status.rawValue))",
            at: Self.now()
        )

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, source: "workspace", name: "willSleep")
        observe(workspace, NSWorkspace.didWakeNotification, source: "workspace", name: "didWake")
        observe(workspace, NSWorkspace.screensDidSleepNotification, source: "workspace", name: "screensDidSleep")
        observe(workspace, NSWorkspace.screensDidWakeNotification, source: "workspace", name: "screensDidWake")
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification, source: "workspace", name: "sessionDidResignActive")
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, source: "workspace", name: "sessionDidBecomeActive")

        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"), source: "distributed", name: "screenIsLocked")
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), source: "distributed", name: "screenIsUnlocked")

        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification,
                source: "app", name: "didChangeScreenParameters")
    }

    private func observe(_ center: NotificationCenter, _ notification: Notification.Name, source: String, name: String) {
        let token = center.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
            let time = DisplayEventLog.now()
            MainActor.assumeIsolated {
                self?.record(source: source, name: name, at: time)
            }
        }
        observers.append((center, token))
    }

    /// Wall-clock and monotonic time, captured as early as possible.
    nonisolated struct Timestamp: Sendable {
        var wallMs: Int64
        var uptime: TimeInterval
    }

    nonisolated static func now() -> Timestamp {
        Timestamp(
            wallMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
            uptime: ProcessInfo.processInfo.systemUptime
        )
    }

    func record(source: String, name: String, displayID: UInt32? = nil, rawFlags: UInt32? = nil, at time: Timestamp) {
        let event = DisplayEvent(
            id: nextID,
            timestampMs: time.wallMs,
            sinceStartMs: Int64(((time.uptime - startUptime) * 1000).rounded()),
            source: source,
            name: name,
            displayID: displayID,
            rawFlags: rawFlags,
            flags: rawFlags.map(Self.decodeFlags)
        )
        nextID += 1
        events.append(event)
        if events.count > Self.capacity {
            events.removeFirst(events.count - Self.capacity)
        }
    }

    func clear() {
        events.removeAll()
    }

    // MARK: - Pure helpers

    nonisolated static func decodeFlags(_ raw: UInt32) -> [String] {
        let known: [(CGDisplayChangeSummaryFlags, String)] = [
            (.beginConfigurationFlag, "beginConfiguration"),
            (.movedFlag, "moved"),
            (.setMainFlag, "setMain"),
            (.setModeFlag, "setMode"),
            (.addFlag, "add"),
            (.removeFlag, "remove"),
            (.enabledFlag, "enabled"),
            (.disabledFlag, "disabled"),
            (.mirrorFlag, "mirror"),
            (.unMirrorFlag, "unMirror"),
            (.desktopShapeChangedFlag, "desktopShapeChanged"),
        ]
        var names: [String] = []
        var remaining = raw
        for (flag, name) in known where raw & flag.rawValue != 0 {
            names.append(name)
            remaining &= ~flag.rawValue
        }
        if remaining != 0 {
            names.append("unknown(\(Hex.format(remaining)))")
        }
        return names
    }

    nonisolated static func format(_ event: DisplayEvent) -> String {
        let date = Date(timeIntervalSince1970: Double(event.timestampMs) / 1000)
        let time = date.formatted(
            .iso8601.year().month().day().time(includingFractionalSeconds: true)
                .timeSeparator(.colon).dateSeparator(.dash).timeZone(separator: .omitted)
        )
        var line = "\(time)  +\(String(event.sinceStartMs).leftPadded(to: 9))ms  "
            + "\(event.source.rightPadded(to: 11)) \(event.name)"
        if let id = event.displayID {
            line += "  display=\(id)"
        }
        if let flags = event.flags, let raw = event.rawFlags {
            line += "  flags=\(Hex.format(raw)) [\(flags.joined(separator: ", "))]"
        }
        return line
    }
}

/// C callback for `CGDisplayRegisterReconfigurationCallback`. WindowServer delivers it on
/// the main run loop; the fallback hop keeps us correct if that ever changes.
private nonisolated func displayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    let time = DisplayEventLog.now()
    guard let userInfo else { return }
    let log = Unmanaged<DisplayEventLog>.fromOpaque(userInfo).takeUnretainedValue()
    let raw = flags.rawValue
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            log.handleReconfiguration(display: display, rawFlags: raw, at: time)
        }
    } else {
        DispatchQueue.main.async {
            log.handleReconfiguration(display: display, rawFlags: raw, at: time)
        }
    }
}

private nonisolated extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }

    func rightPadded(to width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}
