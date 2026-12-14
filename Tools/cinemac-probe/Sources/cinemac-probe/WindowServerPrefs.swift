import Foundation

/// Reads `LinkDescription` entries from WindowServer's display preferences, read-only.
enum WindowServerPrefs {
    static var files: [URL] {
        var urls = [URL(fileURLWithPath: "/Library/Preferences/com.apple.windowserver.displays.plist")]
        let byHost = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/ByHost")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: byHost.path)) ?? []
        urls += names.filter { $0.hasPrefix("com.apple.windowserver.displays.") && $0.hasSuffix(".plist") }
            .sorted().map { byHost.appendingPathComponent($0) }
        return urls
    }

    struct Entry {
        var file: String
        var keyPath: String
        var uuid: String
        var link: [String: Any]
    }

    static func entries() -> (entries: [Entry], errors: [String]) {
        var found: [Entry] = []
        var errors: [String] = []
        for url in files {
            guard let data = try? Data(contentsOf: url) else { errors.append("\(url.path): unreadable"); continue }
            guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
                errors.append("\(url.path): not a property list"); continue
            }
            walk(plist, path: "") { dict, path in
                guard let uuid = dict["UUID"] as? String, let link = dict["LinkDescription"] as? [String: Any] else { return }
                found.append(Entry(file: url.lastPathComponent, keyPath: path, uuid: uuid, link: link))
            }
        }
        return (found, errors)
    }

    static func format(_ link: [String: Any]) -> String {
        link.keys.sorted().map { "\($0)=\(link[$0].map { "\($0)" } ?? "?")" }.joined(separator: " ")
    }

    private static func walk(_ node: Any, path: String, visit: ([String: Any], String) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict, path)
            for (key, value) in dict { walk(value, path: path + "/" + key, visit: visit) }
        } else if let array = node as? [Any] {
            for (index, value) in array.enumerated() { walk(value, path: path + "[\(index)]", visit: visit) }
        }
    }
}
