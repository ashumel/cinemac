import SwiftUI

/// The Arrange… sheet: displays drawn to scale where they are; drag one and it snaps edge to
/// edge with the closest display, as in System Settings. Nothing changes until Done.
struct ArrangeDisplaysView: View {
    let displays: [DisplaySettingsModel.DisplayItem]
    let apply: ([CGDirectDisplayID: CGRect]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var frames: [CGDirectDisplayID: CGRect]
    @State private var drag: (id: CGDirectDisplayID, translation: CGSize)?

    private static let canvas = CGSize(width: 520, height: 280)

    init(displays: [DisplaySettingsModel.DisplayItem], apply: @escaping ([CGDirectDisplayID: CGRect]) -> Void) {
        self.displays = displays
        self.apply = apply
        _frames = State(initialValue: Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0.bounds) }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("To rearrange displays, drag them to the desired position.")
                .foregroundStyle(.secondary)

            canvasView
                .frame(width: Self.canvas.width, height: Self.canvas.height)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 10))

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") {
                    apply(frames)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    // MARK: - Layout

    /// Scale and offset that fit every display in the canvas with a margin.
    private var layout: (scale: CGFloat, offset: CGPoint) {
        let union = frames.values.reduce(CGRect.null) { $0.union($1) }
        guard !union.isNull, union.width > 0, union.height > 0 else { return (1, .zero) }
        let scale = min(Self.canvas.width * 0.75 / union.width, Self.canvas.height * 0.75 / union.height)
        let offset = CGPoint(x: (Self.canvas.width - union.width * scale) / 2 - union.minX * scale,
                             y: (Self.canvas.height - union.height * scale) / 2 - union.minY * scale)
        return (scale, offset)
    }

    private var canvasView: some View {
        let (scale, offset) = layout
        return ZStack(alignment: .topLeading) {
            ForEach(displays) { display in
                if let frame = frames[display.id] {
                    let moved = drag?.id == display.id ? drag?.translation ?? .zero : .zero
                    tile(for: display)
                        .frame(width: frame.width * scale, height: frame.height * scale)
                        .offset(x: frame.minX * scale + offset.x + moved.width,
                                y: frame.minY * scale + offset.y + moved.height)
                        .zIndex(drag?.id == display.id ? 1 : 0)
                        .gesture(dragGesture(for: display.id, scale: scale))
                }
            }
        }
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .topLeading)
        .clipped()
    }

    private func tile(for display: DisplaySettingsModel.DisplayItem) -> some View {
        ZStack(alignment: .top) {
            if let wallpaper = display.wallpaper {
                Image(nsImage: wallpaper)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.tertiary)
            }
            if display.isMain {
                // The menu bar.
                Rectangle().fill(.white.opacity(0.9)).frame(height: 5)
            }
        }
        .overlay {
            Text(display.name)
                .font(.callout)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.regularMaterial, in: Capsule())
                .lineLimit(1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(display.name)
    }

    private func dragGesture(for id: CGDirectDisplayID, scale: CGFloat) -> some Gesture {
        DragGesture()
            .onChanged { drag = (id, $0.translation) }
            .onEnded { value in
                guard let frame = frames[id] else { return }
                let proposed = frame.offsetBy(dx: value.translation.width / scale,
                                              dy: value.translation.height / scale)
                let others = frames.filter { $0.key != id }.map(\.value)
                withAnimation(.snappy) {
                    if let origin = DisplayArrangement.snap(proposed, against: others) {
                        frames[id]?.origin = CGPoint(x: origin.x.rounded(), y: origin.y.rounded())
                    }
                    drag = nil
                }
            }
    }
}
