import SwiftUI

/// The Settings window's content. Inside a `Settings` scene the tabs render as toolbar tabs
/// (icon above title), and the window resizes to each tab's height.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettingsView(launchAtLogin: model.launchAtLogin)
            }
            Tab("Displays", systemImage: "display") {
                DisplaySettingsView(eventLog: model.eventLog, colorMode: model.colorMode)
            }
            Tab("About", systemImage: "info.circle") {
                AboutSettingsView(
                    copyTitle: model.copyMenuTitle,
                    isCopying: model.copyState == .collecting,
                    copyDiagnostics: { Task { await model.copyDiagnostics() } }
                )
            }
        }
        // A menu-bar app's window only shows in ⌘Tab and the Dock while it is open; make sure
        // that also holds when the window was opened some other way than our menu item.
        .onAppear { SettingsWindow.didAppear() }
    }
}

/// Shared layout of every tab: a grouped form, 500 pt wide, as tall as its content.
struct SettingsPane<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 500)
            .fixedSize(horizontal: false, vertical: true)
    }
}
