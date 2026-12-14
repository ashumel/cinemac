import SwiftUI

struct GeneralSettingsView: View {
    @Bindable var launchAtLogin: LaunchAtLogin
    @AppStorage(MenuBarIconStyle.storageKey) private var iconStyle = MenuBarIconStyle.automatic

    var body: some View {
        SettingsPane {
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin.isEnabled)
                    .toggleStyle(.switch)
            } footer: {
                footer
            }

            Section {
                Picker("Menu bar icon", selection: $iconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
            } footer: {
                Text("Automatic shows your Mac and the displays connected to it.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear { launchAtLogin.refresh() }
    }

    @ViewBuilder private var footer: some View {
        if launchAtLogin.requiresApproval {
            VStack(alignment: .leading, spacing: 6) {
                Text("Cinemac needs your approval in Login Items to open at login.")
                    .foregroundStyle(.secondary)
                Button("Open Login Items Settings…") {
                    launchAtLogin.openLoginItemsSettings()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let message = launchAtLogin.errorMessage {
            Text(message)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#Preview("General — Light") {
    GeneralSettingsView(launchAtLogin: LaunchAtLogin())
        .preferredColorScheme(.light)
}

#Preview("General — Dark") {
    GeneralSettingsView(launchAtLogin: LaunchAtLogin())
        .preferredColorScheme(.dark)
}
