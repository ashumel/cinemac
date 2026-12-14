import AppKit
import Observation

/// State of Settings → Displays: every active display for the strip at the top, and the
/// settings of the selected one. Re-read whenever the configuration, the color profile or the
/// brightness changes, from here or from anywhere else.
@MainActor
@Observable
final class DisplaySettingsModel {
    typealias Mode = DisplayConfiguration.Mode
    typealias ColorProfile = DisplayConfiguration.ColorProfile

    /// One display in the strip at the top.
    struct DisplayItem: Identifiable, Equatable {
        var id: CGDirectDisplayID
        var name: String
        var isBuiltIn: Bool
        var isMain: Bool
        /// Global position and size in points, origin at the main display's top left.
        var bounds: CGRect
        var enclosure: NSImage?
        var screenRect: CGRect
        var wallpaper: NSImage?
    }

    /// One size, as a thumbnail or a list entry.
    struct ResolutionOption: Identifiable, Equatable {
        var id: String { title }
        var title: String
        var mode: Mode
        var isDefault: Bool
    }

    enum Usage: Hashable {
        case main
        case extended
        case mirror(CGDirectDisplayID)
    }

    enum Rotation: Int, CaseIterable, Identifiable {
        case standard = 0, degrees90 = 90, degrees180 = 180, degrees270 = 270
        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .standard: "Standard"
            case .degrees90: "90°"
            case .degrees180: "180°"
            case .degrees270: "270°"
            }
        }
    }

    /// A rotation waiting for the user to keep it; reverted on its own when time runs out.
    struct PendingRotation: Equatable {
        var display: CGDirectDisplayID
        var previous: Rotation
        var secondsLeft: Int
    }

    static let rotationConfirmationSeconds = 15
    private static let brightnessOwner = "settings"

    private(set) var displays: [DisplayItem] = []
    /// The display whose settings are shown. Stays put across refreshes while it is connected.
    private(set) var selectedID: CGDirectDisplayID = CGMainDisplayID()
    private(set) var snapshot: DisplayConfiguration.Snapshot?
    private(set) var thumbnails: [ResolutionOption] = []
    private(set) var allResolutions: [ResolutionOption] = []
    private(set) var rates: [Mode] = []
    private(set) var profiles: [ColorProfile] = []
    private(set) var currentProfile: ColorProfile?
    private(set) var presets: [SystemDisplayControls.Preset] = []
    private(set) var activePreset: String?
    /// nil: macOS can't change this display's brightness; the row is hidden.
    private(set) var brightness: Float?
    /// nil: no light sensor.
    private(set) var autoBrightness: Bool?
    /// nil: no True Tone (shown for the built-in display only).
    private(set) var trueTone: Bool?
    private(set) var pendingRotation: PendingRotation?

    // MARK: HiDPI and the CoreGraphics resolution list (external displays)

    /// The selected external display's modes and Sharp Text state; nil for the built-in display
    /// and for displays with real HiDPI modes of their own, which keep MonitorPanel's picker.
    var modeState: ModeState?
    /// Add Sizes… or Restore is running (password prompt, file write, reconnect).
    var hiDPIBusy = false
    var betterDisplayRunning = false
    var hiDPIError: String?
    /// The selected display's name: nil when it can't be renamed (built-in, virtual, Sidecar, AirPlay).
    var nameState: NameState?
    /// A name is being written (password prompt).
    var nameBusy = false
    var nameError: String?
    let modeSetter = DisplayModeSetter()

    @ObservationIgnored let eventLog: DisplayEventLog?
    @ObservationIgnored let writer: any PrivilegedFileWriter
    @ObservationIgnored let names: DisplayNameService
    @ObservationIgnored private var reconfigurationToken: Int?
    @ObservationIgnored private var debouncer: ReconfigurationDebouncer?

    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var profilesTask: Task<Void, Never>?
    @ObservationIgnored private var rotationTask: Task<Void, Never>?

    init(eventLog: DisplayEventLog? = nil, writer: any PrivilegedFileWriter = AppleScriptPrivilegedWriter()) {
        self.eventLog = eventLog
        self.writer = writer
        names = DisplayNameService(writer: writer) { [weak eventLog] in eventLog?.note($0) }
        modeSetter.log = { [weak eventLog] in eventLog?.note($0) }
        modeSetter.didChange = { [weak self] in self?.refresh() }
        refresh()
    }

    // MARK: - Lifecycle

    /// While the tab is on screen: follow changes made by us, System Settings or anyone else.
    func start() {
        guard observers.isEmpty else { return }
        // Mode changes from anywhere (System Settings, BetterDisplay): Task 002's debounced
        // reconfiguration handling, then one re-read.
        let debouncer = ReconfigurationDebouncer(debounce: DisplayStatusModel.debounce,
                                                 maxWait: DisplayStatusModel.maxConfigurationWait) { [weak self] in
            self?.refresh()
        }
        self.debouncer = debouncer
        reconfigurationToken = eventLog?.onReconfiguration { [weak debouncer] display, flags in
            debouncer?.handle(display: display, flags: flags)
        }
        observe(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification, debounced: true)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didLaunchApplicationNotification)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didTerminateApplicationNotification)
        observe(DistributedNotificationCenter.default(), DisplayConfiguration.profileChangedNotification)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)
        // Coming back from System Settings or Control Center (True Tone, automatic brightness).
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification)
        refresh()
    }

    func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        if let reconfigurationToken { eventLog?.removeReconfigurationHandler(reconfigurationToken) }
        reconfigurationToken = nil
        debouncer?.cancel()
        debouncer = nil
        SystemDisplayControls.stopObservingBrightness(owner: Self.brightnessOwner)
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, debounced: Bool = false) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if debounced, let debouncer = self?.debouncer {
                    debouncer.schedule()
                } else {
                    self?.refresh()
                }
            }
        }
        observers.append((center, token))
    }

    func select(_ id: CGDirectDisplayID) {
        guard id != selectedID else { return }
        selectedID = id
        refresh()
    }

    func refresh() {
        let ids = DisplayArrangement.activeDisplays()
        let items = ids.map { Self.item(for: $0, names: names) }
            // Left to right as arranged, like System Settings' strip.
            .sorted { $0.bounds.minX != $1.bounds.minX ? $0.bounds.minX < $1.bounds.minX : $0.bounds.minY < $1.bounds.minY }
        if items != displays { displays = items }
        if !ids.contains(selectedID) { selectedID = CGMainDisplayID() }

        let snapshot = DisplayConfiguration.snapshot(of: selectedID)
        self.snapshot = snapshot
        if let snapshot {
            thumbnails = Self.options(snapshot.thumbnailTitles.reversed(), in: snapshot)
            allResolutions = Self.options(snapshot.allTitles, in: snapshot)
            rates = Self.rates(in: snapshot)
        } else {
            thumbnails = []
            allResolutions = []
            rates = []
        }

        let panel = SystemDisplayControls.panelInfo(for: selectedID)
        presets = panel.presets
        activePreset = panel.activePreset
        brightness = SystemDisplayControls.brightness(of: selectedID)
        autoBrightness = SystemDisplayControls.autoBrightness(of: selectedID)
        trueTone = CGDisplayIsBuiltin(selectedID) != 0 ? SystemDisplayControls.trueToneEnabled : nil
        if brightness != nil {
            let id = selectedID
            SystemDisplayControls.observeBrightness(of: id, owner: Self.brightnessOwner) { [weak self] value in
                guard let self, self.selectedID == id, self.brightness != value else { return }
                self.brightness = value
            }
        }

        let profile = DisplayConfiguration.currentProfile(of: selectedID)
        if profile != currentProfile { currentProfile = profile }
        loadProfiles()
        refreshModes()
        refreshName()
    }

    private static func item(for id: CGDirectDisplayID, names: DisplayNameService) -> DisplayItem {
        let snapshot = DisplayConfiguration.snapshot(of: id)
        let isBuiltIn = CGDisplayIsBuiltin(id) != 0
        return DisplayItem(
            id: id,
            // A custom name shows here at once, even before macOS picks it up on reconnect.
            name: isBuiltIn ? String(localized: "Built-in")
                : names.displayName(for: id, fallback: snapshot?.name ?? String(localized: "Display")),
            isBuiltIn: isBuiltIn,
            isMain: CGDisplayIsMain(id) != 0,
            bounds: CGDisplayBounds(id),
            enclosure: snapshot?.enclosure,
            screenRect: snapshot?.screenRect ?? .zero,
            wallpaper: wallpaper(for: id)
        )
    }

    // MARK: - Lists

    /// Turns MonitorPanel's size titles into modes. Several modes share a title (rates, and a
    /// HiDPI and a plain mode of one size): the current one wins, then a visible one, then one
    /// with the current rate, then the fastest.
    private static func options(_ titles: [String], in snapshot: DisplayConfiguration.Snapshot) -> [ResolutionOption] {
        let current = snapshot.current
        return titles.compactMap { title in
            let matches = snapshot.modes.filter { $0.resolutionTitle == title }
            let mode = matches.first { $0.id == current.id }
                ?? matches.first { $0.isUserVisible && $0.isHiDPI == current.isHiDPI && $0.rateTitle == current.rateTitle }
                ?? matches.filter(\.isUserVisible).max { $0.refreshRate < $1.refreshRate }
                ?? matches.max { $0.refreshRate < $1.refreshRate }
            guard let mode else { return nil }
            return ResolutionOption(title: title, mode: mode,
                                    isDefault: snapshot.defaultMode?.resolutionTitle == title)
        }
    }

    /// Refresh rates available at the current size, fastest first, one per title.
    private static func rates(in snapshot: DisplayConfiguration.Snapshot) -> [Mode] {
        var seen = Set<String>()
        return snapshot.modes
            .filter { $0.sameResolution(as: snapshot.current) && ($0.isUserVisible || $0.id == snapshot.current.id) }
            .sorted { $0.refreshRate > $1.refreshRate }
            .filter { seen.insert($0.rateTitle).inserted }
    }

    private func loadProfiles() {
        profilesTask?.cancel()
        let current = currentProfile?.url
        profilesTask = Task { [weak self] in
            let list = await Task.detached(priority: .userInitiated) {
                DisplayConfiguration.availableProfiles(current: current)
            }.value
            guard !Task.isCancelled, let self else { return }
            var all = list
            if let current = self.currentProfile, !all.contains(where: { $0.url == current.url }) {
                all.insert(current, at: 0)
            }
            if all != self.profiles { self.profiles = all }
        }
    }

    // MARK: - Reading for the view

    var selectedDisplay: DisplayItem? { displays.first { $0.id == selectedID } }

    var currentResolutionTitle: String? { snapshot?.current.resolutionTitle }

    var isDefaultResolution: Bool { snapshot?.inDefaultMode ?? true }

    var rotation: Rotation {
        Rotation(rawValue: snapshot?.orientation ?? 0) ?? .standard
    }

    /// Rotation is offered for external displays only, as in System Settings.
    var canRotate: Bool {
        guard let snapshot else { return false }
        return snapshot.canChangeOrientation && !snapshot.isBuiltIn
    }

    var usage: Usage {
        let master = CGDisplayMirrorsDisplay(selectedID)
        if master != kCGNullDirectDisplay { return .mirror(master) }
        return CGDisplayIsMain(selectedID) != 0 ? .main : .extended
    }

    /// Displays placed on their own (not mirroring another), for the Arrange sheet.
    var arrangeableDisplays: [DisplayItem] {
        displays.filter { CGDisplayMirrorsDisplay($0.id) == kCGNullDirectDisplay }
    }

    /// Displays the selected one can mirror.
    var mirrorTargets: [DisplayItem] {
        displays.filter { $0.id != selectedID && CGDisplayMirrorsDisplay($0.id) == kCGNullDirectDisplay }
    }

    // MARK: - Changes

    func selectResolution(_ option: ResolutionOption) {
        guard let snapshot else { return }
        // Keep the current rate when the new size has it.
        let sameRate = snapshot.modes.first {
            $0.sameResolution(as: option.mode) && $0.rateTitle == snapshot.current.rateTitle
        }
        DisplayConfiguration.setMode((sameRate ?? option.mode).id, on: selectedID)
        refresh()
    }

    func selectRate(_ modeID: Mode.ID) {
        DisplayConfiguration.setMode(modeID, on: selectedID)
        refresh()
    }

    func selectProfile(_ url: URL) {
        guard let profile = profiles.first(where: { $0.url == url }) else { return }
        DisplayConfiguration.setProfile(profile, on: selectedID)
        currentProfile = profile
    }

    func selectPreset(named name: String) {
        guard let preset = presets.first(where: { $0.name == name }) else { return }
        SystemDisplayControls.activatePreset(preset, on: selectedID)
        refresh()
    }

    func setBrightness(_ value: Float) {
        brightness = value
        SystemDisplayControls.setBrightness(value, of: selectedID)
    }

    func setAutoBrightness(_ enabled: Bool) {
        SystemDisplayControls.setAutoBrightness(enabled, of: selectedID)
        autoBrightness = SystemDisplayControls.autoBrightness(of: selectedID)
    }

    func setTrueTone(_ enabled: Bool) {
        SystemDisplayControls.setTrueTone(enabled)
        trueTone = SystemDisplayControls.trueToneEnabled
    }

    func setUsage(_ usage: Usage) {
        let id = selectedID
        switch usage {
        case .main:
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay { DisplayArrangement.stopMirroring(id) }
            DisplayArrangement.makeMain(id)
        case .extended:
            if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
                DisplayArrangement.stopMirroring(id)
            } else if CGDisplayIsMain(id) != 0, let other = mirrorTargets.first {
                // Extended means "not main": hand the menu bar to another display.
                DisplayArrangement.makeMain(other.id)
            }
        case .mirror(let master):
            DisplayArrangement.mirror(id, of: master)
        }
        refresh()
    }

    /// New top-left origins from the Arrange sheet, shifted so the main display stays at (0, 0).
    func applyArrangement(_ frames: [CGDirectDisplayID: CGRect]) {
        let main = displays.first(where: \.isMain)?.id ?? CGMainDisplayID()
        let shift = frames[main]?.origin ?? .zero
        let origins = frames.mapValues { CGPoint(x: $0.minX - shift.x, y: $0.minY - shift.y) }
        let changed = displays.contains { item in
            origins[item.id].map { $0 != item.bounds.origin } ?? false
        }
        guard changed else { return }
        DisplayArrangement.setOrigins(origins)
        refresh()
    }

    /// Rotates now and asks the user to keep it: a rotated screen can be hard to use, so it
    /// goes back on its own unless confirmed, as System Settings does.
    func selectRotation(_ rotation: Rotation) {
        let id = selectedID
        let previous = pendingRotation?.previous ?? self.rotation
        guard rotation != self.rotation else { return }
        DisplayConfiguration.setOrientation(rotation.rawValue, on: id)
        refresh()
        guard rotation != previous else {
            keepRotation()
            return
        }
        pendingRotation = PendingRotation(display: id, previous: previous,
                                          secondsLeft: Self.rotationConfirmationSeconds)
        rotationTask?.cancel()
        rotationTask = Task { [weak self] in
            for _ in 0..<Self.rotationConfirmationSeconds {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.pendingRotation?.secondsLeft -= 1
            }
            self?.revertRotation()
        }
    }

    func keepRotation() {
        rotationTask?.cancel()
        pendingRotation = nil
    }

    func revertRotation() {
        rotationTask?.cancel()
        guard let pending = pendingRotation else { return }
        pendingRotation = nil
        DisplayConfiguration.setOrientation(pending.previous.rawValue, on: pending.display)
        refresh()
    }

    /// The ? button: macOS User Guide's topics about display settings.
    static func openHelp() {
        NSHelpManager.shared.find(String(localized: "Displays settings"),
                                  inBook: NSHelpManager.BookName("com.apple.machelp"))
    }

    // MARK: - Wallpaper

    private static func wallpaper(for id: CGDirectDisplayID) -> NSImage? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id
              }),
              let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        return NSImage(contentsOf: url)
    }
}
