import AppKit
import CoreGraphics
import Observation

/// State of the Control Center–style Display panel. Read from the system on open and polled
/// while the panel is visible, so changes made elsewhere (brightness keys, System Settings) show up.
@MainActor
@Observable
final class DisplayPanelModel {
    struct Display: Identifiable, Equatable {
        var id: CGDirectDisplayID
        var name: String
        var activePreset: String?
        var presets: [SystemDisplayControls.Preset]
        /// nil: macOS can't change this display's brightness, the slider is shown disabled.
        var brightness: Float?
        var isBuiltIn: Bool
    }

    private(set) var displays: [Display] = []
    private(set) var darkMode = false
    private(set) var darkModeAuto = false
    private(set) var canSetDarkMode = false
    /// nil: unsupported, the button is shown disabled.
    private(set) var nightShift: Bool?
    private(set) var nightShiftSchedule: SystemDisplayControls.NightShiftSchedule = .none
    private(set) var trueTone: Bool?

    /// Reads everything up front, so the panel's very first frame already shows the real
    /// state instead of placeholders that then switch over in front of the user.
    init() {
        refresh()
    }

    /// Displays whose slider the user is dragging or scrolling right now. Polling must not
    /// move the knob under their finger.
    @ObservationIgnored private var interacting: Set<CGDirectDisplayID> = []

    /// Brightness the user asked for, and the value last written to the display. The ramp
    /// moves the display toward the target a little every frame, so the screen fades like
    /// it does under Control Center instead of jumping with each slider step.
    @ObservationIgnored private var targets: [CGDirectDisplayID: Float] = [:]
    @ObservationIgnored private var written: [CGDirectDisplayID: Float] = [:]
    @ObservationIgnored private var rampTask: Task<Void, Never>?
    /// A Dark Mode switch waiting for the panel to update before the theme changes.
    @ObservationIgnored private var darkModeSwitch: Task<Void, Never>?
    /// The system theme is crossfading.
    @ObservationIgnored private var darkModeSwitching = false
    @ObservationIgnored private var darkModeGeneration = 0
    /// The length of the button's own animation.
    private static let darkModeSwitchDelay: Duration = .milliseconds(150)
    private static let sunClickStep: Float = 0.1
    /// After a sun click the knob moves on its own, a bit quicker than the screen fade (~95%
    /// of the way in 0.17 s), as Control Center's knob does; the screen keeps fading behind it.
    private static let knobTimeConstant: Double = 0.055
    /// Displays whose knob glides to the target on its own (sun clicks) instead of jumping there.
    @ObservationIgnored private var knobFollowsRamp: Set<CGDirectDisplayID> = []

    /// Time constant of the fade: the gap to the target shrinks by ~63% in this time.
    private static let fadeTimeConstant: Double = 0.09
    private static let frame: Duration = .milliseconds(8)

    /// Full read: names and presets (MonitorPanel, slow) plus the live state. On open and
    /// when displays change, not on every poll.
    func refresh() {
        let ids = DisplayInspector.onlineDisplayIDs().value ?? []
        let active = ids.filter { CGDisplayIsActive($0) != 0 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let fresh = active.map { id -> Display in
            let info = SystemDisplayControls.panelInfo(for: id)
            return Display(id: id, name: info.name, activePreset: info.activePreset, presets: info.presets,
                           brightness: currentBrightness(id), isBuiltIn: CGDisplayIsBuiltin(id) != 0)
        }

        let ordered = ordered(fresh)
        if ordered != displays { displays = ordered }
        for display in fresh where display.brightness != nil {
            SystemDisplayControls.observeBrightness(of: display.id) { [weak self] value in
                self?.brightnessChanged(value, on: display.id)
            }
        }
        refreshToggles()
    }

    /// DisplayServices announced a new brightness (brightness keys, other apps). Applied at
    /// once, with no glide: Control Center's knob snaps to each key step too.
    private func brightnessChanged(_ value: Float, on id: CGDirectDisplayID) {
        guard !isBusy(id), let index = displays.firstIndex(where: { $0.id == id }),
              displays[index].brightness != value else { return }
        displays[index].brightness = value
    }

    /// The display whose menu bar the panel was opened from. Listed first.
    @ObservationIgnored private var frontDisplay: CGDirectDisplayID?

    /// The panel's display first, then the built-in panel, then the rest in system order.
    private func ordered(_ list: [Display]) -> [Display] {
        func rank(_ display: Display) -> Int {
            if display.id == frontDisplay { return 0 }
            return display.isBuiltIn ? 1 : 2
        }
        return list.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    /// Call when the panel opens, with the display it opened on.
    func setFrontDisplay(_ id: CGDirectDisplayID?) {
        frontDisplay = id
        let reordered = ordered(displays)
        if reordered != displays { displays = reordered }
    }

    /// Cheap poll while the panel is open, for the toggles and as a safety net for brightness
    /// (which normally arrives through `brightnessChanged` the moment it changes).
    func refreshLiveState() {
        for index in displays.indices {
            let id = displays[index].id
            guard !isBusy(id) else { continue }
            let value = SystemDisplayControls.brightness(of: id)
            if value != displays[index].brightness { displays[index].brightness = value }
        }
        refreshToggles()
    }

    private func refreshToggles() {
        // A switch the user just made is still on its way to the system.
        if darkModeSwitch == nil, !darkModeSwitching { set(\.darkMode, SystemDisplayControls.isDarkMode) }
        set(\.darkModeAuto, SystemDisplayControls.appearanceSwitchesAutomatically)
        set(\.canSetDarkMode, SystemDisplayControls.canSetDarkMode)
        let nightShiftStatus = SystemDisplayControls.nightShift
        set(\.nightShift, nightShiftStatus?.isOn)
        set(\.nightShiftSchedule, nightShiftStatus?.schedule ?? .none)
        set(\.trueTone, SystemDisplayControls.trueToneEnabled)
    }

    /// While busy, the knob shows the user's value, not the display's lagging one.
    private func isBusy(_ id: CGDirectDisplayID) -> Bool {
        interacting.contains(id) || targets[id] != nil
    }

    private func currentBrightness(_ id: CGDirectDisplayID) -> Float? {
        if isBusy(id), let shown = displays.first(where: { $0.id == id })?.brightness { return shown }
        return SystemDisplayControls.brightness(of: id)
    }

    /// Writes only on change, so polling doesn't invalidate the view every tick.
    private func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<DisplayPanelModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    func setInteracting(_ active: Bool, display id: CGDirectDisplayID) {
        if active { interacting.insert(id) } else { interacting.remove(id) }
    }

    /// Moves the knob at once (it is under the user's finger) and fades the display to `value`.
    func setBrightness(_ value: Float, of id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        let value = min(max(value, 0), 1)
        knobFollowsRamp.remove(id)
        fade(id, to: value, shownAt: index)
        displays[index].brightness = value
    }

    /// A click on a sun: a tenth up or down from where the fade is heading, so ten clicks go
    /// from full to off, as in Control Center. The knob slides there together with the screen.
    func stepBrightness(by steps: Float, of id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }),
              let current = targets[id] ?? displays[index].brightness else { return }
        knobFollowsRamp.insert(id)
        fade(id, to: min(max(current + steps * Self.sunClickStep, 0), 1), shownAt: index)
    }

    private func fade(_ id: CGDirectDisplayID, to value: Float, shownAt index: Int) {
        if written[id] == nil || targets[id] == nil {
            written[id] = SystemDisplayControls.brightness(of: id) ?? displays[index].brightness ?? value
        }
        targets[id] = value
        startRamp()
    }

    private func startRamp() {
        guard rampTask == nil else { return }
        rampTask = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled, let self, !self.targets.isEmpty {
                try? await Task.sleep(for: Self.frame)
                let now = ContinuousClock.now
                let dt = Double((now - last) / .seconds(1))
                last = now
                self.stepRamp(dt: dt)
            }
            self?.rampTask = nil
        }
    }

    private func stepRamp(dt: Double) {
        let blend = Float(1 - exp(-dt / Self.fadeTimeConstant))
        let knobBlend = Float(1 - exp(-dt / Self.knobTimeConstant))
        for id in knobFollowsRamp {
            guard let target = targets[id], let index = displays.firstIndex(where: { $0.id == id }),
                  let shown = displays[index].brightness, shown != target else { continue }
            var next = shown + (target - shown) * knobBlend
            if abs(target - next) < 0.001 { next = target }
            displays[index].brightness = next
        }
        for (id, target) in targets {
            let from = written[id] ?? target
            var next = from + (target - from) * blend
            if abs(target - next) < 0.001 { next = target }
            if next != from {
                SystemDisplayControls.setBrightness(next, of: id)
                written[id] = next
            }
            if next == target, !interacting.contains(id) {
                targets[id] = nil
                written[id] = nil
                knobFollowsRamp.remove(id)
            }
        }
    }

    /// Like Control Center, the button and its subtitle (and with them the panel's size) change
    /// first; the system theme crossfades in once that animation is over.
    func toggleDarkMode() {
        darkMode.toggle()
        guard darkModeSwitch == nil, !darkModeSwitching else { return }
        darkModeSwitch = Task { [weak self] in
            try? await Task.sleep(for: Self.darkModeSwitchDelay)
            self?.darkModeSwitch = nil
            self?.syncDarkMode()
        }
    }

    /// Brings the system theme to the button's state, one transition at a time: taps made
    /// during a crossfade are applied after it ends, not on top of it.
    private func syncDarkMode() {
        guard !darkModeSwitching, SystemDisplayControls.isDarkMode != darkMode else { return }
        darkModeSwitching = true
        darkModeGeneration += 1
        let generation = darkModeGeneration
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, darkModeSwitching, darkModeGeneration == generation else { return }
            darkModeSwitching = false
            syncDarkMode()
        }
        SystemDisplayControls.setDarkMode(darkMode, completion: finish)
        // In case the transition never reports back.
        Task { try? await Task.sleep(for: .seconds(2)); finish() }
    }

    func toggleNightShift() {
        guard let nightShift else { return }
        SystemDisplayControls.setNightShift(!nightShift)
        self.nightShift = !nightShift
    }

    func toggleTrueTone() {
        guard let trueTone else { return }
        SystemDisplayControls.setTrueTone(!trueTone)
        self.trueTone = !trueTone
    }

    func activate(_ preset: SystemDisplayControls.Preset, on id: CGDirectDisplayID) {
        SystemDisplayControls.activatePreset(preset, on: id)
        refresh()
    }

    static func openDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
