import CoreGraphics
import Foundation

enum Commands {
    // MARK: info

    static func info(selector: String?, allModes: Bool) throws {
        if !PrivateAPI.missingSymbols.isEmpty {
            print("WARNING: missing private symbols: \(PrivateAPI.missingSymbols.joined(separator: ", "))")
        }
        let records = selector == nil ? Registry.records() : [try Registry.record(selector: selector)]
        let prefs = WindowServerPrefs.entries()
        for record in records {
            print("=== \(record.label)")
            print("UUID:            \(record.uuid)")
            print("EDID UUID (fb):  \(record.edidUUID ?? "-")")
            print("framebuffer:     \(record.framebufferEntryID.map { hex($0) } ?? "not found") under \(record.providerName ?? "-")")
            print("AV service:      \(node(record.avService))")
            print("video interface: \(node(record.videoInterface))")

            if !record.isBuiltin, let av = record.avService {
                print("\n-- EDID (IOAVServiceCopyEDID)")
                do {
                    let edid = try AVLink.copyEDID(AVLink.avService(entryID: av.entryID))
                    print(EDIDDump.describe(edid))
                    print(EDIDDump.hexDump(edid))
                } catch { print("  \(error)") }
            }

            print("\n-- live link (IOAVVideoInterfaceGetLinkData)")
            if let vi = record.videoInterface {
                do {
                    let link = try AVLink.linkData(entryID: vi.entryID)
                    print("  decoded: \(link.summary)")
                    print("  IOKit:   \(link.appleSummary ?? "-")")
                } catch { print("  \(error)") }
            } else {
                print("  no video interface found")
            }

            printModes(record, allModes: allModes)

            print("\n-- WindowServer LinkDescription entries")
            let mine = prefs.entries.filter { $0.uuid.caseInsensitiveCompare(record.uuid) == .orderedSame }
            if mine.isEmpty { print("  none for this UUID") }
            for entry in mine { print("  \(entry.file) \(entry.keyPath): \(WindowServerPrefs.format(entry.link))") }
            print("")
        }
        let others = prefs.entries.filter { entry in !records.contains { $0.uuid.caseInsensitiveCompare(entry.uuid) == .orderedSame } }
        if !others.isEmpty {
            print("=== LinkDescription entries for UUIDs not online now")
            for entry in others { print("  \(entry.uuid) \(entry.file) \(entry.keyPath): \(WindowServerPrefs.format(entry.link))") }
        }
        for error in prefs.errors { print("note: \(error)") }
    }

    private static func node(_ node: RegistryNode?) -> String {
        guard let node else { return "not found" }
        return "\(node.className) \(hex(node.entryID)) under \(node.parentName), Location \(node.location ?? "-")"
    }

    private static func printModes(_ record: DisplayRecord, allModes: Bool) {
        let id = record.displayID
        let modes = OutputModes.modes(of: id)
        let current = OutputModes.currentModeNumber(of: id)
        print("\n-- display modes (SLS): \(modes.count), current mode number \(current.map(String.init) ?? "?")")
        let mismatched = modes.filter { $0.number != $0.index }
        if !mismatched.isEmpty {
            print("  NOTE: \(mismatched.count) modes have number != index; output-mode calls take the INDEX")
        }
        for mode in modes where allModes || mode.number == current {
            let marker = mode.number == current ? "*" : " "
            print(" \(marker) #\(mode.number) (index \(mode.index)) \(mode.width)x\(mode.height) @\(mode.refreshRate) "
                  + "density \(mode.density) flags \(hex(mode.flags, 8))")
            do {
                let (links, currentIndex) = try OutputModes.linkDescriptions(of: id, modeIndex: mode.index)
                let count = OutputModes.outputModeCount(of: id, modeIndex: mode.index)
                print("     output modes: \(count.map(String.init) ?? "?"), current output-mode index \(currentIndex)")
                for (i, link) in links.enumerated() {
                    print("     [\(i)] \(link)\(Int32(i) == currentIndex && mode.number == current ? "  <- current" : "")")
                }
            } catch { print("     \(error)") }
        }
    }

    // MARK: set-link

    static func setLink(selector: String?, choice: String) throws {
        let record = try Registry.record(selector: selector)
        let id = record.displayID
        guard let number = OutputModes.currentModeNumber(of: id),
              let mode = OutputModes.modes(of: id).first(where: { $0.number == number }) else {
            throw ProbeError("cannot find the current display mode")
        }
        let (links, currentIndex) = try OutputModes.linkDescriptions(of: id, modeIndex: mode.index)
        guard !links.isEmpty else { throw ProbeError("the current mode offers no link descriptions") }
        let previous = links.indices.contains(Int(currentIndex)) ? links[Int(currentIndex)] : nil

        let target: LinkDescription
        if choice == "rgb-full" {
            let candidates = links.filter(\.isRGBFullSDR)
            guard let best = candidates.first(where: { $0.bitDepth == previous?.bitDepth }) ?? candidates.max(by: { $0.bitDepth < $1.bitDepth })
            else { throw ProbeError("the current mode offers no RGB full-range SDR link") }
            target = best
        } else if let index = Int(choice), links.indices.contains(index) {
            target = links[index]
        } else {
            throw ProbeError("choice must be an index 0..<\(links.count) or 'rgb-full'")
        }

        print("\(record.label), mode #\(number)")
        print("current link description: \(previous.map(String.init(describing:)) ?? "unknown (index \(currentIndex))")")
        print("target link description:  \(target)")
        if target == previous { print("already current; nothing to do"); return }
        printLiveLink(record, label: "live link before")

        Log.event("probe", "applying link description (expect one retrain)")
        try OutputModes.configureLink(target, on: id)
        Thread.sleep(forTimeInterval: 3)
        let after = (try? Registry.record(selector: record.uuid)) ?? record
        printLiveLink(after, label: "live link after")

        if !Confirm.keep() {
            guard let previous else { print("previous link unknown; cannot revert, reselect it manually"); return }
            Log.event("probe", "reverting link description")
            try OutputModes.configureLink(previous, on: id)
            Thread.sleep(forTimeInterval: 3)
            printLiveLink((try? Registry.record(selector: record.uuid)) ?? record, label: "live link after revert")
        }
    }

    // MARK: set-mode

    static func setMode(selector: String?, number: Int32) throws {
        let record = try Registry.record(selector: selector)
        let id = record.displayID
        let modes = OutputModes.modes(of: id)
        guard modes.contains(where: { $0.number == number }) else { throw ProbeError("display has no mode #\(number)") }
        guard let previous = OutputModes.currentModeNumber(of: id) else { throw ProbeError("cannot read the current mode") }
        if previous == number { print("mode #\(number) is already current"); return }
        printLiveLink(record, label: "live link before")
        Log.event("probe", "configuring mode #\(number) (was #\(previous))")
        try OutputModes.configureMode(number: number, on: id)
        Thread.sleep(forTimeInterval: 3)
        printLiveLink((try? Registry.record(selector: record.uuid)) ?? record, label: "live link after")
        if !Confirm.keep() {
            Log.event("probe", "reverting to mode #\(previous)")
            try OutputModes.configureMode(number: previous, on: id)
        }
    }

    // MARK: set-edid / clear-edid

    static func setEDID(selector: String?, source: String, mode: UInt32) throws {
        guard mode != 0 else { throw ProbeError("--mode must be non-zero (0 clears the virtual EDID)") }
        let record = try Registry.record(selector: selector)
        guard !record.isBuiltin, let av = record.avService else { throw ProbeError("no AV service for \(record.label)") }
        let service = try AVLink.avService(entryID: av.entryID)
        let original = try AVLink.copyEDID(service)
        let backup = try Backup.save(original, record: record)
        print("current EDID saved to \(backup.path)")

        let edid: Data
        if source == "patched" {
            edid = try EDIDDump.patchedForRGB(original)
        } else {
            edid = try Data(contentsOf: URL(fileURLWithPath: source))
        }
        let identity = { (d: Data) in [UInt8](d.prefix(16)).dropFirst(8) }
        guard edid.count >= 128, edid.count % 128 == 0, identity(edid).elementsEqual(identity(original)) else {
            throw ProbeError("new EDID must be whole 128-byte blocks with the same vendor/product/serial as the display")
        }
        print("new EDID:")
        print(EDIDDump.describe(edid))
        printLiveLink(record, label: "live link before")

        Log.event("probe", "IOAVServiceSetVirtualEDIDMode(mode \(mode), \(edid.count) bytes) on AV service \(hex(av.entryID))")
        try AVLink.setVirtualEDID(service, mode: mode, edid: edid)
        Thread.sleep(forTimeInterval: 4)
        let after = try? Registry.record(selector: nil, matching: record)
        if let after {
            print("after: \(after.label) UUID \(after.uuid) (was \(record.uuid)), AV service \(after.avService.map { hex($0.entryID) } ?? "-")")
            if let av2 = after.avService, let readBack = try? AVLink.copyEDID(AVLink.avService(entryID: av2.entryID)) {
                print("IOAVServiceCopyEDID now returns the \(readBack == edid ? "NEW" : readBack == original ? "ORIGINAL" : "OTHER") EDID")
            }
            printLiveLink(after, label: "live link after")
        } else {
            print("display not found after the change (still retraining?)")
        }
        if !Confirm.keep() {
            Log.event("probe", "reverting: clearing the virtual EDID")
            try clearEDID(selector: nil, matching: record)
        }
    }

    static func clearEDID(selector: String?, matching: DisplayRecord? = nil) throws {
        let record = try matching.flatMap { try Registry.record(selector: nil, matching: $0) } ?? Registry.record(selector: selector)
        guard let av = record.avService else { throw ProbeError("no AV service for \(record.label)") }
        Log.event("probe", "IOAVServiceSetVirtualEDIDMode(mode 0, NULL) on AV service \(hex(av.entryID))")
        try AVLink.setVirtualEDID(AVLink.avService(entryID: av.entryID), mode: 0, edid: nil)
        Thread.sleep(forTimeInterval: 4)
        if let after = try? Registry.record(selector: nil, matching: record) {
            print("after: \(after.label) UUID \(after.uuid)")
            printLiveLink(after, label: "live link after")
        }
    }

    static func printLiveLink(_ record: DisplayRecord, label: String) {
        guard let vi = record.videoInterface else { print("\(label): no video interface"); return }
        do { print("\(label): \(try AVLink.linkData(entryID: vi.entryID).summary)") } catch { print("\(label): \(error)") }
    }
}

extension Registry {
    /// Finds the same physical display again by vendor + product + serial: its UUID and display
    /// ID may change when its EDID changes.
    static func record(selector: String?, matching old: DisplayRecord) throws -> DisplayRecord {
        let found = records().filter { $0.vendor == old.vendor && $0.product == old.product && $0.serial == old.serial }
        guard found.count == 1 else { throw ProbeError("\(found.count) displays match \(old.label)") }
        return found[0]
    }
}

enum Confirm {
    static let timeout: TimeInterval = 15

    /// Asks to keep the change; anything but "y" within 15 s means revert.
    static func keep() -> Bool {
        print("Keep this change? Type y and Enter within \(Int(timeout)) s, otherwise it is reverted: ", terminator: "")
        fflush(stdout)
        let answer = Box()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            answer.value = readLine()
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            print("\nno answer in \(Int(timeout)) s")
            return false
        }
        return answer.value?.trimmingCharacters(in: .whitespaces).lowercased() == "y"
    }

    private final class Box: @unchecked Sendable { var value: String? }
}

enum Backup {
    static func save(_ edid: Data, record: DisplayRecord) throws -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cinemac/probe", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let url = dir.appendingPathComponent("edid-\(hex(record.vendor, 4))-\(hex(record.product, 4))-\(record.serial)-\(stamp).bin")
        try edid.write(to: url)
        return url
    }
}
