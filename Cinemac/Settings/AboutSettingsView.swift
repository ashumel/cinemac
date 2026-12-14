import AppKit
import SwiftUI

struct AboutSettingsView: View {
    let copyTitle: String
    let isCopying: Bool
    let copyDiagnostics: () -> Void

    private static let repository = URL(string: "https://github.com/ashumel/cinemac")!
    private static let license = URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!

    var body: some View {
        SettingsPane {
            Section {
                VStack(spacing: 4) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    Text(Bundle.main.appName)
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Version \(Bundle.main.shortVersion) (\(Bundle.main.buildNumber))")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("Turn your monitor into a Cinema.")
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            } footer: {
                Text("Copyright © 2026 Andrew Shumel")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }

            Section {
                LabeledContent("Source code") {
                    Link("GitHub", destination: Self.repository)
                }
                LabeledContent("License") {
                    Link("GNU GPL v3", destination: Self.license)
                }
            } footer: {
                Text("Cinemac is free software under the GNU GPL v3. It comes with ABSOLUTELY NO WARRANTY.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                LabeledContent("Diagnostics") {
                    Button(copyTitle, action: copyDiagnostics)
                        .disabled(isCopying)
                }
            } footer: {
                Text("Copies a report about your Mac and displays to the clipboard. Attach it to bug reports.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private extension Bundle {
    var appName: String {
        object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? "Cinemac"
    }

    var shortVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    var buildNumber: String {
        object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }
}

#Preview("About — Light") {
    AboutSettingsView(copyTitle: "Copy Diagnostics", isCopying: false, copyDiagnostics: {})
        .preferredColorScheme(.light)
}

#Preview("About — Dark") {
    AboutSettingsView(copyTitle: "Copy Diagnostics", isCopying: false, copyDiagnostics: {})
        .preferredColorScheme(.dark)
}
