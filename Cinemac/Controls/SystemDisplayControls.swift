import AppKit
import CoreGraphics
import Darwin

/// Thin wrappers over the private frameworks Control Center's Display module uses.
/// Every entry point checks that the symbol / selector exists first, so a future macOS that
/// drops one makes that control unavailable instead of crashing.
enum SystemDisplayControls {
    // MARK: - Brightness (DisplayServices)

    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CanChangeBrightness = @convention(c) (CGDirectDisplayID) -> Bool

    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as _: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private static let getBrightnessFn = symbol(displayServices, "DisplayServicesGetBrightness", as: GetBrightness.self)
    private static let setBrightnessFn = symbol(displayServices, "DisplayServicesSetBrightness", as: SetBrightness.self)
    private static let canChangeBrightnessFn = symbol(displayServices, "DisplayServicesCanChangeBrightness", as: CanChangeBrightness.self)

    /// 0…1, or nil when macOS can't drive this display's brightness (most external monitors).
    static func brightness(of display: CGDirectDisplayID) -> Float? {
        guard let canChangeBrightnessFn, canChangeBrightnessFn(display),
              let getBrightnessFn else { return nil }
        var value: Float = 0
        guard getBrightnessFn(display, &value) == 0 else { return nil }
        return value
    }

    static func setBrightness(_ value: Float, of display: CGDirectDisplayID) {
        _ = setBrightnessFn?(display, min(max(value, 0), 1))
    }

    private typealias RegisterBrightness = @convention(c) (CGDirectDisplayID, UnsafeRawPointer?, CFNotificationCallback) -> Int32
    private static let registerBrightnessFn = symbol(displayServices, "DisplayServicesRegisterForBrightnessChangeNotifications", as: RegisterBrightness.self)

    /// Handlers per display, keyed by owner (the panel, the Settings window), so each owner
    /// replaces only its own handler.
    private static var brightnessHandlers: [CGDirectDisplayID: [String: (Float) -> Void]] = [:]

    /// Calls `handler` on the main thread whenever this display's brightness changes, from any
    /// source (brightness keys, Control Center, other apps, us), as soon as DisplayServices
    /// announces it. Replaces `owner`'s earlier handler for the display; lasts until
    /// `stopObservingBrightness(owner:)`.
    static func observeBrightness(of display: CGDirectDisplayID, owner: String = "panel",
                                  _ handler: @escaping (Float) -> Void) {
        let firstTime = brightnessHandlers[display] == nil
        brightnessHandlers[display, default: [:]][owner] = handler
        guard firstTime, let registerBrightnessFn else { return }
        // The C callback can't capture: the display ID travels as the observer pointer.
        _ = registerBrightnessFn(display, UnsafeRawPointer(bitPattern: UInt(display))) { _, observer, _, _, userInfo in
            guard let observer,
                  let info = userInfo as? [String: Any],
                  let value = (info["value"] as? NSNumber)?.floatValue else { return }
            let id = CGDirectDisplayID(truncatingIfNeeded: UInt(bitPattern: observer))
            let deliver: @Sendable () -> Void = {
                MainActor.assumeIsolated {
                    let handlers = SystemDisplayControls.brightnessHandlers[id] ?? [:]
                    for handler in handlers.values { handler(value) }
                }
            }
            if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
        }
    }

    static func stopObservingBrightness(owner: String) {
        for display in brightnessHandlers.keys {
            brightnessHandlers[display]?[owner] = nil
        }
    }

    // MARK: - Automatic brightness (DisplayServices)

    private typealias HasAmbientLight = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetAmbientLight = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Bool>) -> Int32
    private typealias SetAmbientLight = @convention(c) (CGDirectDisplayID, Bool) -> Int32

    private static let hasAmbientLightFn = symbol(displayServices, "DisplayServicesHasAmbientLightCompensation", as: HasAmbientLight.self)
    private static let getAmbientLightFn = symbol(displayServices, "DisplayServicesAmbientLightCompensationEnabled", as: GetAmbientLight.self)
    private static let setAmbientLightFn = symbol(displayServices, "DisplayServicesEnableAmbientLightCompensation", as: SetAmbientLight.self)

    /// "Automatically adjust brightness"; nil when the display has no light sensor.
    static func autoBrightness(of display: CGDirectDisplayID) -> Bool? {
        guard let hasAmbientLightFn, hasAmbientLightFn(display), let getAmbientLightFn,
              setAmbientLightFn != nil else { return nil }
        var enabled = false
        guard getAmbientLightFn(display, &enabled) == 0 else { return nil }
        return enabled
    }

    static func setAutoBrightness(_ enabled: Bool, of display: CGDirectDisplayID) {
        _ = setAmbientLightFn?(display, enabled)
    }

    // MARK: - Dark Mode (SkyLight)

    private typealias GetTheme = @convention(c) () -> Bool
    private typealias SetTheme = @convention(c) (Bool) -> Void

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let getThemeFn = symbol(skyLight, "SLSGetAppearanceThemeLegacy", as: GetTheme.self)
    private static let setThemeFn = symbol(skyLight, "SLSSetAppearanceThemeLegacy", as: SetTheme.self)

    /// `SLSSetAppearanceThemeNotifying(theme, notify)`: theme 0 is light, 1 dark.
    /// `SLSSetAppearanceThemeLegacy` is this same call with notify = true.
    private typealias SetThemeNotifying = @convention(c) (Int32, Bool) -> Void
    private static let setThemeNotifyingFn = symbol(skyLight, "SLSSetAppearanceThemeNotifying", as: SetThemeNotifying.self)

    static var isDarkMode: Bool {
        if let getThemeFn { return getThemeFn() }
        return globalPreference("AppleInterfaceStyle") as? String == "Dark"
    }

    /// The "Auto" appearance setting.
    static var appearanceSwitchesAutomatically: Bool {
        globalPreference("AppleInterfaceStyleSwitchesAutomatically") as? Bool ?? false
    }

    static var canSetDarkMode: Bool { setThemeFn != nil }

    /// Switches the system appearance the way Control Center does: AppKit's private
    /// `NSGlobalPreferenceTransition` snapshots the screen, SkyLight changes the theme without
    /// its own notification, and the transition posts one coordinated notification and fades
    /// from the snapshot once apps have redrawn. `completion` runs on the main thread when the
    /// fade is done. Falls back to an instant switch.
    static func setDarkMode(_ dark: Bool, completion: @escaping @MainActor () -> Void) {
        let snapshotSelector = NSSelectorFromString("transition")
        let postSelector = NSSelectorFromString("postChangeNotification:completionHandler:")
        guard let setThemeNotifyingFn,
              let transitionClass = NSClassFromString("NSGlobalPreferenceTransition") as? NSObject.Type,
              transitionClass.responds(to: snapshotSelector),
              let transition = transitionClass.perform(snapshotSelector)?.takeUnretainedValue() as? NSObject,
              transition.responds(to: postSelector),
              let postImp = transition.method(for: postSelector) else {
            setThemeFn?(dark)
            completion()
            return
        }
        setThemeNotifyingFn(dark ? 1 : 0, false)
        typealias Post = @convention(c) (AnyObject, Selector, UInt64, AnyObject?) -> Void
        let done: @convention(block) () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
        unsafeBitCast(postImp, to: Post.self)(transition, postSelector, 0, unsafeBitCast(done, to: AnyObject.self))
    }

    private static func globalPreference(_ key: String) -> Any? {
        CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication,
                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    // MARK: - Night Shift / True Tone (CoreBrightness)

    private static let coreBrightness: Bool =
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY) != nil

    private static func make(_ className: String) -> NSObject? {
        guard coreBrightness, let type = NSClassFromString(className) as? NSObject.Type else { return nil }
        return type.init()
    }

    private static let blueLight = make("CBBlueLightClient")
    private static let trueTone = make("CBTrueToneClient")

    enum NightShiftSchedule: Equatable {
        case none
        case sunsetToSunrise
        /// Minutes after midnight.
        case custom(from: Int, to: Int)
    }

    struct NightShiftStatus: Equatable {
        var isOn: Bool
        var schedule: NightShiftSchedule
    }

    /// Night Shift's state and schedule; nil when unsupported.
    static var nightShift: NightShiftStatus? {
        typealias GetStatus = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer) -> Bool
        let selector = NSSelectorFromString("getBlueLightStatus:")
        guard let blueLight, blueLight.responds(to: selector),
              let imp = blueLight.method(for: selector) else { return nil }
        // StatusData { BOOL active; BOOL enabled; BOOL sunSchedulePermitted; int mode;
        // { int hour, minute } from, to; uint64 disableFlags; BOOL available; }.
        // Oversized buffer: the struct has grown before and only its first bytes are read.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 128, alignment: 8)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 128)
        guard unsafeBitCast(imp, to: GetStatus.self)(blueLight, selector, buffer) else { return nil }
        func int(_ offset: Int) -> Int { Int(buffer.load(fromByteOffset: offset, as: Int32.self)) }
        let schedule: NightShiftSchedule = switch int(4) {
        case 1: .sunsetToSunrise
        case 2: .custom(from: int(8) * 60 + int(12), to: int(16) * 60 + int(20))
        default: .none
        }
        return NightShiftStatus(isOn: buffer.load(fromByteOffset: 1, as: UInt8.self) != 0, schedule: schedule)
    }

    static func setNightShift(_ on: Bool) {
        callSetEnabled(blueLight, on)
    }

    /// True Tone is on; nil when this Mac / display has no True Tone.
    static var trueToneEnabled: Bool? {
        guard let trueTone,
              trueTone.responds(to: NSSelectorFromString("supported")),
              trueTone.responds(to: NSSelectorFromString("enabled")),
              trueTone.value(forKey: "supported") as? Bool == true else { return nil }
        if trueTone.responds(to: NSSelectorFromString("available")),
           trueTone.value(forKey: "available") as? Bool == false { return nil }
        return trueTone.value(forKey: "enabled") as? Bool
    }

    static func setTrueTone(_ on: Bool) {
        callSetEnabled(trueTone, on)
    }

    private static func callSetEnabled(_ object: NSObject?, _ on: Bool) {
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool) -> Bool
        let selector = NSSelectorFromString("setEnabled:")
        guard let object, object.responds(to: selector), let imp = object.method(for: selector) else { return }
        _ = unsafeBitCast(imp, to: SetEnabled.self)(object, selector, on)
    }

    // MARK: - Names and presets (MonitorPanel)

    private static let monitorPanel: Bool =
        dlopen("/System/Library/PrivateFrameworks/MonitorPanel.framework/MonitorPanel", RTLD_LAZY) != nil

    struct Preset: Identifiable, Equatable {
        var id: Int
        var name: String
    }

    struct PanelInfo {
        var name: String
        var activePreset: String?
        var presets: [Preset]
    }

    static func has(_ object: NSObject, _ name: String) -> Bool {
        object.responds(to: NSSelectorFromString(name))
    }

    private static func monitorPanelDisplays() -> [NSObject] {
        guard monitorPanel, let type = NSClassFromString("MPDisplayMgr") as? NSObject.Type else { return [] }
        let manager = type.init()
        guard has(manager, "displays") else { return [] }
        return manager.value(forKey: "displays") as? [NSObject] ?? []
    }

    /// A fresh `MPDisplay` for this display: its properties are a snapshot taken when it is made.
    static func monitorPanelDisplay(_ id: CGDirectDisplayID) -> NSObject? {
        monitorPanelDisplays().first { display in
            has(display, "displayID") && (display.value(forKey: "displayID") as? NSNumber)?.uint32Value == id
        }
    }

    /// The name and color presets Control Center shows for a display. Names fall back to `NSScreen`.
    static func panelInfo(for id: CGDirectDisplayID) -> PanelInfo {
        let fallbackName = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName ?? String(localized: "Display")

        guard let display = monitorPanelDisplay(id) else {
            return PanelInfo(name: fallbackName, activePreset: nil, presets: [])
        }
        let name = has(display, "displayName") ? display.value(forKey: "displayName") as? String : nil
        var info = PanelInfo(name: name ?? fallbackName, activePreset: nil, presets: [])

        guard has(display, "hasPresets"), display.value(forKey: "hasPresets") as? Bool == true else { return info }
        if has(display, "activePreset"), let active = display.value(forKey: "activePreset") as? NSObject,
           has(active, "presetName") {
            info.activePreset = active.value(forKey: "presetName") as? String
        }
        if has(display, "presets"), let presets = display.value(forKey: "presets") as? [NSObject] {
            info.presets = presets.enumerated().compactMap { index, preset in
                guard has(preset, "presetName"), has(preset, "isValid"),
                      preset.value(forKey: "isValid") as? Bool == true,
                      let name = preset.value(forKey: "presetName") as? String else { return nil }
                return Preset(id: index, name: name)
            }
        }
        return info
    }

    static func activatePreset(_ preset: Preset, on id: CGDirectDisplayID) {
        let selector = NSSelectorFromString("setActivePreset:")
        guard let display = monitorPanelDisplay(id), display.responds(to: selector),
              has(display, "presets"),
              let presets = display.value(forKey: "presets") as? [NSObject],
              presets.indices.contains(preset.id) else { return }
        display.perform(selector, with: presets[preset.id])
    }
}
