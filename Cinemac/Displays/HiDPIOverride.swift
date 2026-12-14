import Foundation
import SwiftUI

/// The `scale-resolutions` key of a display override plist: what makes macOS treat a monitor as
/// Retina. Encoding and merging are pure; reading, backups and our own bookkeeping are below.
///
/// Format, as BetterDisplay writes it (checked against the LG override on this Mac): an array of
/// `Data`, each big-endian `UInt32`s. A 16-byte entry `width, height, 0x00000009, 0x00200000`
/// is a HiDPI mode whose backing is `width × height` pixels (points are half). An 8-byte entry
/// `width, height` makes a framebuffer of that size available. macOS only creates the HiDPI
/// mode when both are there (checked on the AOC 27B1: the 16-byte entry alone does nothing),
/// so every size gets the pair, as BetterDisplay writes it. macOS also ignores backings of 2×
/// the native size or more (3840 × 2160 on a 1080p panel never appears; 3680 × 2070 does).
nonisolated enum HiDPIOverride {
    static let key = "scale-resolutions"
    /// `kDisplayModeValidFlag | kDisplayModeAlwaysShowFlag`.
    static let modeFlags: UInt32 = 0x0000_0009
    /// `kDisplayModeValidForMirroringFlag`; macOS reports it back on the resulting modes.
    static let modeFlags2: UInt32 = 0x0020_0000

    struct Entry: Hashable, Sendable {
        /// Backing size in pixels.
        var pixelWidth: UInt32
        var pixelHeight: UInt32
        /// Flag words after the size; empty for an 8-byte entry.
        var flags: [UInt32]

        var isHiDPI: Bool { flags.count >= 2 && flags[0] & 0x1 != 0 && flags[1] & HiDPIOverride.modeFlags2 != 0 }
        /// Point size of the mode this entry makes.
        var pointSize: DisplaySize {
            isHiDPI ? DisplaySize(width: Int(pixelWidth / 2), height: Int(pixelHeight / 2))
                : DisplaySize(width: Int(pixelWidth), height: Int(pixelHeight))
        }
    }

    // MARK: Pure

    /// The 16-byte entry for a HiDPI mode of `points` (backing is 2×).
    static func encodeHiDPI(points: DisplaySize) -> Data {
        encode(Entry(pixelWidth: UInt32(points.width * 2), pixelHeight: UInt32(points.height * 2),
                     flags: [modeFlags, modeFlags2]))
    }

    /// Both entries a HiDPI size of `points` needs: the 16-byte HiDPI one and the 8-byte one
    /// for its backing size.
    static func entries(forHiDPI points: DisplaySize) -> [Data] {
        [encodeHiDPI(points: points),
         encode(Entry(pixelWidth: UInt32(points.width * 2), pixelHeight: UInt32(points.height * 2), flags: []))]
    }

    static func encode(_ entry: Entry) -> Data {
        var data = Data(capacity: 8 + entry.flags.count * 4)
        for word in [entry.pixelWidth, entry.pixelHeight] + entry.flags {
            withUnsafeBytes(of: word.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func decode(_ data: Data) -> Entry? {
        guard data.count >= 8, data.count % 4 == 0 else { return nil }
        let words = stride(from: 0, to: data.count, by: 4).map { offset in
            data[data.startIndex + offset ..< data.startIndex + offset + 4]
                .reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        return Entry(pixelWidth: words[0], pixelHeight: words[1], flags: Array(words.dropFirst(2)))
    }

    static func entries(in plist: [String: Any]) -> [Data] {
        plist[key] as? [Data] ?? []
    }

    /// Adds `additions` that aren't there yet, after the existing entries. Every other key is
    /// kept as it is. Returns the new plist and the entries actually added (ours to remove later).
    static func merging(_ additions: [Data], into plist: [String: Any]) -> (plist: [String: Any], added: [Data]) {
        var result = plist
        var list = entries(in: plist)
        var added: [Data] = []
        for entry in additions where !list.contains(entry) {
            list.append(entry)
            added.append(entry)
        }
        result[key] = list
        return (result, added)
    }

    /// Removes exactly `ours` (one occurrence each), and the key when nothing is left. Every other
    /// key and entry is kept.
    static func removing(_ ours: [Data], from plist: [String: Any]) -> [String: Any] {
        var result = plist
        var list = entries(in: plist)
        for entry in ours {
            if let index = list.firstIndex(of: entry) { list.remove(at: index) }
        }
        if list.isEmpty {
            result.removeValue(forKey: key)
        } else {
            result[key] = list
        }
        return result
    }

    /// True when every entry of `ours` is in the plist.
    static func contains(_ ours: [Data], in plist: [String: Any]) -> Bool {
        let list = entries(in: plist)
        return !ours.isEmpty && ours.allSatisfy(list.contains)
    }

    /// What a new override file starts with, as macOS's own files do.
    static func newPlist(vendor: UInt32, product: UInt32) -> [String: Any] {
        ["DisplayVendorID": Int(vendor), "DisplayProductID": Int(product)]
    }

    /// A file we created ourselves and that holds nothing but its identity keys again.
    static func isOnlyIdentity(_ plist: [String: Any]) -> Bool {
        Set(plist.keys).isSubset(of: ["DisplayVendorID", "DisplayProductID"])
    }

    static func serialize(_ plist: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func parse(_ data: Data) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        return plist
    }

    // MARK: I/O

    static func path(vendor: UInt32, product: UInt32) -> String {
        OverrideReader.overridePath(vendorID: vendor, productID: product)
    }

    /// The override as it is now; nil when there is no file.
    static func read(vendor: UInt32, product: UInt32) throws -> [String: Any]? {
        let path = path(vendor: vendor, product: product)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try parse(Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

/// Cinemac's files in `~/Library/Application Support/Cinemac`: `state.json` (which override
/// entries are ours) and `Backups/` (each override file as it was before our first change).
nonisolated enum CinemacSupport {
    struct DisplayRecord: Codable, Equatable, Sendable {
        /// `scale-resolutions` entries we added and that weren't there before.
        var addedScaleResolutions: [Data] = []
        /// Entries we just took out, until the display has reconnected without them.
        var removedScaleResolutions: [Data] = []
        /// The backup of the original file; nil when there was no file.
        var backupPath: String?
        /// Whether an override file existed before our first change.
        var originalExisted: Bool
        var backupDate: Date
    }

    struct State: Codable, Equatable, Sendable {
        var version = 1
        /// Keyed by `"<vendor>-<product>"`, lowercase hex.
        var displays: [String: DisplayRecord] = [:]
    }

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "Cinemac", directoryHint: .isDirectory)
    }

    static var stateURL: URL { directory.appending(path: "state.json") }
    static var backupsDirectory: URL { directory.appending(path: "Backups", directoryHint: .isDirectory) }

    static func key(vendor: UInt32, product: UInt32) -> String {
        "\(String(vendor, radix: 16))-\(String(product, radix: 16))"
    }

    static func loadState() -> State {
        guard let data = try? Data(contentsOf: stateURL) else { return State() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(State.self, from: data)) ?? State()
    }

    static func saveState(_ state: State) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: stateURL, options: .atomic)
    }

    /// Copies the override file to `Backups/<vendor>-<product>-<timestamp>.plist`.
    static func backUp(overridePath: String, vendor: UInt32, product: UInt32, at date: Date) throws -> String {
        try FileManager.default.createDirectory(at: backupsDirectory, withIntermediateDirectories: true)
        let stamp = date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateSeparator(.dash).timeSeparator(.omitted).timeZone(separator: .omitted))
        let url = backupsDirectory.appending(path: "\(key(vendor: vendor, product: product))-\(stamp).plist")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: overridePath), to: url)
        return url.path
    }
}

#Preview("scale-resolutions — encode / decode") {
    let entries = DisplayModeCatalog.extraHiDPISizes.flatMap(HiDPIOverride.entries(forHiDPI:))
    let original: [String: Any] = ["DisplayProductName": "Внешний 27B1", "DisplayVendorID": 1507,
                                   "DisplayProductID": 9985, HiDPIOverride.key: [Data([0, 0, 6, 0, 0, 0, 3, 0x60])]]
    let merged = HiDPIOverride.merging(entries, into: original)
    let restored = HiDPIOverride.removing(merged.added, from: merged.plist)
    return VStack(alignment: .leading, spacing: 4) {
        ForEach(entries, id: \.self) { data in
            let entry = HiDPIOverride.decode(data)!
            Text(verbatim: "\(data.map { String(format: "%02x", $0) }.joined())  → \(entry.pointSize)\(entry.isHiDPI ? " HiDPI" : "")")
                .font(.caption.monospaced())
        }
        Text(verbatim: "merged keys: \(merged.plist.keys.sorted()), added \(merged.added.count)")
        Text(verbatim: "after removal: \(restored.keys.sorted()), entries \(HiDPIOverride.entries(in: restored).count)")
    }
    .padding()
}
