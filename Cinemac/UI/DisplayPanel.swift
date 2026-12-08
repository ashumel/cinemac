import AppKit
import SwiftUI

/// Control Center's Display module, measured from a screenshot of the real one (macOS 26), in points.
enum PanelMetrics {
    static let width: CGFloat = 308
    /// Left / right margin of text, dividers and sliders.
    static let inset: CGFloat = 14
    static let buttonDiameter: CGFloat = 36
    /// Height of a slider row; its center is what the measurements refer to.
    static let sliderRowHeight: CGFloat = 24
    static let rowHeight: CGFloat = 26
}

/// Control Center's fonts. Sizes and weights were fitted to the widths of the real labels.
enum PanelFont {
    static let displayName = Font.system(size: 13, weight: .semibold)
    static let preset = Font.system(size: 11)
    static let buttonTitle = Font.system(size: 11, weight: .semibold)
    static let buttonSubtitle = Font.system(size: 11)
    static let row = Font.system(size: 13)
}

/// The panel shown when the Cinemac menu-bar icon is clicked: a copy of Control Center's
/// Display module, followed by Cinemac's own actions.
struct DisplayPanel<Extras: View>: View {
    let model: DisplayPanelModel
    @ViewBuilder var extras: Extras

    /// The display whose preset list is open. One at a time, like Control Center.
    @State private var expanded: CGDirectDisplayID?

    /// Pins the first display instead of following the pointer (for previews and renders).
    private let pinnedFront: CGDirectDisplayID?

    /// `expanded`: a display whose preset list starts open. `front`: the display listed first;
    /// nil follows the pointer. Both are for previews and renders.
    init(model: DisplayPanelModel, expanded: CGDirectDisplayID? = nil, front: CGDirectDisplayID? = nil,
         @ViewBuilder extras: () -> Extras) {
        self.model = model
        self.extras = extras()
        self.pinnedFront = front
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        main
        .frame(width: PanelMetrics.width)
        .onAppear {
            // The icon was just clicked, so the pointer is on the display whose menu bar
            // opened the panel: list that display first.
            model.setFrontDisplay(pinnedFront ?? Self.displayUnderPointer())
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            // Also on every reopen, in case the panel's view is kept between openings.
            model.setFrontDisplay(pinnedFront ?? Self.displayUnderPointer())
        }
        .task {
            // Full read once per opening, then a cheap poll while visible: brightness keys,
            // System Settings and schedules change things too.
            model.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                model.refreshLiveState()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            model.refresh()
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.displays.enumerated()), id: \.element.id) { index, display in
                DisplaySection(display: display, model: model, isExpanded: expanded == display.id) {
                    withAnimation(.smooth(duration: 0.3)) {
                        expanded = expanded == display.id ? nil : display.id
                    }
                }
                // 12 pt above the first header, 5 pt between a slider row and the next header.
                .padding(.top, index == 0 ? 12 : 5)
            }

            HStack(alignment: .top, spacing: 0) {
                RoundToggle(
                    title: "Dark Mode",
                    subtitle: darkModeSubtitle,
                    isOn: model.darkMode,
                    isEnabled: model.canSetDarkMode,
                    symbol: model.darkMode ? "appearance.darkmode" : "appearance.lightmode",
                    fallbackSymbol: "circle.lefthalf.filled",
                    onColor: .white,
                    onGlyphColor: .black,
                    action: model.toggleDarkMode
                )
                RoundToggle(
                    title: "Night Shift",
                    subtitle: nightShiftSubtitle,
                    isOn: model.nightShift ?? false,
                    isEnabled: model.nightShift != nil,
                    symbol: "nightshift",
                    fallbackSymbol: "moon.circle",
                    onColor: .nightShift,
                    action: model.toggleNightShift
                )
                RoundToggle(
                    title: "True Tone",
                    subtitle: onOff(model.trueTone),
                    isOn: model.trueTone ?? false,
                    isEnabled: model.trueTone != nil,
                    symbol: "truetone",
                    fallbackSymbol: "sun.max",
                    onColor: .trueTone,
                    action: model.toggleTrueTone
                )
            }
            .padding(.horizontal, 2)
            .padding(.top, 11)

            PanelDivider()
                .padding(.top, 7)

            PanelRow("Display Settings…") {
                DisplayPanelModel.openDisplaySettings()
            }

            extras
        }
        .padding(.bottom, 4)
    }

    private static func displayUnderPointer() -> CGDirectDisplayID? {
        let point = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
        return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    // Subtitles use Control Center's own strings (ControlCenter.app's Display.loctable).

    /// With Appearance set to Auto, a manual switch holds until the next automatic one.
    private var darkModeSubtitle: LocalizedStringKey {
        switch (model.darkModeAuto, model.darkMode) {
        case (true, true): "On Until Tomorrow"
        case (true, false): "Off Until Later"
        case (false, true): "On"
        case (false, false): "Off"
        }
    }

    /// Says until when the current state holds, from Night Shift's schedule.
    private var nightShiftSubtitle: LocalizedStringKey {
        guard let isOn = model.nightShift else { return "Off" }
        switch model.nightShiftSchedule {
        case .none:
            // Without a schedule, turning Night Shift on manually lasts until tomorrow.
            return isOn ? "On Until Tomorrow" : "Off"
        case .sunsetToSunrise:
            return isOn ? "On Until Sunrise" : "Off Until Sunset"
        case let .custom(from, to):
            // The state changes next at the schedule's end if on, at its start if off.
            let now = Calendar.current.dateComponents([.hour, .minute], from: .now)
            let minutes = (now.hour ?? 0) * 60 + (now.minute ?? 0)
            let today = (isOn ? to : from) > minutes
            switch (isOn, today) {
            case (true, true): return "On Until Later Today"
            case (true, false): return "On Until Tomorrow"
            case (false, true): return "Off Until Later Today"
            case (false, false): return "Off Until Tomorrow"
            }
        }
    }

    private func onOff(_ value: Bool?) -> LocalizedStringKey {
        value == true ? "On" : "Off"
    }
}

// MARK: - Display section

private struct DisplaySection: View {
    let display: DisplayPanelModel.Display
    let model: DisplayPanelModel
    let isExpanded: Bool
    let togglePresets: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 4) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(display.name)
                        .font(PanelFont.displayName)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        // A name without a preset line sits centered in a 21 pt header, so it
                        // lands lower than one with a preset line, as in Control Center.
                        .frame(height: display.activePreset == nil ? 21 : 16)
                    if let preset = display.activePreset {
                        Text(preset)
                            .font(PanelFont.preset)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(height: 14)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if !display.presets.isEmpty {
                    // 12 pt regular: matches Control Center's chevron pixel for pixel.
                    // Turns to point down while the list is open, as in Control Center.
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if !display.presets.isEmpty { togglePresets() }
            }
            .padding(.horizontal, PanelMetrics.inset)

            if isExpanded {
                PresetMenu(display: display, model: model)
                    .padding(.top, 7)
                    .transition(.opacity)
            }

            BrightnessSlider(display: display, model: model)
                .padding(.top, isExpanded ? 6 : 5)
        }
    }
}

// MARK: - Brightness slider

/// The system slider (Liquid Glass knob, accent fill) between Control Center's two suns.
/// Two-finger swipes on the trackpad over the row move it without clicking, like Control
/// Center. The sun at an end bounces once when the slider reaches that end. A display macOS
/// can't dim shows Control Center's empty track with no knob.
private struct BrightnessSlider: View {
    let display: DisplayPanelModel.Display
    let model: DisplayPanelModel

    @State private var bumpedMin = 0
    @State private var bumpedMax = 0
    /// Which end the value is resting at, so one arrival bounces once, however many
    /// updates land there.
    @State private var restingAt: Edge?
    @State private var trackWidth: CGFloat = 230
    @State private var scrollMonitor: Any?
    @State private var scrollEndTask: Task<Void, Never>?

    private enum Edge { case min, max }

    private var isAvailable: Bool { display.brightness != nil }

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "sun.min.fill")
                .font(.system(size: 12, weight: .medium))
                .symbolEffect(.bounce.down.wholeSymbol, value: bumpedMin)
                .frame(width: 17)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { step(by: -1) }
                .padding(.trailing, 6)

            Group {
                if isAvailable {
                    Slider(value: binding, in: 0...1) { editing in
                        model.setInteracting(editing, display: display.id)
                    }
                    .labelsHidden()
                } else {
                    Capsule()
                        .fill(.quaternary)
                        .frame(height: 5)
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { trackWidth = max($0, 1) }

            Image(systemName: "sun.max.fill")
                .font(.system(size: 15, weight: .medium))
                .symbolEffect(.bounce.up.wholeSymbol, value: bumpedMax)
                .frame(width: 19)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { step(by: 1) }
                .padding(.leading, 4)
        }
        .foregroundStyle(isAvailable ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
        .frame(height: PanelMetrics.sliderRowHeight)
        .padding(.leading, PanelMetrics.inset)
        .padding(.trailing, PanelMetrics.inset + 1)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering, isAvailable { installScrollMonitor() } else { removeScrollMonitor() }
        }
        .onDisappear(perform: removeScrollMonitor)
        .onChange(of: display.brightness) { _, value in
            noteEdge(value)
        }
        .accessibilityElement(children: isAvailable ? .contain : .ignore)
        .accessibilityLabel("Brightness")
        .accessibilityValue(isAvailable ? Text(verbatim: "") : Text("Unavailable"))
    }

    /// A click on a sun: a tenth down or up, like Control Center.
    private func step(by direction: Float) {
        guard display.brightness != nil else { return }
        model.stepBrightness(by: direction, of: display.id)
    }

    private var binding: Binding<Double> {
        Binding(
            get: { Double(display.brightness ?? 0) },
            set: { model.setBrightness(Float($0), of: display.id) }
        )
    }

    private func noteEdge(_ value: Float?) {
        guard let value else { restingAt = nil; return }
        let edge: Edge? = value <= 0.0005 ? .min : value >= 0.9995 ? .max : nil
        guard edge != restingAt else { return }
        restingAt = edge
        switch edge {
        case .min: bumpedMin += 1
        case .max: bumpedMax += 1
        case nil: break
        }
    }

    // MARK: Trackpad

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            handleScroll(event)
            return nil
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        endScroll()
    }

    /// Fingers right or up brighten, whatever the "natural scrolling" setting. The value
    /// follows the fingers 1:1 across the track; a mouse wheel moves it a sixteenth per notch.
    private func handleScroll(_ event: NSEvent) {
        // Momentum after the fingers lift would keep dimming on its own; Control Center ignores it too.
        // The monitor closure holds a copy of this view from when it was installed: read the
        // live value from the model, not from `display`.
        let id = display.id
        guard event.momentumPhase.isEmpty,
              let current = model.displays.first(where: { $0.id == id })?.brightness else { return }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            endScroll()
            return
        }
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        let right = event.scrollingDeltaX * sign
        let up = -event.scrollingDeltaY * sign
        let delta = abs(right) >= abs(up) ? right : up
        guard delta != 0 else { return }

        let step: CGFloat = event.hasPreciseScrollingDeltas ? delta / trackWidth : (delta > 0 ? 1 : -1) / 16
        model.setInteracting(true, display: id)
        model.setBrightness(current + Float(step), of: id)

        // A wheel sends no phases, and a trackpad may skip the end: treat a pause as the end.
        scrollEndTask?.cancel()
        scrollEndTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            endScroll()
        }
    }

    private func endScroll() {
        scrollEndTask?.cancel()
        scrollEndTask = nil
        model.setInteracting(false, display: display.id)
    }
}

// MARK: - Round toggles

/// Control Center's "on" colors: Display P3 values read straight from screenshots of the real
/// module. True Tone is a touch lighter in Dark Mode. Dark Mode is white with a black glyph.
private extension Color {
    static let nightShift = Color(.displayP3, red: 0xE6 / 255, green: 0x8C / 255, blue: 0x3F / 255)
    static let trueTone = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(displayP3Red: 0x3F / 255, green: 0x8F / 255, blue: 0xF7 / 255, alpha: 1)
            : NSColor(displayP3Red: 0x3B / 255, green: 0x86 / 255, blue: 0xF7 / 255, alpha: 1)
    })
}

private struct RoundToggle: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let isOn: Bool
    let isEnabled: Bool
    /// Control Center's own glyph, from the system's private symbol set.
    let symbol: String
    let fallbackSymbol: String
    /// Fill and glyph color while on. Control Center gives each button its own.
    let onColor: Color
    var onGlyphColor: Color = .white
    let action: () -> Void

    @State private var isPressed = false

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                Circle()
                    .fill(isOn ? AnyShapeStyle(onColor) : AnyShapeStyle(.quaternary))
                SystemGlyph(name: symbol, fallback: fallbackSymbol)
                    .font(.system(size: 17))
                    .foregroundStyle(isOn ? AnyShapeStyle(onGlyphColor) : AnyShapeStyle(.secondary))
            }
            .frame(width: PanelMetrics.buttonDiameter, height: PanelMetrics.buttonDiameter)
            .brightness(isPressed ? -0.1 : 0)
            .contentShape(Circle())
            .onTapGesture {
                // Animate only the user's own taps; state read from the system just appears.
                if isEnabled { withAnimation(.easeOut(duration: 0.15), action) }
            }
            .onLongPressGesture(minimumDuration: .infinity, pressing: { isPressed = $0 && isEnabled }, perform: {})

            VStack(spacing: 0) {
                Text(title)
                    .font(PanelFont.buttonTitle)
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(PanelFont.buttonSubtitle)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(subtitle)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if isEnabled { action() } }
    }
}

/// A symbol from the system's private set (what Control Center uses), or a public stand-in
/// if this macOS doesn't have it.
private struct SystemGlyph: View {
    let name: String
    let fallback: String

    private static var available: [String: Bool] = [:]

    private static func exists(_ name: String) -> Bool {
        if let known = available[name] { return known }
        let found = privateSymbolNames.contains(name)
        available[name] = found
        return found
    }

    /// Names in the private symbol catalog, read once.
    private static let privateSymbolNames: Set<String> = {
        let path = "/System/Library/PrivateFrameworks/SFSymbols.framework/Versions/A/Resources/CoreGlyphsPrivate.bundle/Contents/Resources/name_availability.plist"
        guard let plist = NSDictionary(contentsOfFile: path),
              let symbols = plist["symbols"] as? [String: Any] else { return [] }
        return Set(symbols.keys)
    }()

    var body: some View {
        if Self.exists(name) {
            Image(_internalSystemName: name)
        } else {
            Image(systemName: fallback)
        }
    }
}

// MARK: - Presets

/// Control Center's inline preset list: a full-width band a shade darker than the panel,
/// with a hairline above and below, opened under the display's name.
private struct PresetMenu: View {
    let display: DisplayPanelModel.Display
    let model: DisplayPanelModel

    var body: some View {
        VStack(spacing: 0) {
            hairline
            VStack(spacing: 0) {
                ForEach(display.presets) { preset in
                    PresetRow(name: preset.name, isActive: preset.name == display.activePreset) {
                        model.activate(preset, on: display.id)
                    }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 4)
            hairline
        }
        .background(Color.primary.opacity(0.03))
        .clipped()
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.05))
            .frame(height: 1)
    }
}

private struct PresetRow: View {
    let name: String
    let isActive: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            // Checkmark centered 28 pt from the panel's edge, text from 49 pt.
            HStack(spacing: 14) {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .opacity(isActive ? 1 : 0)
                    .frame(width: 14)
                Text(verbatim: name)
                    .font(PanelFont.row)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.primary)
            .padding(.leading, 21)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary)
                    .opacity(isHovered ? 1 : 0)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Rows

struct PanelDivider: View {
    var body: some View {
        Rectangle()
            .fill(.separator)
            .frame(height: 1)
            .padding(.horizontal, PanelMetrics.inset)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }
}

/// A plain text row that highlights on hover, like "Display Settings…".
struct PanelRow: View {
    let title: Text
    var isEnabled = true
    let action: () -> Void

    @State private var isHovered = false

    init(_ title: LocalizedStringKey, isEnabled: Bool = true, action: @escaping () -> Void) {
        self.title = Text(title)
        self.isEnabled = isEnabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                title
                    .font(PanelFont.row)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: PanelMetrics.rowHeight)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.quaternary)
                    .opacity(isHovered && isEnabled ? 1 : 0)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovered = $0 }
        .padding(.horizontal, PanelMetrics.inset - 9)
    }
}
