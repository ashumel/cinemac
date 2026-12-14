import AppKit
@preconcurrency import ColorSync
import CoreGraphics

/// Resolution, refresh rate and rotation through MonitorPanel (private, what System Settings
/// itself uses), and color profiles through ColorSync. Every MonitorPanel call checks that the
/// selector exists, so a macOS that drops one hides that control instead of crashing.
enum DisplayConfiguration {
    struct Mode: Identifiable, Equatable {
        /// MonitorPanel's mode number, unique per display.
        var id: Int
        var width: Int
        var height: Int
        var isHiDPI: Bool
        var refreshRate: Double
        /// "1920 × 1080", localized by MonitorPanel ("… (low resolution)" for low-res duplicates).
        var resolutionTitle: String
        /// "60 Hertz", "ProMotion", localized by MonitorPanel.
        var rateTitle: String
        var isUserVisible: Bool

        func sameResolution(as other: Mode) -> Bool {
            width == other.width && height == other.height && isHiDPI == other.isHiDPI
        }
    }

    struct Snapshot {
        var name: String
        var isBuiltIn: Bool
        var isHiDPIDisplay: Bool
        var modes: [Mode]
        var current: Mode
        var defaultMode: Mode?
        var inDefaultMode: Bool
        /// Degrees: 0, 90, 180 or 270.
        var orientation: Int
        var canChangeOrientation: Bool
        /// The monitor's or Mac's picture, as System Settings shows it.
        var enclosure: NSImage?
        /// Where the screen is inside `enclosure`, in its points, origin at the bottom left.
        var screenRect: CGRect
        /// The sizes System Settings shows as thumbnails, largest first ("1800 × 1169").
        var thumbnailTitles: [String]
        /// Every size System Settings lists with "Show all resolutions", largest first.
        var allTitles: [String]
    }

    private typealias Has = SystemDisplayControls

    static func snapshot(of id: CGDirectDisplayID) -> Snapshot? {
        guard let display = SystemDisplayControls.monitorPanelDisplay(id),
              let current = object(display, "currentMode").flatMap(mode) else { return nil }
        let modes = (object(display, "allModes") as? [NSObject] ?? []).compactMap(mode)
        let rect = (object(display, "displayEnclosurePreviewRect") as? NSValue)?.rectValue ?? .zero
        return Snapshot(
            name: object(display, "displayName") as? String ?? String(localized: "Display"),
            isBuiltIn: bool(display, "isBuiltIn"),
            isHiDPIDisplay: bool(display, "isHiDPI"),
            modes: modes,
            current: current,
            defaultMode: object(display, "defaultMode").flatMap(mode),
            inDefaultMode: bool(display, "inDefaultMode"),
            orientation: (object(display, "orientation") as? NSNumber)?.intValue ?? 0,
            canChangeOrientation: bool(display, "canChangeOrientation")
                && Has.has(display, "setOrientation:"),
            enclosure: object(display, "displayEnclosurePreviewIcon") as? NSImage,
            screenRect: rect,
            thumbnailTitles: resolutionTitles(display, type: 0),
            allTitles: resolutionTitles(display, type: 5)
        )
    }

    /// `-[MPDisplay resolutionsOfType:]`: 0 is the thumbnail set, 5 every listed size.
    private static func resolutionTitles(_ display: NSObject, type: Int32) -> [String] {
        typealias Resolutions = @convention(c) (AnyObject, Selector, Int32) -> AnyObject?
        let selector = NSSelectorFromString("resolutionsOfType:")
        guard display.responds(to: selector), let imp = display.method(for: selector) else { return [] }
        return unsafeBitCast(imp, to: Resolutions.self)(display, selector, type) as? [String] ?? []
    }

    /// Switches to the mode with this number, the way System Settings does (it persists).
    static func setMode(_ number: Int, on id: CGDirectDisplayID) {
        let selector = NSSelectorFromString("setMode:")
        guard let display = SystemDisplayControls.monitorPanelDisplay(id), display.responds(to: selector),
              let target = (object(display, "allModes") as? [NSObject])?.first(where: {
                  (object($0, "modeNumber") as? NSNumber)?.intValue == number
              }) else { return }
        display.perform(selector, with: target)
    }

    static func setOrientation(_ degrees: Int, on id: CGDirectDisplayID) {
        typealias SetOrientation = @convention(c) (AnyObject, Selector, Int32) -> Void
        let selector = NSSelectorFromString("setOrientation:")
        guard let display = SystemDisplayControls.monitorPanelDisplay(id), display.responds(to: selector),
              let imp = display.method(for: selector) else { return }
        unsafeBitCast(imp, to: SetOrientation.self)(display, selector, Int32(degrees))
    }

    private static func object(_ target: NSObject, _ key: String) -> Any? {
        Has.has(target, key) ? target.value(forKey: key) : nil
    }

    private static func bool(_ target: NSObject, _ key: String) -> Bool {
        (object(target, key) as? NSNumber)?.boolValue ?? false
    }

    private static func mode(_ value: Any) -> Mode? {
        guard let mode = value as? NSObject,
              let number = (object(mode, "modeNumber") as? NSNumber)?.intValue,
              let width = (object(mode, "width") as? NSNumber)?.intValue,
              let height = (object(mode, "height") as? NSNumber)?.intValue else { return nil }
        let rate = (object(mode, "refreshRate") as? NSNumber)?.doubleValue ?? 0
        return Mode(
            id: number,
            width: width,
            height: height,
            isHiDPI: bool(mode, "isHiDPI"),
            refreshRate: rate,
            resolutionTitle: object(mode, "resolutionString") as? String ?? "\(width) × \(height)",
            rateTitle: object(mode, "refreshString") as? String
                ?? String(localized: "\(Int(rate.rounded())) Hz"),
            isUserVisible: object(mode, "isUserVisible") as? Bool ?? true
        )
    }

    // MARK: - Color profiles (ColorSync)

    struct ColorProfile: Identifiable, Hashable, Sendable {
        var id: URL { url }
        var url: URL
        var name: String
    }

    /// The profile the display uses now.
    static func currentProfile(of id: CGDirectDisplayID) -> ColorProfile? {
        guard let profile = ColorSyncProfileCreateWithDisplayID(id)?.takeRetainedValue(),
              let url = ColorSyncProfileGetURL(profile, nil)?.takeUnretainedValue() as URL? else { return nil }
        let name = ColorSyncProfileCopyDescriptionString(profile)?.takeRetainedValue() as String?
        return ColorProfile(url: url, name: name ?? url.deletingPathExtension().lastPathComponent)
    }

    /// RGB display profiles a user can pick, like System Settings' list: the generic ones plus
    /// this display's own. Other displays' calibrated profiles (in a `Displays` folder) are left
    /// out. Slow (reads every installed profile): call off the main actor.
    nonisolated static func availableProfiles(current: URL?) -> [ColorProfile] {
        final class Collector {
            var profiles: [ColorProfile] = []
        }
        let collector = Collector()
        let context = Unmanaged.passUnretained(collector).toOpaque()
        var seed: UInt32 = 0
        ColorSyncIterateInstalledProfiles({ info, context in
            guard let info = info as? [String: Any], let context else { return true }
            let collector = Unmanaged<Collector>.fromOpaque(context).takeUnretainedValue()
            guard info[kColorSyncProfileClass.takeUnretainedValue() as String] as? String
                    == kColorSyncSigDisplayClass.takeUnretainedValue() as String,
                  info[kColorSyncProfileColorSpace.takeUnretainedValue() as String] as? String
                    == kColorSyncSigRgbData.takeUnretainedValue() as String,
                  let url = info[kColorSyncProfileURL.takeUnretainedValue() as String] as? URL,
                  let name = info[kColorSyncProfileDescription.takeUnretainedValue() as String] as? String
            else { return true }
            collector.profiles.append(ColorProfile(url: url, name: name))
            return true
        }, &seed, context, nil)

        var seen = Set<URL>()
        return collector.profiles
            .filter { profile in
                let ownedByADisplay = profile.url.pathComponents.contains("Displays")
                return !ownedByADisplay || profile.url.standardizedFileURL == current?.standardizedFileURL
            }
            .filter { seen.insert($0.url.standardizedFileURL).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Makes `profile` the display's profile, as picking it in System Settings does.
    static func setProfile(_ profile: ColorProfile, on id: CGDirectDisplayID) {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return }
        let profiles = [kColorSyncDeviceDefaultProfileID.takeUnretainedValue() as String: profile.url as NSURL]
        _ = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass.takeUnretainedValue(),
                                             uuid, profiles as CFDictionary)
    }

    /// Posted (distributed) when a display's profile changes, from any app.
    static let profileChangedNotification =
        Notification.Name(kColorSyncDisplayDeviceProfilesNotification.takeUnretainedValue() as String)
}
