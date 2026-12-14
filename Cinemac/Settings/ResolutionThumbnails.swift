import SwiftUI

/// System Settings' resolution picker: a few sizes as little windows, from "Larger Text" (big
/// text in a small window) to "More Space" (small text in a big window), default labeled.
struct ResolutionThumbnails: View {
    let options: [DisplaySettingsModel.ResolutionOption]
    let currentTitle: String?
    let select: (DisplaySettingsModel.ResolutionOption) -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    let isCurrent = option.title == currentTitle
                    Button {
                        select(option)
                    } label: {
                        MiniWindow(zoom: zoom(at: index))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(isCurrent ? Color.accentColor : .clear, lineWidth: 2.5)
                                    .padding(-4)
                            }
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .help(Text("Looks like \(option.title)"))
                    .accessibilityLabel(Text("Looks like \(option.title)"))
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }
            // Only the ends and the default are named; a line runs under the sizes in between.
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    Group {
                        if let title = title(for: option, at: index) {
                            title
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: option.isDefault, vertical: true)
                                .frame(maxWidth: option.isDefault ? nil : 60)
                        } else {
                            Rectangle()
                                .fill(.separator)
                                .frame(height: 1)
                                .padding(.leading, isLabeled(index - 1) ? 14 : 0)
                                .padding(.trailing, isLabeled(index + 1) ? 14 : 0)
                                .frame(height: 16)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.vertical, 6)
    }

    /// How much the sample content is magnified: 1 for the most space, larger towards bigger text.
    private func zoom(at index: Int) -> Double {
        guard options.count > 1 else { return 1.4 }
        let progress = Double(index) / Double(options.count - 1)
        return pow(2.75, 1 - progress)
    }

    private func isLabeled(_ index: Int) -> Bool {
        options.indices.contains(index) && title(for: options[index], at: index) != nil
    }

    private func title(for option: DisplaySettingsModel.ResolutionOption, at index: Int) -> Text? {
        if option.isDefault { return Text("Default").fontWeight(.semibold) }
        if index == 0 { return Text("Larger Text") }
        if index == options.count - 1 { return Text("More Space") }
        return nil
    }
}

/// A window of fixed size showing the same content at `zoom`: title bar with traffic lights,
/// a hairline under it and text cut by the window's edge.
private struct MiniWindow: View {
    let zoom: Double
    static let side: CGFloat = 46

    var body: some View {
        let dot = 4 * zoom
        let inset = dot * 0.75
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: dot * 0.75) {
                Circle().fill(Color(red: 1, green: 0.37, blue: 0.34))
                Circle().fill(Color(red: 1, green: 0.74, blue: 0.18))
                Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25))
            }
            .frame(height: dot)
            .fixedSize()
            .padding(.horizontal, inset)
            .frame(height: dot * 1.9)
            Rectangle().fill(.separator).frame(height: 0.5)
            Text(sampleText)
                .font(.system(size: 4.4 * zoom))
                .lineSpacing(0.4 * zoom)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: Self.side * 1.6, alignment: .leading)
                .padding(.leading, inset)
                .padding(.top, dot * 0.35)
        }
        .frame(width: Self.side, height: Self.side, alignment: .topLeading)
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 4.5))
        .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
        .accessibilityHidden(true)
    }

    private var sampleText: String {
        let line = String(localized: "Turn your monitor into a Cinema.")
        return Array(repeating: line, count: 8).joined(separator: " ")
    }
}
