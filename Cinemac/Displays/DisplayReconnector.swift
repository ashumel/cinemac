import CoreGraphics
import Foundation

/// Reconnects a display in software, so WindowServer enumerates it again and reads its override
/// file: what a cable replug does, with one blink.
///
/// How: SkyLight's `SLSConfigureDisplayEnabled` (`CGSConfigureDisplayEnabled` on older
/// systems; on macOS 26 only the SLS name is exported), the private call display utilities use
/// to disconnect a display without unplugging it. Off and on go in two configuration
/// transactions, not one: a single transaction that disables and re-enables leaves nothing to
/// apply, so the display wouldn't be enumerated again. So: disable, wait until it is inactive,
/// enable, wait until it is back. The monitor loses signal once. Both transactions use
/// `.forSession`, so a crash in between can't leave the display disabled past logout.
///
/// Refused when the display is the only active one: disabling it would leave no screen.
enum DisplayReconnector {
    private typealias ConfigureEnabled = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    private static let configureEnabled: ConfigureEnabled? = {
        let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let symbol = skyLight.flatMap { dlsym($0, "SLSConfigureDisplayEnabled") }
            ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled") // RTLD_DEFAULT
        return symbol.map { unsafeBitCast($0, to: ConfigureEnabled.self) }
    }()

    static var isAvailable: Bool { configureEnabled != nil }

    enum Failure: Error, CustomStringConvertible {
        case unavailable
        case onlyDisplay
        case disable(CGError)
        case enable(CGError)
        case didNotReturn

        var description: String {
            switch self {
            case .unavailable: "SLSConfigureDisplayEnabled not found"
            case .onlyDisplay: "it is the only active display"
            case .disable(let error): "disable failed (\(error.rawValue))"
            case .enable(let error): "enable failed (\(error.rawValue))"
            case .didNotReturn: "display did not come back within 8 s"
            }
        }
    }

    /// Disables and re-enables `id`. `log` gets each step for the event log.
    static func reconnect(_ id: CGDirectDisplayID, log: (String) -> Void) async throws(Failure) {
        guard let configureEnabled else { throw .unavailable }
        guard activeDisplays().contains(where: { $0 != id }) else { throw .onlyDisplay }

        log("reconnect: disable display \(id)")
        let off = transaction { configureEnabled($0, id, false) }
        guard off == .success else { throw .disable(off) }
        await waitUntil(timeout: .seconds(3)) { !activeDisplays().contains(id) }
        // Let the monitor notice the lost signal, so it re-reads the link once, not twice.
        try? await Task.sleep(for: .milliseconds(500))

        log("reconnect: enable display \(id)")
        var on = transaction { configureEnabled($0, id, true) }
        if on != .success {
            try? await Task.sleep(for: .milliseconds(500))
            on = transaction { configureEnabled($0, id, true) }
        }
        guard on == .success else { throw .enable(on) }
        let back = await waitUntil(timeout: .seconds(8)) { activeDisplays().contains(id) }
        guard back else { throw .didNotReturn }
        log("reconnect: display \(id) is back")
    }

    private static func transaction(_ body: (CGDisplayConfigRef?) -> CGError) -> CGError {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success else { return begin }
        let result = body(config)
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return result
        }
        return CGCompleteDisplayConfiguration(config, .forSession)
    }

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    @discardableResult
    private static func waitUntil(timeout: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }
}
