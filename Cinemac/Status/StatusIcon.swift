import AppKit

/// Maps (Mac kind, display topology) to an SF Symbol name for the menu bar.
enum StatusIcon {
    /// The last resort. Exists in every SF Symbols version that runs this app.
    nonisolated static let finalFallback = "display"

    /// Pure: preferred symbol first, then fallbacks, always ending in `finalFallback`.
    nonisolated static func candidates(kind: MacKind, topology: DisplayTopology) -> [String] {
        let ext = topology.externalCount
        let chain: [String]
        switch kind {
        case .macBook:
            switch (topology.builtInActive, ext) {
            case (_, 2...): chain = ["display.2"]
            case (true, 1): chain = ["desktopcomputer.and.macbook", "display.2"]
            case (false, 1): chain = ["display"]
            // Lid open with nothing attached, or the transitional "lid just closed, nothing
            // connected" moment right before the Mac sleeps.
            default: chain = ["laptopcomputer"]
            }
        case .iMac:
            switch (topology.builtInActive, ext) {
            case (_, 2...): chain = ["display.2"]
            case (true, 1): chain = ["display.2"]
            case (false, 1): chain = ["display"]
            default: chain = ["desktopcomputer"]
            }
        case .macMini: chain = headless(ext, device: "macmini")
        case .macStudio: chain = headless(ext, device: "macstudio")
        case .macPro: chain = headless(ext, device: "macpro.gen3")
        case .unknown: chain = headless(ext, device: "desktopcomputer")
        }
        return chain.last == finalFallback ? chain : chain + [finalFallback]
    }

    nonisolated private static func headless(_ externalCount: Int, device: String) -> [String] {
        switch externalCount {
        case 0: [device]
        case 1: ["display"]
        default: ["display.2"]
        }
    }

    /// The first candidate that exists on this system.
    static func symbol(kind: MacKind, topology: DisplayTopology) -> String {
        resolve(candidates(kind: kind, topology: topology))
    }

    /// Resolved chains, keyed by the chain itself. A chain is resolved once per app run.
    private static var cache: [[String]: String] = [:]

    static func resolve(_ chain: [String]) -> String {
        if let hit = cache[chain] { return hit }
        let name = chain.first(where: exists) ?? finalFallback
        cache[chain] = name
        return name
    }

    static func exists(_ name: String) -> Bool {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    /// e.g. "Cinemac: MacBook with 1 external display".
    nonisolated static func accessibilityDescription(kind: MacKind, topology: DisplayTopology) -> String {
        let ext = topology.externalCount
        let displays = switch ext {
        case 0: "no external displays"
        case 1: "1 external display"
        default: "\(ext) external displays"
        }
        let lid = kind == .macBook && !topology.builtInActive ? " (lid closed)" : ""
        return "Cinemac: \(kind.displayName)\(lid) with \(displays)"
    }
}
