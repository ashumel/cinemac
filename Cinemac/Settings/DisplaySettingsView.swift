import SwiftUI

/// Settings → Displays, laid out like System Settings → Displays: the displays at the top,
/// the selected one's settings in grouped sections below.
struct DisplaySettingsView: View {
    @State private var model: DisplaySettingsModel
    private let colorMode: ColorModeService?
    @State private var showsArrange = false
    @State private var showsAdvanced = false
    @AppStorage(AdvancedDisplaySettingsView.listKey) private var showsResolutionsAsList = false
    @AppStorage("displaysShowAllResolutions") private var showsAllResolutions = false

    init(eventLog: DisplayEventLog? = nil, colorMode: ColorModeService? = nil) {
        _model = State(initialValue: DisplaySettingsModel(eventLog: eventLog))
        self.colorMode = colorMode
    }

    var body: some View {
        VStack(spacing: 0) {
            DisplayStrip(
                displays: model.displays,
                selectedID: model.selectedID,
                select: { id in withAnimation(.snappy) { model.select(id) } },
                arrange: model.arrangeableDisplays.count > 1 ? { showsArrange = true } : nil
            )

            if model.snapshot != nil {
                settingsForm
            } else {
                ContentUnavailableView("Display Settings Unavailable", systemImage: "display",
                                       description: Text("macOS didn't provide this display's settings."))
                    .frame(height: Self.formHeight)
            }

            HStack {
                Spacer()
                Button("Advanced…") { showsAdvanced = true }
                HelpLink { DisplaySettingsModel.openHelp() }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 580)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .sheet(isPresented: $showsArrange) {
            ArrangeDisplaysView(displays: model.arrangeableDisplays, apply: model.applyArrangement)
        }
        .sheet(isPresented: $showsAdvanced) {
            AdvancedDisplaySettingsView(displayName: model.selectedDisplay?.name, restoreOriginal: restoreAction)
        }
        .modifier(DisplayAlerts(model: model))
    }

    private var restoreAction: (() -> Void)? {
        guard model.modeState?.canRestore == true, !model.hiDPIBusy else { return nil }
        let model = model
        return { model.restoreOriginal() }
    }

    private var settingsForm: some View {
        Form {
            if let nameState = model.nameState {
                Section {
                    DisplayNameRow(state: nameState, busy: model.nameBusy,
                                   save: model.setName, reset: model.resetName)
                        // A fresh row per display, so an edit in progress doesn't carry over.
                        .id(nameState.display)
                }
            }

            if let state = model.modeState {
                Section {
                    if model.displays.count > 1 {
                        usagePicker
                    }
                    if state.showsThumbnails {
                        ResolutionThumbnails(options: thumbnailOptions(state), currentTitle: state.current.size.title,
                                             select: { option in
                                                 if let entry = state.thumbnails.first(where: { Int($0.mode.id) == option.mode.id }) {
                                                     model.selectMode(entry)
                                                 }
                                             })
                        if state.canAddSizes {
                            addSizesRow(state)
                        }
                    } else {
                        resolutionRows(state)
                        Toggle("Show All Resolutions", isOn: $showsAllResolutions)
                            .toggleStyle(.switch)
                    }
                    if state.isScaled {
                        Text("Scaled resolution may affect performance.")
                            .foregroundStyle(.secondary)
                    }
                    hiDPIRows(state)
                }
            } else {
                legacyResolutionSection
            }

            if model.brightness != nil || model.autoBrightness != nil || model.trueTone != nil {
                brightnessSection
            }

            Section {
                if model.presets.isEmpty {
                    colorProfilePicker
                } else {
                    presetPicker
                }
            }

            Section {
                refreshRatePicker
            }

            if let colorMode {
                ColorModeSettingsSection(service: colorMode, displayID: model.selectedID)
            }

            if model.canRotate {
                Section {
                    rotationPicker
                }
            }
        }
        .formStyle(.grouped)
        // One height for every display, scrolling when needed, as in System Settings: the
        // window doesn't jump when another display is selected.
        .frame(height: Self.formHeight)
    }

    /// The built-in display and displays with HiDPI modes of their own: MonitorPanel's picker.
    @ViewBuilder
    private var legacyResolutionSection: some View {
            Section {
                if model.displays.count > 1 {
                    usagePicker
                }
                if showsResolutionsAsList {
                    resolutionList
                } else {
                    ResolutionThumbnails(options: model.thumbnails, currentTitle: model.currentResolutionTitle,
                                         select: model.selectResolution)
                }
                if !model.isDefaultResolution, model.snapshot?.current.isHiDPI == true {
                    Text("Scaled resolutions may affect performance.")
                        .foregroundStyle(.secondary)
                }
            }
    }

    // MARK: - Sharp Text (HiDPI), resolution list

    @ViewBuilder
    private func hiDPIRows(_ state: DisplaySettingsModel.ModeState) -> some View {
        if model.betterDisplayRunning {
            Label {
                Text("BetterDisplay is also managing this display. Changes may conflict.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .symbolRenderingMode(.multicolor)
            }
        }
        if state.hiDPIAvailable {
            Toggle(isOn: Binding(
                get: { state.hiDPIOn },
                set: { model.setHiDPI($0) }
            )) {
                Text("Sharp Text (HiDPI)")
                Text("Renders at twice the resolution and scales down, like a Retina display. Uses slightly more graphics power.")
            }
            .toggleStyle(.switch)
            .disabled(model.hiDPIBusy)
        }
    }

    /// Offered under the thumbnails while the in-between sizes are missing.
    private func addSizesRow(_ state: DisplaySettingsModel.ModeState) -> some View {
        let sizes = ListFormatter.localizedString(byJoining: state.extraSizes.map(\.title))
        return LabeledContent {
            HStack {
                if model.hiDPIBusy {
                    ProgressView().controlSize(.small)
                }
                Button("Add Sizes…") { model.addSizes() }
                    .disabled(model.hiDPIBusy)
            }
        } label: {
            Text("More Sizes")
            Text("Adds \(sizes). Needs an administrator password; the display reconnects once.")
        }
    }

    @ViewBuilder
    private func resolutionRows(_ state: DisplaySettingsModel.ModeState) -> some View {
        ForEach(state.resolutionList(showAll: showsAllResolutions)) { entry in
            let isCurrent = entry.mode.id == state.current.id
            Button {
                model.selectMode(entry)
            } label: {
                HStack {
                    Text(verbatim: Self.title(for: entry))
                    Spacer()
                    if isCurrent {
                        Image(systemName: "checkmark")
                            .foregroundStyle(.tint)
                            .fontWeight(.semibold)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
        }
    }

    /// "1920 × 1080 (Default)", "960 × 540 (low resolution)", "1920 × 1080, 50 Hz".
    static func title(for entry: DisplayModeCatalog.Entry) -> String {
        var title = entry.mode.size.title
        if entry.isHiDPIExtra { title = String(localized: "\(title) (HiDPI)") }
        if entry.isLowResolution { title = String(localized: "\(title) (low resolution)") }
        if entry.showsRate { title = String(localized: "\(title), \(Int(entry.mode.refreshRate.rounded())) Hz") }
        if entry.isDefault { title = String(localized: "\(title) (Default)") }
        return title
    }

    private func thumbnailOptions(_ state: DisplaySettingsModel.ModeState) -> [DisplaySettingsModel.ResolutionOption] {
        state.thumbnails.map { entry in
            DisplaySettingsModel.ResolutionOption(
                title: entry.mode.size.title,
                mode: DisplayConfiguration.Mode(
                    id: Int(entry.mode.id), width: entry.mode.width, height: entry.mode.height, isHiDPI: true,
                    refreshRate: entry.mode.refreshRate, resolutionTitle: entry.mode.size.title,
                    rateTitle: "", isUserVisible: true),
                isDefault: entry.isDefault
            )
        }
    }


    static let formHeight: CGFloat = 550

    // MARK: - Use as, resolution

    private var usagePicker: some View {
        Picker("Use as", selection: Binding(get: { model.usage }, set: { model.setUsage($0) })) {
            Text("Main display").tag(DisplaySettingsModel.Usage.main)
            Text("Extended display").tag(DisplaySettingsModel.Usage.extended)
            if !model.mirrorTargets.isEmpty {
                Divider()
                ForEach(model.mirrorTargets) { target in
                    Text("Mirror for \(target.name)").tag(DisplaySettingsModel.Usage.mirror(target.id))
                }
            }
        }
    }

    private var resolutionList: some View {
        Picker("Resolution", selection: Binding(
            get: { model.currentResolutionTitle ?? "" },
            set: { title in
                if let option = model.allResolutions.first(where: { $0.title == title }) {
                    model.selectResolution(option)
                }
            }
        )) {
            ForEach(model.allResolutions) { option in
                if option.isDefault {
                    Text("\(option.title) (Default)").tag(option.title)
                } else {
                    Text(verbatim: option.title).tag(option.title)
                }
            }
        }
    }

    // MARK: - Brightness

    private var brightnessSection: some View {
        Section {
            if let brightness = model.brightness {
                Slider(value: Binding(get: { Double(brightness) }, set: { model.setBrightness(Float($0)) }),
                       in: 0...1) {
                    Text("Brightness")
                } minimumValueLabel: {
                    Image(systemName: "sun.min")
                        .accessibilityLabel(Text("Lower brightness"))
                } maximumValueLabel: {
                    Image(systemName: "sun.max")
                        .accessibilityLabel(Text("Higher brightness"))
                }
            }
            if let auto = model.autoBrightness {
                Toggle(isOn: Binding(get: { auto }, set: { model.setAutoBrightness($0) })) {
                    Text("Automatically adjust brightness")
                    if !auto {
                        Text("\(Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)) With automatic brightness off, the display can use more energy, and its brightness and battery performance can decline over time.")
                    }
                }
                .toggleStyle(.switch)
            }
            if let trueTone = model.trueTone {
                Toggle(isOn: Binding(get: { trueTone }, set: { model.setTrueTone($0) })) {
                    Text("True Tone")
                    Text("Automatically adapt the display to ambient lighting so colors look the same everywhere.")
                }
                .toggleStyle(.switch)
            }
        }
    }

    // MARK: - Color, rate, rotation

    private var presetPicker: some View {
        Picker("Preset", selection: Binding(
            get: { model.activePreset ?? "" },
            set: { model.selectPreset(named: $0) }
        )) {
            ForEach(model.presets) { preset in
                Text(verbatim: preset.name).tag(preset.name)
            }
        }
    }

    private var colorProfilePicker: some View {
        let profiles = model.profiles.isEmpty ? Array(model.currentProfile.map { [$0] } ?? []) : model.profiles
        return Picker("Color profile", selection: Binding(
            get: { model.currentProfile?.url },
            set: { url in url.map(model.selectProfile) }
        )) {
            ForEach(profiles) { profile in
                Text(verbatim: profile.name).tag(Optional(profile.url))
            }
        }
        .disabled(profiles.count < 2)
    }

    @ViewBuilder
    private var refreshRatePicker: some View {
        if let state = model.modeState, state.hiDPIOn, !state.hiDPIRates.isEmpty {
            hiDPIRatePicker(state)
        } else {
            systemRatePicker
        }
    }

    /// HiDPI on: MonitorPanel lists only the current 2× mode, so the rates come from our own
    /// list (the hidden 2× modes included).
    private func hiDPIRatePicker(_ state: DisplaySettingsModel.ModeState) -> some View {
        let rates = state.hiDPIRates
        return Picker("Refresh rate", selection: Binding(
            get: { state.current.id },
            set: { model.selectHiDPIRate($0) }
        )) {
            ForEach(rates) { mode in
                Text("\(Int(mode.refreshRate.rounded())) Hz").tag(mode.id)
            }
        }
        .disabled(rates.count < 2 || model.hiDPIBusy)
    }

    private var systemRatePicker: some View {
        let current = model.snapshot?.current
        return Picker("Refresh rate", selection: Binding(
            get: { model.rates.first { $0.rateTitle == current?.rateTitle }?.id ?? -1 },
            set: { model.selectRate($0) }
        )) {
            ForEach(model.rates) { mode in
                Text(verbatim: mode.rateTitle).tag(mode.id)
            }
        }
        .disabled(model.rates.count < 2)
    }

    private var rotationPicker: some View {
        Picker("Rotation", selection: Binding(
            get: { model.rotation },
            set: { model.selectRotation($0) }
        )) {
            ForEach(DisplaySettingsModel.Rotation.allCases) { rotation in
                Text(rotation.title).tag(rotation)
            }
        }
    }

}

/// Confirmations and errors of the Displays tab.
private struct DisplayAlerts: ViewModifier {
    let model: DisplaySettingsModel

    func body(content: Content) -> some View {
        content
            .alert("Keep this resolution?", isPresented: modeAlertShown) {
                Button("Revert", role: .cancel) { model.modeSetter.revert() }
                Button("Keep") { model.modeSetter.keep() }
            } message: {
                Text("Reverting in \(model.modeSetter.pending?.secondsLeft ?? 0) s")
            }
            .alert("Couldn't Change HiDPI", isPresented: errorShown) {
                Button("OK") { model.dismissHiDPIError() }
            } message: {
                Text(verbatim: model.hiDPIError ?? "")
            }
            .alert("Couldn't Rename the Display", isPresented: nameErrorShown) {
                Button("OK") { model.dismissNameError() }
            } message: {
                Text(verbatim: model.nameError ?? "")
            }
            .alert("Keep this display rotation?", isPresented: rotationAlertShown) {
                Button("Revert", role: .cancel) { model.revertRotation() }
                Button("Keep") { model.keepRotation() }
            } message: {
                Text("The previous rotation comes back in \(model.pendingRotation?.secondsLeft ?? 0) s.")
            }
    }

    private var nameErrorShown: Binding<Bool> {
        Binding(get: { model.nameError != nil }, set: { if !$0 { model.dismissNameError() } })
    }

    private var modeAlertShown: Binding<Bool> {
        Binding(
            get: { model.modeSetter.pending != nil },
            // Dismissed without a button (Esc): revert, the safe answer for a resolution.
            set: { shown in if !shown, model.modeSetter.pending != nil { model.modeSetter.revert() } }
        )
    }

    private var errorShown: Binding<Bool> {
        Binding(
            get: { model.hiDPIError != nil },
            set: { if !$0 { model.dismissHiDPIError() } }
        )
    }

    private var rotationAlertShown: Binding<Bool> {
        Binding(
            get: { model.pendingRotation != nil },
            // Dismissed without a button (Esc): keep, as the buttons decide everything else.
            set: { shown in if !shown, model.pendingRotation != nil { model.keepRotation() } }
        )
    }
}

/// The Advanced… sheet.
struct AdvancedDisplaySettingsView: View {
    static let listKey = "displaysShowResolutionsAsList"

    /// The selected display, for the restore confirmation.
    var displayName: String?
    /// Set when Cinemac changed the selected display's override and can put it back.
    var restoreOriginal: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @AppStorage(listKey) private var showsResolutionsAsList = false
    @State private var confirmsRestore = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("Show resolutions as list", isOn: $showsResolutionsAsList)
                        .toggleStyle(.switch)
                } header: {
                    Text("Displays")
                }
                if let restoreOriginal {
                    Section {
                        LabeledContent {
                            Button("Restore Original Display Settings…") { confirmsRestore = true }
                        } label: {
                            Text("Added Sizes")
                            Text("Removes the sizes Cinemac added and puts back the display's override file as it was.")
                        }
                    }
                    .confirmationDialog(
                        Text("Restore the original settings of “\(displayName ?? String(localized: "Display"))”?"),
                        isPresented: $confirmsRestore
                    ) {
                        Button("Restore") {
                            restoreOriginal()
                            dismiss()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("The display reconnects once. You'll be asked for an administrator password.")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440)
    }
}

#Preview("Displays — Light") {
    DisplaySettingsView()
        .preferredColorScheme(.light)
}

#Preview("Displays — Dark") {
    DisplaySettingsView()
        .preferredColorScheme(.dark)
}
