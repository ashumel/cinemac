import CoreGraphics
import Foundation
import IOKit
import IOKit.ps

/// The Mac's form factor. Detected once at launch.
nonisolated enum MacKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case macBook
    case iMac
    case macMini
    case macStudio
    case macPro
    case unknown

    var id: Self { self }

    /// Human-readable name for menus and accessibility text.
    var displayName: String {
        switch self {
        case .macBook: "MacBook"
        case .iMac: "iMac"
        case .macMini: "Mac mini"
        case .macStudio: "Mac Studio"
        case .macPro: "Mac Pro"
        case .unknown: "Mac"
        }
    }
}

/// Result of `MacKindDetector.detect()`, also written to the Diagnostics JSON.
nonisolated struct MacKindDetection: Codable, Sendable, Equatable {
    /// Which source decided: `product-name`, `hw.model`, `battery`, `built-in display` or `none`.
    enum Source: String, Codable, Sendable {
        case productName = "product-name"
        case hwModel = "hw.model"
        case battery
        case builtInDisplay = "built-in display"
        case none
    }

    var kind: MacKind
    var source: Source
    var productName: Reading<String>
    var hwModel: Reading<String>
}

nonisolated enum MacKindDetector {
    /// Tries, in order: device-tree product name, legacy `hw.model`, hardware heuristics.
    static func detect() -> MacKindDetection {
        let productName = readProductName()
        let hwModel = DiagnosticsBuilder.sysctlString("hw.model")

        if let name = productName.value, let kind = kind(productName: name) {
            return MacKindDetection(kind: kind, source: .productName, productName: productName, hwModel: hwModel)
        }
        if let model = hwModel.value, let kind = kind(legacyModel: model) {
            return MacKindDetection(kind: kind, source: .hwModel, productName: productName, hwModel: hwModel)
        }
        if hasInternalBattery() {
            return MacKindDetection(kind: .macBook, source: .battery, productName: productName, hwModel: hwModel)
        }
        if hasBuiltInDisplay() {
            return MacKindDetection(kind: .iMac, source: .builtInDisplay, productName: productName, hwModel: hwModel)
        }
        return MacKindDetection(kind: .unknown, source: .none, productName: productName, hwModel: hwModel)
    }

    // MARK: - Pure matchers

    /// Marketing name prefix → kind. "MacBook" covers MacBook, MacBook Air and MacBook Pro.
    static func kind(productName: String) -> MacKind? {
        let prefixes: [(String, MacKind)] = [
            ("MacBook", .macBook),
            ("iMac", .iMac),
            ("Mac mini", .macMini),
            ("Mac Studio", .macStudio),
            ("Mac Pro", .macPro),
        ]
        return prefixes.first { productName.hasPrefix($0.0) }?.1
    }

    /// Intel-era identifiers (`MacBookPro18,1`, `iMac21,1`, `Macmini9,1`, `MacPro7,1`).
    /// Modern `Mac15,3`-style identifiers carry no form factor, so they return nil.
    static func kind(legacyModel: String) -> MacKind? {
        let prefixes: [(String, MacKind)] = [
            ("MacBook", .macBook), // MacBook, MacBookAir, MacBookPro
            ("iMac", .iMac),       // iMac, iMacPro
            ("Macmini", .macMini),
            ("MacPro", .macPro),
        ]
        return prefixes.first { legacyModel.hasPrefix($0.0) }?.1
    }

    // MARK: - Sources

    /// The device-tree `product-name`, e.g. on this Mac17,2 (macOS 27.2):
    /// `ioreg -l -p IODeviceTree` shows `"product-name" = <"MacBook Pro (14-inch, M5)">`.
    /// It lives on the `IODeviceTree:/product` child, not on the root node
    /// (`ioreg -l -d2 | grep product-name` finds nothing here), so we try both.
    /// Intel Macs have neither.
    static func readProductName() -> Reading<String> {
        for path in ["IODeviceTree:/product", "IODeviceTree:/"] {
            let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
            guard entry != IO_OBJECT_NULL else { continue }
            defer { IOObjectRelease(entry) }
            guard let property = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() else { continue }
            let string: String? = switch property {
            case let data as Data: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            case let string as String: string
            default: nil
            }
            if let string, !string.isEmpty {
                return .value(string)
            }
        }
        return .unavailable("no product-name in IODeviceTree:/product or IODeviceTree:/ (Intel Mac?)")
    }

    static func hasInternalBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        return list.contains { source in
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                return false
            }
            return description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }

    static func hasBuiltInDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) != 0 }
    }
}
