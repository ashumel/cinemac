import Foundation

nonisolated struct OverrideInfo: Codable, Sendable {
    var path: String
    var exists: Bool
    /// All keys of the override plist except `IODisplayEDID`, which is reported below.
    var keys: Reading<[String: JSONValue]>
    var ioDisplayEDIDBase64: Reading<String>
    var ioDisplayEDIDDecoded: Reading<EDIDInfo>
    /// True when the override EDID equals the EDID the system currently reports,
    /// i.e. the override EDID appears to be applied.
    var ioDisplayEDIDMatchesSystemEDID: Reading<Bool>
}

nonisolated struct LinkDescriptionEntry: Codable, Sendable {
    /// Where in the plist the entry was found, e.g. `DisplayAnyUserSets.Configs[0].DisplayConfig[1]`.
    var keyPath: String
    var bitDepth: Reading<Int>
    var eotf: Reading<Int>
    var pixelEncoding: Reading<Int>
    var range: Reading<Int>
    var raw: JSONValue
}

/// Reads display override files and WindowServer display preferences. Read-only.
nonisolated enum OverrideReader {
    static let overridesRoot = "/Library/Displays/Contents/Resources/Overrides"
    static let windowServerPlist = "/Library/Preferences/com.apple.windowserver.displays.plist"

    /// macOS names these folders with lowercase hex and no zero padding, e.g. `DisplayVendorID-5e3`.
    static func overridePath(vendorID: UInt32, productID: UInt32) -> String {
        "\(overridesRoot)/DisplayVendorID-\(String(vendorID, radix: 16))/DisplayProductID-\(String(productID, radix: 16))"
    }

    static func readOverride(vendorID: UInt32, productID: UInt32, systemEDID: Data?) -> OverrideInfo {
        let path = overridePath(vendorID: vendorID, productID: productID)
        guard FileManager.default.fileExists(atPath: path) else {
            let reason = "no override file"
            return OverrideInfo(path: path, exists: false, keys: .unavailable(reason),
                                ioDisplayEDIDBase64: .unavailable(reason),
                                ioDisplayEDIDDecoded: .unavailable(reason),
                                ioDisplayEDIDMatchesSystemEDID: .unavailable(reason))
        }

        let plist: [String: Any]
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                let reason = "override file is not a dictionary plist"
                return OverrideInfo(path: path, exists: true, keys: .unavailable(reason),
                                    ioDisplayEDIDBase64: .unavailable(reason),
                                    ioDisplayEDIDDecoded: .unavailable(reason),
                                    ioDisplayEDIDMatchesSystemEDID: .unavailable(reason))
            }
            plist = dict
        } catch {
            let reason = "could not read override file: \(error.localizedDescription)"
            return OverrideInfo(path: path, exists: true, keys: .unavailable(reason),
                                ioDisplayEDIDBase64: .unavailable(reason),
                                ioDisplayEDIDDecoded: .unavailable(reason),
                                ioDisplayEDIDMatchesSystemEDID: .unavailable(reason))
        }

        var keys = plist
        let edid = keys.removeValue(forKey: "IODisplayEDID") as? Data

        let decoded: Reading<EDIDInfo>
        let matches: Reading<Bool>
        if let edid {
            switch EDID.decode(edid) {
            case .success(let info): decoded = .value(info)
            case .failure(let error): decoded = .unavailable(error.description)
            }
            matches = Reading(systemEDID.map { $0 == edid },
                              reason: "system EDID for this display is unknown, cannot compare")
        } else {
            decoded = .unavailable("override has no IODisplayEDID")
            matches = .unavailable("override has no IODisplayEDID")
        }

        return OverrideInfo(
            path: path,
            exists: true,
            keys: .value(keys.mapValues(JSONValue.from)),
            ioDisplayEDIDBase64: Reading(edid?.base64EncodedString(), reason: "override has no IODisplayEDID"),
            ioDisplayEDIDDecoded: decoded,
            ioDisplayEDIDMatchesSystemEDID: matches
        )
    }

    /// Loads the WindowServer display plist once per report.
    static func loadWindowServerPlist() -> Result<Any, WindowServerPlistError> {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: windowServerPlist))
            return .success(try PropertyListSerialization.propertyList(from: data, format: nil))
        } catch {
            return .failure(WindowServerPlistError(message: "could not read \(windowServerPlist): \(error.localizedDescription)"))
        }
    }

    struct WindowServerPlistError: Error {
        var message: String
    }

    /// Every dictionary whose `UUID` equals `uuid` and which carries a `LinkDescription`.
    /// The plist keeps one entry per remembered display arrangement, so there can be several.
    static func linkDescriptions(uuid: String, in plist: Any) -> Reading<[LinkDescriptionEntry]> {
        var found: [LinkDescriptionEntry] = []
        var uuidHits = 0
        walk(plist, path: "") { dict, path in
            guard let entryUUID = dict["UUID"] as? String,
                  entryUUID.caseInsensitiveCompare(uuid) == .orderedSame else { return }
            uuidHits += 1
            guard let link = dict["LinkDescription"] as? [String: Any] else { return }
            func int(_ key: String) -> Reading<Int> {
                Reading((link[key] as? NSNumber)?.intValue, reason: "key '\(key)' missing in LinkDescription")
            }
            found.append(LinkDescriptionEntry(
                keyPath: path,
                bitDepth: int("BitDepth"),
                eotf: int("EOTF"),
                pixelEncoding: int("PixelEncoding"),
                range: int("Range"),
                raw: .from(link)
            ))
        }
        if found.isEmpty {
            return .unavailable("no LinkDescription for this UUID (\(uuidHits) entries with this UUID in \(windowServerPlist))")
        }
        return .value(found)
    }

    private static func walk(_ node: Any, path: String, visit: ([String: Any], String) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict, path)
            for key in dict.keys.sorted() {
                walk(dict[key]!, path: path.isEmpty ? key : "\(path).\(key)", visit: visit)
            }
        } else if let array = node as? [Any] {
            for (index, element) in array.enumerated() {
                walk(element, path: "\(path)[\(index)]", visit: visit)
            }
        }
    }
}
