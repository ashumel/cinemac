import AppKit
import CoreGraphics
import Foundation
import IOKit

enum Log {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func event(_ source: String, _ message: String) {
        print("\(formatter.string(from: Date()))  \(source.padding(toLength: 9, withPad: " ", startingAt: 0)) \(message)")
        fflush(stdout)
    }
}

/// `watch`: logs connect/disconnect, sleep/wake, lock/unlock, CG reconfiguration, AV proxy
/// creation/termination (with registry entry IDs) and every change of the live link, so blinks
/// can be counted. Read-only: it never changes a mode, a link or an EDID.
final class Watcher {
    private var interfaces: [UInt64: CFTypeRef] = [:]
    private var lastLink: [String: String] = [:]          // key: vendor/product/serial
    private var lastOutput: [String: String] = [:]
    private var records: [DisplayRecord] = []
    private var needsRefresh = true
    private var notifyPort: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var counters: [String: Int] = [:]
    private let start = Date()

    func run(interval: TimeInterval) -> Never {
        Log.event("watch", "started; Ctrl-C prints a summary. Polling the live link every \(interval) s")
        observeWorkspace()
        observeReconfiguration()
        observeRegistry()
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [unowned self] _ in self.poll() }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [unowned self] _ in self.needsRefresh = true }
        installSignalHandler()
        poll()
        RunLoop.main.run()
        exit(0)
    }

    private func count(_ key: String) { counters[key, default: 0] += 1 }

    // MARK: Sources

    private func observeWorkspace() {
        let ws = NSWorkspace.shared.notificationCenter
        let names: [(Notification.Name, String)] = [
            (NSWorkspace.willSleepNotification, "system will sleep"),
            (NSWorkspace.didWakeNotification, "system did wake"),
            (NSWorkspace.screensDidSleepNotification, "screens did sleep"),
            (NSWorkspace.screensDidWakeNotification, "screens did wake"),
            (NSWorkspace.sessionDidResignActiveNotification, "session resigned active"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session became active"),
        ]
        for (name, text) in names {
            ws.addObserver(forName: name, object: nil, queue: .main) { [unowned self] _ in
                Log.event("power", text); self.count(text); self.needsRefresh = true
            }
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, text) in [("com.apple.screenIsLocked", "screen locked"), ("com.apple.screenIsUnlocked", "screen unlocked")] {
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [unowned self] _ in
                Log.event("session", text); self.count(text)
            }
        }
    }

    private func observeReconfiguration() {
        CGDisplayRegisterReconfigurationCallback({ display, flags, context in
            let watcher = Unmanaged<Watcher>.fromOpaque(context!).takeUnretainedValue()
            watcher.reconfigured(display, flags)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func reconfigured(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags) {
        let names: [(CGDisplayChangeSummaryFlags, String)] = [
            (.beginConfigurationFlag, "begin"), (.movedFlag, "moved"), (.setMainFlag, "setMain"),
            (.setModeFlag, "setMode"), (.addFlag, "add"), (.removeFlag, "remove"), (.enabledFlag, "enabled"),
            (.disabledFlag, "disabled"), (.mirrorFlag, "mirror"), (.unMirrorFlag, "unmirror"),
            (.desktopShapeChangedFlag, "desktopShape"),
        ]
        let text = names.filter { flags.contains($0.0) }.map(\.1).joined(separator: ",")
        Log.event("cg", "display \(display) [\(text)] raw \(hex(flags.rawValue, 8))")
        if flags.contains(.addFlag) { count("cg add") }
        if flags.contains(.removeFlag) { count("cg remove") }
        if flags.contains(.setModeFlag) && !flags.contains(.beginConfigurationFlag) { count("cg setMode") }
        needsRefresh = true
    }

    private func observeRegistry() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let appeared: IOServiceMatchingCallback = { context, iterator in
            Unmanaged<Watcher>.fromOpaque(context!).takeUnretainedValue().drain(iterator, verb: "appeared")
        }
        let terminated: IOServiceMatchingCallback = { context, iterator in
            Unmanaged<Watcher>.fromOpaque(context!).takeUnretainedValue().drain(iterator, verb: "terminated")
        }
        for className in [Registry.avServiceClass, Registry.videoInterfaceClass, Registry.framebufferClass] {
            for (type, callback) in [(kIOFirstMatchNotification, appeared), (kIOTerminatedNotification, terminated)] {
                var iterator: io_iterator_t = IO_OBJECT_NULL
                let result = IOServiceAddMatchingNotification(port, type, IOServiceMatching(className), callback, context, &iterator)
                guard result == KERN_SUCCESS else { continue }
                iterators.append(iterator)
                drain(iterator, verb: nil) // arm the notification; `info` lists what exists
            }
        }
    }

    private func drain(_ iterator: io_iterator_t, verb: String?) {
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            guard let verb else { continue }
            let node = Registry.node(for: service)
            Log.event("ioreg", "\(node.className) \(hex(node.entryID)) \(verb) under '\(node.parentName)' Location \(node.location ?? "-")")
            count("\(node.className) \(verb)")
            needsRefresh = true
        }
    }

    // MARK: Polling

    private func poll() {
        if needsRefresh {
            records = Registry.records().filter { !$0.isBuiltin }
            needsRefresh = false
            let live = Set(records.compactMap { $0.videoInterface?.entryID })
            interfaces = interfaces.filter { live.contains($0.key) }
        }
        var seen = Set<String>()
        for record in records {
            let key = "\(hex(record.vendor, 4))/\(hex(record.product, 4))/\(record.serial)"
            seen.insert(key)
            var state: String
            if let vi = record.videoInterface {
                do {
                    if interfaces[vi.entryID] == nil { interfaces[vi.entryID] = try AVLink.videoInterface(entryID: vi.entryID) }
                    state = try AVLink.linkData(interfaces[vi.entryID]!).summary
                } catch {
                    interfaces[vi.entryID] = nil
                    state = "error: \(error)"
                }
            } else {
                state = "no video interface"
            }
            if lastLink[key] != state {
                let was = lastLink[key]
                Log.event("link", "\(key) \(state)" + (was.map { "   (was: \($0))" } ?? "") + "  [UUID \(record.uuid), display \(record.displayID)]")
                if was != nil { count(state.hasPrefix("no link") || state.hasPrefix("error") ? "link down" : "link change") }
                lastLink[key] = state
            }
            let output = outputState(record)
            if lastOutput[key] != output {
                Log.event("ws", "\(key) \(output)")
                lastOutput[key] = output
            }
        }
        for key in lastLink.keys where !seen.contains(key) {
            Log.event("link", "\(key) display gone")
            lastLink[key] = nil
            lastOutput[key] = nil
            count("display gone")
        }
    }

    private func outputState(_ record: DisplayRecord) -> String {
        let id = record.displayID
        guard let number = OutputModes.currentModeNumber(of: id),
              let mode = OutputModes.modes(of: id).first(where: { $0.number == number }) else { return "mode unknown" }
        guard let (links, current) = try? OutputModes.linkDescriptions(of: id, modeIndex: mode.index) else {
            return "mode #\(number), link descriptions unavailable"
        }
        let link = links.indices.contains(Int(current)) ? links[Int(current)].description : "index \(current)"
        return "mode #\(number) \(mode.width)x\(mode.height)@\(mode.refreshRate), WindowServer link: \(link)"
    }

    private func installSignalHandler() {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        source.setEventHandler { [unowned self] in
            print("\n=== summary after \(Int(Date().timeIntervalSince(self.start))) s")
            for key in self.counters.keys.sorted() { print("  \(key): \(self.counters[key]!)") }
            print("  (\"link down\" + \"link change\" approximate the number of retrains/blinks)")
            exit(0)
        }
        source.resume()
        signalSource = source
    }

    private var signalSource: DispatchSourceSignal?
}
