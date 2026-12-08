import AppKit
import SwiftUI

struct EventLogWindow: View {
    static let windowID = "event-log"

    let log: DisplayEventLog

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(log.events) { event in
                            Text(DisplayEventLog.format(event))
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize()
                                .id(event.id)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: log.events.last?.id) { _, newID in
                    if let newID {
                        proxy.scrollTo(newID, anchor: .bottomLeading)
                    }
                }
            }

            Divider()

            HStack {
                Text("\(log.events.count) events (last \(DisplayEventLog.capacity) kept)")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    log.clear()
                }
                Button("Copy") {
                    let text = log.events.map(DisplayEventLog.format).joined(separator: "\n")
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            }
            .padding(10)
        }
        .frame(minWidth: 600, minHeight: 300)
    }
}

#Preview {
    EventLogWindow(log: DisplayEventLog())
        .frame(width: 600, height: 400)
}
