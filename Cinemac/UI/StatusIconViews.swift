import SwiftUI

/// The menu-bar label. SF Symbols render as templates here, so the icon follows
/// light/dark and the tinted menu bar without any color of our own.
struct StatusIconLabel: View {
    let status: DisplayStatusModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(MenuBarIconStyle.storageKey) private var style = MenuBarIconStyle.automatic

    private var symbolName: String {
        switch style {
        case .automatic: status.symbolName
        case .display: StatusIcon.finalFallback
        }
    }

    var body: some View {
        Image(systemName: symbolName)
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .animation(reduceMotion ? nil : .default, value: symbolName)
            .accessibilityLabel(status.accessibilityDescription)
            // The label is on screen for the app's whole life: the one place that can hand
            // SwiftUI's `openSettings` to the AppKit right-click menu.
            .modifier(RegistersSettingsOpener())
    }
}

/// Settings → General → Menu bar icon.
enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    /// The Mac and its displays (Task 002).
    case automatic
    /// Always the plain display symbol.
    case display

    static let storageKey = "menuBarIconStyle"

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .automatic: "Automatic"
        case .display: "Display"
        }
    }
}

#if DEBUG
/// Debug → Simulate…: force any Mac kind and display count on this machine.
struct DebugMenu: View {
    let status: DisplayStatusModel

    var body: some View {
        Menu("Debug") {
            Menu("Simulate…") {
                Picker("Mac", selection: Binding(
                    get: { status.kind },
                    set: { kind in status.simulate { $0.kind = kind } }
                )) {
                    ForEach(MacKind.allCases) { kind in
                        Text(kind == .unknown ? "Unknown" : kind.displayName).tag(kind)
                    }
                }

                Picker("External Displays", selection: Binding(
                    get: { status.topology.externalCount },
                    set: { count in status.simulate { $0.externalCount = count } }
                )) {
                    ForEach(0...3, id: \.self) { Text("\($0)").tag($0) }
                }

                Toggle("Built-in Display Active", isOn: Binding(
                    get: { status.topology.builtInActive },
                    set: { active in status.simulate { $0.builtInActive = active } }
                ))

                Divider()

                Button("Reset to Real") { status.simulation = nil }
                    .disabled(status.simulation == nil)
            }
        }
    }
}
#endif

/// Every row of the icon table: kind × built-in active × external count 0…2.
struct StatusIconGrid: View {
    private struct Cell: Identifiable {
        var kind: MacKind
        var topology: DisplayTopology
        var id: String { "\(kind.rawValue)-\(topology.builtInActive)-\(topology.externalCount)" }
    }

    private var rows: [(MacKind, [Cell])] {
        MacKind.allCases.map { kind in
            (kind, [true, false].flatMap { builtIn in
                (0...2).map { ext in
                    Cell(kind: kind, topology: DisplayTopology(builtInActive: builtIn, externalCount: ext, virtualCount: 0))
                }
            })
        }
    }

    var body: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                Text("")
                ForEach(["built-in on", "built-in off"], id: \.self) { header in
                    ForEach(0...2, id: \.self) { ext in
                        Text("\(header)\next \(ext)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
            }
            ForEach(rows, id: \.0) { kind, cells in
                GridRow {
                    Text(kind.rawValue).font(.caption.monospaced())
                        .gridColumnAlignment(.trailing)
                    ForEach(cells) { cell in
                        CellView(kind: cell.kind, topology: cell.topology)
                    }
                }
            }
        }
        .padding()
    }

    private struct CellView: View {
        var kind: MacKind
        var topology: DisplayTopology

        var body: some View {
            let chain = StatusIcon.candidates(kind: kind, topology: topology)
            let name = StatusIcon.symbol(kind: kind, topology: topology)
            VStack(spacing: 4) {
                Image(systemName: name)
                    .font(.title2)
                    .frame(height: 28)
                Text(name)
                    .font(.system(size: 9).monospaced())
                    // Orange marks a cell that fell back from its first-choice symbol.
                    .foregroundStyle(name == chain.first ? Color.primary : Color.orange)
            }
            .frame(width: 130)
            .help(chain.joined(separator: " → "))
        }
    }
}

#Preview("Status icon states") {
    StatusIconGrid()
}
