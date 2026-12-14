import SwiftUI

// MARK: - Menu-bar panel

/// Under the Display panel: the "treated as a TV" banner, a change waiting for Keep, and a link
/// that no longer matches the user's choice. Shows nothing when all is well.
struct ColorModePanelSection: View {
    let service: ColorModeService

    var body: some View {
        let items = service.displays.filter { state in
            state.showsTVBanner || state.mismatch != nil || service.pending?.display == state.id
        }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(items) { state in
                    PanelDivider()
                    ColorModeNotice(state: state, service: service, compact: true)
                        .padding(.horizontal, PanelMetrics.inset)
                        .padding(.vertical, 6)
                }
            }
        }
    }
}

/// One display's notice: the countdown while a change waits for Keep, else the TV banner, else
/// a mismatch. Shared by the panel and Settings.
struct ColorModeNotice: View {
    let state: ColorModeService.DisplayState
    let service: ColorModeService
    var compact = false

    var body: some View {
        if let pending = service.pending, pending.display == state.id {
            confirmation(pending)
        } else if state.showsTVBanner {
            tvBanner
        } else if let mismatch = state.mismatch {
            mismatchNotice(expected: mismatch.expected, actual: mismatch.actual)
        }
    }

    private func confirmation(_ pending: ColorModeService.Pending) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Keep \(pending.chosen.format.title) on \(state.name)?")
                .font(.system(size: 13, weight: .semibold))
            Group {
                if let verified = pending.verified {
                    Text("The link now carries \(verified.title). \(pending.previous.format.title) comes back in \(pending.secondsLeft) s.")
                } else {
                    Text("\(pending.previous.format.title) comes back in \(pending.secondsLeft) s.")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Revert") { service.revert() }
                Button("Keep") { service.keep() }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(compact ? .small : .regular)
        }
    }

    private var tvBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("macOS treats \(state.name) as a TV")
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "tv")
            }
            Text(tvExplanation)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Not Now") { service.dismissBanner(for: state.key) }
                Spacer()
                Button("Fix") { service.fixTVMode(on: state.id) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(compact ? .small : .regular)
        }
    }

    private var tvExplanation: String {
        let current: String = if case .link(let format) = state.live { format.title } else { "YCbCr" }
        let target = state.rgbFullLink?.format.title ?? "RGB Full"
        return String(localized: """
            It sends \(current), which can make text soft and colors washed out. Fix switches it to \
            \(target): the screen goes dark once, for a second or two. macOS remembers the choice, \
            so it doesn't blink again on connect, wake or unlock.
            """)
    }

    private func mismatchNotice(expected: ColorFormat, actual: ColorFormat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text("\(state.name) isn't in the color mode you chose")
                    .font(.system(size: 13, weight: .semibold))
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            Text("It runs \(actual.title) instead of \(expected.title). Cinemac doesn't switch it back on its own, to avoid another blink.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Forget Choice") { service.forgetChoice(for: state.key) }
                Spacer()
                if let link = state.outputModes?.links.first(where: { $0.format == expected }) {
                    Button("Switch Back") { service.select(link, on: state.id) }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(compact ? .small : .regular)
        }
    }
}

// MARK: - Settings → Displays

/// The Color mode section for the selected external display.
struct ColorModeSettingsSection: View {
    let service: ColorModeService
    let displayID: CGDirectDisplayID

    var body: some View {
        if service.isAvailable, let state = service.state(of: displayID) {
            Section {
                if state.showsTVBanner || state.mismatch != nil || service.pending?.display == state.id {
                    ColorModeNotice(state: state, service: service)
                }
                picker(state)
                LabeledContent("Signal") {
                    Text(verbatim: signal(state))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if state.verdict.isLikelyMonitorMisdetectedAsTV || state.bannerDismissed {
                    reasons(state)
                }
                if state.edid?.cta.isEmpty == false {
                    LabeledContent {
                        Button("Export Fixed EDID…") { service.exportFixedEDID(for: state.id) }
                    } label: {
                        Text("EDID for an emulator")
                        Text("TV flags cleared; vendor, product and serial unchanged. Cinemac doesn't load it into macOS.")
                    }
                }
            } header: {
                Text("Color Mode")
            }
            .onAppear { service.refresh() }
        }
    }

    private func picker(_ state: ColorModeService.DisplayState) -> some View {
        let links = state.outputModes?.links ?? []
        return Picker(selection: Binding(
            get: { state.outputModes?.current },
            set: { link in if let link { service.select(link, on: state.id) } }
        )) {
            ForEach(links, id: \.self) { link in
                Text(verbatim: link.format.title).tag(Optional(link))
            }
        } label: {
            Text("Color mode")
            Text("Changing it makes the screen go dark once. You have 15 s to keep the new mode.")
        }
        .disabled(links.count < 2 || service.pending != nil)
    }

    private func signal(_ state: ColorModeService.DisplayState) -> String {
        switch state.live {
        case .link(let format): format.title
        case .noLink: String(localized: "Not readable right now")
        }
    }

    private func reasons(_ state: ColorModeService.DisplayState) -> some View {
        DisclosureGroup("Why Cinemac thinks it's a monitor") {
            ForEach(Array(state.verdict.reasons.enumerated()), id: \.offset) { _, reason in
                Text(verbatim: "• " + reason.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension DisplayClassifier.Reason {
    var title: String {
        switch self {
        case .underscanFlag:
            String(localized: "Its EDID asks for underscan, which only TVs do")
        case .ycbcrFlags:
            String(localized: "Its EDID announces YCbCr 4:4:4 / 4:2:2")
        case .tvVideoFormats(let vics):
            String(localized: "Its EDID lists \(vics.count) TV video formats")
        case .hdmiVSDBWithoutDeepColor:
            String(localized: "HDMI block without deep color, typical of TV-style firmware")
        case .monitorSize(let inches):
            String(localized: "\(inches)″ diagonal: monitor-sized")
        case .linkIsYCbCr:
            String(localized: "The signal is YCbCr")
        case .linkIsLimited:
            String(localized: "The signal uses limited range")
        }
    }
}
