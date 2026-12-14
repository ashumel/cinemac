import SwiftUI

/// The row of displays at the top of Settings → Displays, like System Settings': each display's
/// own picture with its desktop picture, its name, and a notch in the line below pointing at
/// the selected one.
struct DisplayStrip: View {
    let displays: [DisplaySettingsModel.DisplayItem]
    let selectedID: CGDirectDisplayID
    let select: (CGDirectDisplayID) -> Void
    /// nil hides the Arrange button (one display).
    let arrange: (() -> Void)?

    static let pictureHeight: CGFloat = 124

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            HStack(alignment: .bottom, spacing: 32) {
                ForEach(displays) { display in
                    Button {
                        select(display.id)
                    } label: {
                        VStack(spacing: 6) {
                            DisplayPicture(enclosure: display.enclosure, screenRect: display.screenRect,
                                           wallpaper: display.wallpaper, height: Self.pictureHeight)
                            Text(display.name)
                                .font(.headline)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(display.name)
                    .accessibilityAddTraits(display.id == selectedID ? .isSelected : [])
                    .anchorPreference(key: SelectedDisplayAnchor.self, value: .bounds) {
                        display.id == selectedID ? $0 : nil
                    }
                }
            }
            .frame(maxWidth: .infinity)

            if let arrange {
                Button("Arrange…", action: arrange)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 22)
        .backgroundPreferenceValue(SelectedDisplayAnchor.self) { anchor in
            GeometryReader { proxy in
                let notchX = anchor.map { proxy[$0].midX }
                NotchedEdge(notchX: notchX)
                    .fill(.quinary)
                NotchedEdge(notchX: notchX, closed: false)
                    .stroke(.separator, lineWidth: 1)
            }
        }
    }
}

private struct SelectedDisplayAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// The strip's bottom edge with a small upward notch under the selected display. Closed, it
/// is the strip's background; open, the separator line.
private nonisolated struct NotchedEdge: Shape {
    var notchX: CGFloat?
    var closed = true
    private let notch: CGFloat = 10

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let y = rect.maxY - 0.5
        if closed {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        } else {
            path.move(to: CGPoint(x: rect.maxX, y: y))
        }
        if let notchX {
            path.addLine(to: CGPoint(x: notchX + notch, y: y))
            path.addLine(to: CGPoint(x: notchX, y: y - notch))
            path.addLine(to: CGPoint(x: notchX - notch, y: y))
        }
        path.addLine(to: CGPoint(x: rect.minX, y: y))
        if closed { path.closeSubpath() }
        return path
    }
}

/// A display's own picture from System Settings, with the desktop picture on its screen. All
/// pictures share one height: the empty space MonitorPanel leaves around a laptop makes it
/// look smaller than a monitor, as in System Settings.
struct DisplayPicture: View {
    let enclosure: NSImage?
    /// In the enclosure image's points, origin at the bottom left.
    let screenRect: CGRect
    let wallpaper: NSImage?
    let height: CGFloat

    var body: some View {
        if let enclosure, enclosure.size.height > 0, !screenRect.isEmpty {
            let scale = height / enclosure.size.height
            let size = CGSize(width: enclosure.size.width * scale, height: height)
            ZStack(alignment: .topLeading) {
                Image(nsImage: enclosure)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                screen
                    .frame(width: screenRect.width * scale, height: screenRect.height * scale)
                    .clipped()
                    .offset(x: screenRect.minX * scale,
                            y: (enclosure.size.height - screenRect.maxY) * scale)
            }
            .frame(width: size.width, height: size.height)
            .accessibilityHidden(true)
        } else {
            Image(systemName: "display")
                .font(.system(size: height * 0.6, weight: .thin))
                .foregroundStyle(.secondary)
                .frame(height: height)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var screen: some View {
        if let wallpaper {
            Image(nsImage: wallpaper)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            Rectangle().fill(.quaternary)
        }
    }
}
