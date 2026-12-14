import SwiftUI

/// The display's name at the top of its settings: shown as text, edited in place after a click
/// on the name or the pencil. Return saves, Esc cancels; an empty name resets to the default.
struct DisplayNameRow: View {
    let state: DisplaySettingsModel.NameState
    let busy: Bool
    let save: (String) -> Void
    let reset: () -> Void

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent("Name") {
            HStack(spacing: 6) {
                if editing {
                    TextField("Name", text: $draft, prompt: Text(verbatim: state.defaultName ?? ""))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .focused($focused)
                        .onSubmit(commit)
                        .onExitCommand(perform: cancel)
                        .onChange(of: focused) { _, isFocused in
                            // Clicking elsewhere ends the edit without saving, as Esc does.
                            if !isFocused { cancel() }
                        }
                        .frame(maxWidth: 260)
                } else {
                    Text(state.shownName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .onTapGesture(perform: startEditing)
                    Button(action: startEditing) {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .help("Rename")
                    .accessibilityLabel("Rename")
                }
            }
            .disabled(busy)
        }

        if state.customName != nil {
            LabeledContent {
                Button("Reset to Default", action: reset)
                    .disabled(busy)
            } label: {
                if let defaultName = state.defaultName {
                    Text("Default: \(defaultName)")
                        .foregroundStyle(.secondary)
                }
            }
        }

        if state.appliesAfterReconnect {
            Text("Applies after reconnect. Other apps and System Settings show the new name once the display is connected again.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func startEditing() {
        guard !busy else { return }
        draft = state.customName ?? state.defaultName ?? state.systemName
        editing = true
        focused = true
    }

    private func commit() {
        editing = false
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == (state.customName ?? state.defaultName) { return }
        // Nothing, or the default name typed back in: the same as Reset.
        if trimmed.isEmpty || trimmed == state.defaultName {
            if state.customName != nil { reset() }
            return
        }
        save(draft)
    }

    private func cancel() {
        editing = false
    }
}
