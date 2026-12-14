import AppKit
import CoreGraphics

/// Renaming external displays (`DisplayProductName` in the override file).
extension DisplaySettingsModel {
    struct NameState: Equatable {
        var display: CGDirectDisplayID
        /// From the EDID; nil when the EDID has no name descriptor.
        var defaultName: String?
        var customName: String?
        /// What macOS calls the display right now.
        var systemName: String

        /// What the field shows.
        var shownName: String { customName ?? defaultName ?? systemName }
        /// The file says one name, macOS still shows another: it reads the file on reconnect.
        var appliesAfterReconnect: Bool { systemName != (customName ?? defaultName ?? systemName) }
    }

    func refreshName() {
        let id = selectedID
        guard names.canRename(id) else {
            if nameState != nil { nameState = nil }
            return
        }
        let state = NameState(display: id, defaultName: names.defaultName(for: id),
                              customName: names.customName(for: id),
                              systemName: Self.systemName(of: id))
        if state != nameState { nameState = state }
    }

    /// Saves `name`; an empty one resets to the default.
    func setName(_ name: String) {
        guard let state = nameState else { return }
        if case .failure(let error) = DisplayNameOverride.validate(name) {
            nameError = Self.message(for: .invalid(error))
            return
        }
        run(state) { [names] () async throws(DisplayNameService.NameError) in try await names.setName(name, for: state.display) }
    }

    func resetName() {
        guard let state = nameState, state.customName != nil else { return }
        run(state) { [names] () async throws(DisplayNameService.NameError) in try await names.resetName(for: state.display) }
    }

    func dismissNameError() {
        nameError = nil
    }

    private func run(_ state: NameState, _ work: @escaping () async throws(DisplayNameService.NameError) -> Void) {
        guard !nameBusy else { return }
        nameBusy = true
        Task {
            defer { nameBusy = false }
            do throws(DisplayNameService.NameError) {
                try await work()
            } catch {
                if error == .write(.cancelled) {
                    eventLog?.note("display name: password prompt cancelled, nothing written")
                } else {
                    eventLog?.note("display name: failed: \(error)")
                    nameError = Self.message(for: error)
                }
            }
            refresh()
        }
    }

    private static func systemName(of id: CGDirectDisplayID) -> String {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName ?? DisplayConfiguration.snapshot(of: id)?.name ?? String(localized: "Display")
    }

    private static func message(for error: DisplayNameService.NameError) -> String {
        switch error {
        case .notRenamable:
            String(localized: "This display can't be renamed.")
        case .invalid(.tooLong):
            String(localized: "The name can be at most \(DisplayNameOverride.maxLength) characters long.")
        case .invalid(.controlCharacters):
            String(localized: "The name can't contain tabs, line breaks or other control characters.")
        case .unreadable(let detail):
            String(localized: "The display's override file couldn't be read, so it was left unchanged: \(detail)")
        case .write(let error):
            String(localized: "The name couldn't be saved: \(String(describing: error))")
        }
    }
}
