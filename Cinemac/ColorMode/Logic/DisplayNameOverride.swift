import Foundation

/// The `DisplayProductName` key of a display override plist: the name macOS shows for a monitor
/// instead of the one in its EDID (checked on the AOC 27B1; Cyrillic works). Pure: no I/O.
///
/// Only this one key is ever touched. Override files are shared with `scale-resolutions`,
/// icons and other apps' keys (BetterDisplay), so setting merges into the file and resetting
/// removes just this key, deleting the file only when nothing but its identity keys is left.
nonisolated enum DisplayNameOverride {
    static let key = "DisplayProductName"
    static let identityKeys: Set<String> = ["DisplayVendorID", "DisplayProductID"]
    static let overridesRoot = "/Library/Displays/Contents/Resources/Overrides"
    /// In characters (grapheme clusters), as the user sees them.
    static let maxLength = 64

    enum ValidationError: Error, Equatable {
        case tooLong(Int)
        case controlCharacters
    }

    /// What to do with the override file.
    enum FileChange: Equatable {
        /// Write this plist (XML) to the file.
        case write(Data)
        /// Delete the file: only its identity keys would be left.
        case delete
        /// The file already says what we want.
        case none
    }

    // MARK: Validation

    /// Trimmed name, nil for "reset to default" (empty after trimming). Unicode is fine;
    /// control characters (tabs, newlines, C0/C1, line and paragraph separators) are not.
    static func validate(_ raw: String) -> Result<String?, ValidationError> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .success(nil) }
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\u{2028}\u{2029}"))
        if name.unicodeScalars.contains(where: forbidden.contains) { return .failure(.controlCharacters) }
        if name.count > maxLength { return .failure(.tooLong(name.count)) }
        return .success(name)
    }

    // MARK: Path

    /// `…/DisplayVendorID-5e3/DisplayProductID-2701`: lowercase hex without zero padding, as
    /// macOS names its own folders.
    static func path(vendor: UInt32, product: UInt32) -> String {
        "\(overridesRoot)/DisplayVendorID-\(String(vendor, radix: 16))/DisplayProductID-\(String(product, radix: 16))"
    }

    // MARK: Plist

    static func name(in plist: [String: Any]?) -> String? {
        guard let name = plist?[key] as? String, !name.isEmpty else { return nil }
        return name
    }

    /// `name` set in `existing` (or in a new file with identity keys); every other key kept.
    static func setting(_ name: String, in existing: [String: Any]?, vendor: UInt32, product: UInt32) -> [String: Any] {
        var plist = existing ?? newPlist(vendor: vendor, product: product)
        plist[key] = name
        return plist
    }

    /// `existing` without the name; nil when only identity keys would be left (delete the file).
    static func removingName(from existing: [String: Any]) -> [String: Any]? {
        var plist = existing
        plist.removeValue(forKey: key)
        return Set(plist.keys).isSubset(of: identityKeys) ? nil : plist
    }

    /// The change that makes the file carry `name` (nil: no custom name).
    static func change(to name: String?, existing: [String: Any]?, vendor: UInt32, product: UInt32) throws -> FileChange {
        if let name {
            if Self.name(in: existing) == name { return .none }
            return .write(try serialize(setting(name, in: existing, vendor: vendor, product: product)))
        }
        guard let existing, existing[key] != nil else { return .none }
        guard let remaining = removingName(from: existing) else { return .delete }
        return .write(try serialize(remaining))
    }

    static func newPlist(vendor: UInt32, product: UInt32) -> [String: Any] {
        ["DisplayVendorID": Int(vendor), "DisplayProductID": Int(product)]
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
}
