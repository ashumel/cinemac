import AppKit
import ColorSync
import CoreGraphics

nonisolated struct DisplayModeInfo: Codable, Sendable {
    var widthPoints: Int
    var heightPoints: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshRate: Double
    var ioDisplayModeID: Int32
    var ioFlags: UInt32
    var ioFlagsHex: String
    var ioFlagNames: [String]
    var isUsableForDesktopGUI: Bool
    var isHiDPI: Bool
    var isCurrent: Bool
}

nonisolated struct ScreenInfo: Codable, Sendable {
    var localizedName: String
    var backingScaleFactor: Double
    var maximumExtendedDynamicRangeColorComponentValue: Double
    var maximumPotentialExtendedDynamicRangeColorComponentValue: Double
    var maximumReferenceExtendedDynamicRangeColorComponentValue: Double
    var colorSpaceName: Reading<String>
    var frame: RectInfo
    var visibleFrame: RectInfo
}

nonisolated struct PhysicalSize: Codable, Sendable {
    var widthMM: Double
    var heightMM: Double
}

nonisolated struct DisplayInfo: Codable, Sendable {
    var displayID: UInt32
    var uuid: Reading<String>
    var vendorID: UInt32
    var vendorIDHex: String
    var modelID: UInt32
    var modelIDHex: String
    var serialNumber: UInt32
    var isBuiltin: Bool
    var isMain: Bool
    var isOnline: Bool
    var isActive: Bool
    var isAsleep: Bool
    var isInMirrorSet: Bool
    var mirrorsDisplayID: Reading<UInt32>
    var mirrorSetPrimaryDisplayID: UInt32
    var bounds: RectInfo
    var rotationDegrees: Double
    var physicalSize: Reading<PhysicalSize>
    var currentMode: Reading<DisplayModeInfo>
    var modeCount: Int
    var modes: Reading<[DisplayModeInfo]>
    var screen: Reading<ScreenInfo>
}

/// Public CoreGraphics / AppKit information about each online display. Read-only.
/// Main-actor isolated because it touches `NSScreen`.
@MainActor
enum DisplayInspector {
    static func onlineDisplayIDs() -> Reading<[CGDirectDisplayID]> {
        var count: UInt32 = 0
        var status = CGGetOnlineDisplayList(0, nil, &count)
        guard status == .success else {
            return .unavailable("CGGetOnlineDisplayList(count) failed: \(status.rawValue)")
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(max(count, 1)))
        status = CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count)
        guard status == .success else {
            return .unavailable("CGGetOnlineDisplayList failed: \(status.rawValue)")
        }
        return .value(Array(ids.prefix(Int(count))))
    }

    static func inspect(_ id: CGDirectDisplayID) -> DisplayInfo {
        let vendor = CGDisplayVendorNumber(id)
        let model = CGDisplayModelNumber(id)
        let mirrors = CGDisplayMirrorsDisplay(id)
        let size = CGDisplayScreenSize(id)
        let current = CGDisplayCopyDisplayMode(id)
        let currentInfo = current.map { modeInfo($0, current: nil) }
        let modes = allModes(id, current: current)

        return DisplayInfo(
            displayID: id,
            uuid: uuidString(id),
            vendorID: vendor,
            vendorIDHex: Hex.format(vendor),
            modelID: model,
            modelIDHex: Hex.format(model),
            serialNumber: CGDisplaySerialNumber(id),
            isBuiltin: CGDisplayIsBuiltin(id) != 0,
            isMain: CGDisplayIsMain(id) != 0,
            isOnline: CGDisplayIsOnline(id) != 0,
            isActive: CGDisplayIsActive(id) != 0,
            isAsleep: CGDisplayIsAsleep(id) != 0,
            isInMirrorSet: CGDisplayIsInMirrorSet(id) != 0,
            mirrorsDisplayID: mirrors == kCGNullDirectDisplay
                ? .unavailable("not mirroring another display")
                : .value(mirrors),
            mirrorSetPrimaryDisplayID: CGDisplayPrimaryDisplay(id),
            bounds: RectInfo(CGDisplayBounds(id)),
            rotationDegrees: CGDisplayRotation(id),
            physicalSize: size.width > 0 && size.height > 0
                ? .value(PhysicalSize(widthMM: size.width, heightMM: size.height))
                : .unavailable("CGDisplayScreenSize returned zero (no EDID size info)"),
            currentMode: Reading(currentInfo.map { var m = $0; m.isCurrent = true; return m },
                                 reason: "CGDisplayCopyDisplayMode returned nil"),
            modeCount: modes.value?.count ?? 0,
            modes: modes,
            screen: screenInfo(id)
        )
    }

    private static func uuidString(_ id: CGDirectDisplayID) -> Reading<String> {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
            return .unavailable("CGDisplayCreateUUIDFromDisplayID returned nil")
        }
        guard let string = CFUUIDCreateString(nil, uuid) as String? else {
            return .unavailable("CFUUIDCreateString failed")
        }
        return .value(string)
    }

    private static func allModes(_ id: CGDirectDisplayID, current: CGDisplayMode?) -> Reading<[DisplayModeInfo]> {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else {
            return .unavailable("CGDisplayCopyAllDisplayModes returned nil")
        }
        return .value(modes.map { modeInfo($0, current: current) })
    }

    private static func modeInfo(_ mode: CGDisplayMode, current: CGDisplayMode?) -> DisplayModeInfo {
        DisplayModeInfo(
            widthPoints: mode.width,
            heightPoints: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            refreshRate: mode.refreshRate,
            ioDisplayModeID: mode.ioDisplayModeID,
            ioFlags: mode.ioFlags,
            ioFlagsHex: Hex.format(mode.ioFlags, width: 8),
            ioFlagNames: decodeModeFlags(mode.ioFlags),
            isUsableForDesktopGUI: mode.isUsableForDesktopGUI(),
            isHiDPI: mode.pixelWidth > mode.width,
            isCurrent: current.map { sameMode(mode, $0) } ?? false
        )
    }

    /// Several modes can share an `ioDisplayModeID` (HiDPI duplicates), so compare everything.
    private static func sameMode(_ a: CGDisplayMode, _ b: CGDisplayMode) -> Bool {
        a.ioDisplayModeID == b.ioDisplayModeID
            && a.width == b.width && a.height == b.height
            && a.pixelWidth == b.pixelWidth && a.pixelHeight == b.pixelHeight
            && a.refreshRate == b.refreshRate
    }

    /// IOGraphicsTypes.h `kDisplayMode*Flag` values.
    nonisolated static func decodeModeFlags(_ flags: UInt32) -> [String] {
        let known: [(UInt32, String)] = [
            (0x0000_0001, "valid"),
            (0x0000_0002, "safe"),
            (0x0000_0004, "default"),
            (0x0000_0008, "alwaysShow"),
            (0x0000_0010, "notResize"),
            (0x0000_0020, "requiresPan"),
            (0x0000_0040, "interlaced"),
            (0x0000_0080, "neverShow"),
            (0x0000_0100, "simulscan"),
            (0x0000_0200, "notPreset"),
            (0x0000_0400, "builtIn"),
            (0x0000_0800, "stretched"),
            (0x0000_1000, "notGraphicsQuality"),
            (0x0000_2000, "validateAgainstDisplay"),
            (0x0010_0000, "television"),
            (0x0020_0000, "validForMirroring"),
            (0x0040_0000, "acceleratorBacked"),
            (0x0080_0000, "validForHiRes"),
            (0x0100_0000, "validForAirPlay"),
            (0x0200_0000, "native"),
        ]
        var names = known.filter { flags & $0.0 != 0 }.map(\.1)
        let rest = known.reduce(flags) { $0 & ~$1.0 }
        if rest != 0 {
            names.append("unknown(\(Hex.format(rest, width: 8)))")
        }
        return names
    }

    private static func screenInfo(_ id: CGDirectDisplayID) -> Reading<ScreenInfo> {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id
        }) else {
            return .unavailable("no NSScreen with this NSScreenNumber (display inactive or mirrored?)")
        }
        return .value(ScreenInfo(
            localizedName: screen.localizedName,
            backingScaleFactor: screen.backingScaleFactor,
            maximumExtendedDynamicRangeColorComponentValue: screen.maximumExtendedDynamicRangeColorComponentValue,
            maximumPotentialExtendedDynamicRangeColorComponentValue: screen.maximumPotentialExtendedDynamicRangeColorComponentValue,
            maximumReferenceExtendedDynamicRangeColorComponentValue: screen.maximumReferenceExtendedDynamicRangeColorComponentValue,
            colorSpaceName: Reading(screen.colorSpace?.localizedName, reason: "NSScreen.colorSpace has no localized name"),
            frame: RectInfo(screen.frame),
            visibleFrame: RectInfo(screen.visibleFrame)
        ))
    }
}
