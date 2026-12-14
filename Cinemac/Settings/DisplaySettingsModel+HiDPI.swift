import AppKit
import CoreGraphics

/// Sharp Text (HiDPI) and the CoreGraphics resolution list for external displays.
///
/// Sharp Text is a mode switch, nothing more: macOS already keeps a 2× variant of the native
/// size in WindowServer's list (hidden from `CGDisplayCopyAllDisplayModes`), so turning it on
/// selects that mode and turning it off selects the native 1× one. No file, no password, no
/// reconnect; this is what BetterDisplay's HiDPI switch does too.
///
/// The override file only comes in for Add Sizes…: macOS has no 2× sizes between 1024 × 576
/// and native on a 1080p panel, and `scale-resolutions` entries add 1280 × 720, 1440 × 810 and
/// 1600 × 900. That needs an administrator password and one reconnect.
extension DisplaySettingsModel {
    struct ModeState: Equatable {
        var display: CGDirectDisplayID
        var vendor: UInt32
        var product: UInt32
        var modes: [CGModeInfo]
        var current: CGModeInfo
        var native: CGModeInfo
        /// macOS's own short list (MonitorPanel), used to drop the in-between sizes it hides.
        var systemShortSizes: Set<DisplaySize>?
        /// The 2× mode of the native size exists (usually hidden): Sharp Text can be offered.
        var hiDPIAvailable: Bool
        /// Sizes Add Sizes… writes for this panel.
        var extraSizes: [DisplaySize]
        /// `extraSizes` plus every HiDPI size the override file lists (ours or another app's).
        /// Their 2× modes belong to the thumbnails, not to the plain list, and they don't make
        /// the panel a Retina one.
        var addedSizes: Set<DisplaySize>
        /// Every extra size is a live 2× mode already.
        var extraSizesLive: Bool
        /// Cinemac changed this display's override and has a record (and maybe a backup) of it.
        var canRestore: Bool

        /// The display runs a 2× mode.
        var hiDPIOn: Bool { current.isHiDPI }

        /// HiDPI on: the Larger Text … More Space picker.
        var showsThumbnails: Bool { hiDPIOn }

        /// Add Sizes… is offered: HiDPI on and the extra sizes missing.
        var canAddSizes: Bool { hiDPIOn && !extraSizes.isEmpty && !extraSizesLive }

        /// A size other than the panel's own: "Scaled resolution may affect performance."
        var isScaled: Bool { current.size != native.size }

        /// HiDPI on: the rates of the current size's 2× modes, which `CGDisplayCopyAllDisplayModes`
        /// (and so MonitorPanel's rate list) leaves out while they aren't current.
        var hiDPIRates: [CGModeInfo] {
            DisplayModeCatalog.hiDPIRates(modes: modes, current: current)
        }

        var thumbnails: [DisplayModeCatalog.Entry] {
            DisplayModeCatalog.hiDPIThumbnails(modes: modes, current: current, native: native.size)
        }

        func resolutionList(showAll: Bool) -> [DisplayModeCatalog.Entry] {
            DisplayModeCatalog.resolutionList(modes: modes, current: current, showAll: showAll,
                                              systemShortSizes: systemShortSizes, extraSizes: addedSizes)
        }
    }

    static let betterDisplayBundleID = "pro.betterdisplay.BetterDisplay"

    private var supportKey: String? {
        modeState.map { CinemacSupport.key(vendor: $0.vendor, product: $0.product) }
    }

    private func log(_ message: String) {
        eventLog?.note("hidpi: \(message)")
    }

    // MARK: - Reading

    func refreshModes() {
        betterDisplayRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.betterDisplayBundleID).isEmpty
        let id = selectedID
        guard CGDisplayIsBuiltin(id) == 0, let current = DisplayModeReader.current(of: id) else {
            if modeState != nil { modeState = nil }
            return
        }
        let modes = DisplayModeReader.modes(of: id)
        guard let native = DisplayModeCatalog.nativeMode(in: modes) else {
            if modeState != nil { modeState = nil }
            return
        }
        let vendor = CGDisplayVendorNumber(id)
        let product = CGDisplayModelNumber(id)
        let extraSizes = DisplayModeCatalog.extraHiDPISizes(forNative: native.size)
        // Modes made from an override carry no flag of their own; the file says which they are.
        let plist = (try? HiDPIOverride.read(vendor: vendor, product: product)) ?? nil
        let fileSizes = plist.map(HiDPIOverride.entries(in:))?.compactMap(HiDPIOverride.decode)
            .filter(\.isHiDPI).map(\.pointSize) ?? []
        let addedSizes = Set(extraSizes).union(fileSizes)
        guard !DisplayModeCatalog.offersNativeHiDPI(modes: modes, native: native, ownSizes: addedSizes) else {
            if modeState != nil { modeState = nil }
            return
        }

        var systemShortSizes: Set<DisplaySize>?
        if let snapshot, !snapshot.isHiDPIDisplay {
            let sizes = Set(snapshot.thumbnailTitles.compactMap(Self.size(fromTitle:)))
            systemShortSizes = sizes.count > 1 ? sizes : nil
        }

        let key = CinemacSupport.key(vendor: vendor, product: product)
        let state = ModeState(
            display: id, vendor: vendor, product: product, modes: modes, current: current, native: native,
            systemShortSizes: systemShortSizes,
            hiDPIAvailable: DisplayModeCatalog.hiDPINativeMode(modes: modes, native: native,
                                                                preferredRate: current.refreshRate) != nil,
            extraSizes: extraSizes,
            addedSizes: addedSizes,
            extraSizesLive: DisplayModeCatalog.hasHiDPIModes(extraSizes, in: modes),
            canRestore: CinemacSupport.loadState().displays[key] != nil
        )
        if state != modeState { modeState = state }
    }

    /// "1920 × 1080" → 1920 × 1080; nil for "… (low resolution)" and anything else.
    nonisolated static func size(fromTitle title: String) -> DisplaySize? {
        let parts = title.components(separatedBy: "×").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        return DisplaySize(width: width, height: height)
    }

    // MARK: - Resolution

    /// A click in the list or on a thumbnail: applied at once. Sizes outside the short list
    /// have to be kept within 15 s.
    func selectMode(_ entry: DisplayModeCatalog.Entry) {
        guard let state = modeState else { return }
        modeSetter.select(entry.mode.id, on: state.display, needsConfirmation: !entry.isInShortList)
    }

    /// A rate of the 2× mode. A hidden mode has to be kept within 15 s: macOS never offers it
    /// itself, so the monitor might not show it.
    func selectHiDPIRate(_ modeID: Int32) {
        guard let state = modeState, let mode = state.hiDPIRates.first(where: { $0.id == modeID }) else { return }
        modeSetter.select(mode.id, on: state.display, needsConfirmation: mode.isHidden)
    }

    func dismissHiDPIError() {
        hiDPIError = nil
    }

    // MARK: - Sharp Text (HiDPI)

    /// On: the native size at 2×. Off: the native size at 1×. Same refresh rate when it has
    /// one, so the signal to the monitor doesn't change and it doesn't blink.
    func setHiDPI(_ on: Bool) {
        guard !hiDPIBusy, let state = modeState, on != state.hiDPIOn else { return }
        let target = on
            ? DisplayModeCatalog.hiDPINativeMode(modes: state.modes, native: state.native,
                                                 preferredRate: state.current.refreshRate)
            : DisplayModeCatalog.plainNativeMode(modes: state.modes, preferredRate: state.current.refreshRate)
        guard let target else {
            log("sharp text \(on ? "on" : "off"): no \(on ? "2×" : "1×") native mode")
            refresh()
            return
        }
        log("sharp text \(on ? "on" : "off")")
        modeSetter.select(target.id, on: state.display, needsConfirmation: false)
    }

    // MARK: - Add Sizes (override)

    /// Merges the extra sizes into the override file and reconnects the display so macOS
    /// reads it. The display stays in the mode it had (or its 2× native when that mode was
    /// one of the extra sizes and so disappears for a moment).
    func addSizes() {
        guard !hiDPIBusy, let state = modeState, !state.extraSizes.isEmpty else { return }
        hiDPIBusy = true
        Task {
            defer { hiDPIBusy = false }
            let path = HiDPIOverride.path(vendor: state.vendor, product: state.product)
            let key = CinemacSupport.key(vendor: state.vendor, product: state.product)
            var support = CinemacSupport.loadState()
            do {
                let existing = try HiDPIOverride.read(vendor: state.vendor, product: state.product)
                let base = existing ?? HiDPIOverride.newPlist(vendor: state.vendor, product: state.product)
                let wanted = state.extraSizes.flatMap(HiDPIOverride.entries(forHiDPI:))
                let (merged, added) = HiDPIOverride.merging(wanted, into: base)

                var record = support.displays[key]
                if record == nil, !added.isEmpty {
                    let now = Date.now
                    let backup = existing == nil ? nil
                        : try CinemacSupport.backUp(overridePath: path, vendor: state.vendor, product: state.product, at: now)
                    if let backup { log("backed up \(path) to \(backup)") }
                    record = CinemacSupport.DisplayRecord(backupPath: backup, originalExisted: existing != nil, backupDate: now)
                }
                if !added.isEmpty {
                    try await install(merged, at: path)
                    log("wrote \(path): added \(added.count) scale-resolutions entries for "
                        + "\(state.extraSizes.map(\.description).joined(separator: ", ")) HiDPI, "
                        + "kept keys \(merged.keys.filter { $0 != HiDPIOverride.key }.sorted())")
                    if var updated = record {
                        let alreadyOurs = updated.addedScaleResolutions
                        updated.addedScaleResolutions.append(contentsOf: added.filter { !alreadyOurs.contains($0) })
                        support.displays[key] = updated
                        try CinemacSupport.saveState(support)
                    }
                } else {
                    log("the override already has the extra sizes; reconnecting so macOS reads it")
                }
            } catch PrivilegedWriteError.cancelled {
                log("password prompt cancelled, nothing written")
                return
            } catch {
                log("add sizes failed: \(error)")
                hiDPIError = String(localized: "The override file couldn't be written: \(String(describing: error))")
                return
            }
            await reconnect(state)
        }
    }

    private func install(_ plist: [String: Any], at path: String) async throws {
        try await install(data: HiDPIOverride.serialize(plist), at: path)
    }

    /// Through a temp file of ours: the privileged command only ever copies a fixed path.
    private func install(data: Data, at path: String) async throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "cinemac-override-\(UUID().uuidString).plist")
        try data.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await writer.install(temp, at: path)
    }

    // MARK: - Reconnect

    /// Reconnects the display so macOS reads the override again. Before: a mode that is one
    /// of the extra sizes is swapped for the native one at the same scale, since it may vanish.
    /// After: if the display came back in another mode than it had, that mode is selected again.
    private func reconnect(_ state: ModeState) async {
        let wasHiDPI = state.current.isHiDPI
        var keep = state.current
        if state.extraSizes.contains(state.current.size) {
            let native = wasHiDPI
                ? DisplayModeCatalog.hiDPINativeMode(modes: state.modes, native: state.native,
                                                     preferredRate: state.current.refreshRate)
                : DisplayModeCatalog.plainNativeMode(modes: state.modes, preferredRate: state.current.refreshRate)
            if let native {
                modeSetter.keep()
                DisplayModeSetter.apply(native.id, on: state.display) { [weak self] in self?.log($0) }
                keep = native
            }
        }

        log("reconnect begin (display \(state.display), \(String(state.vendor, radix: 16)):\(String(state.product, radix: 16)))")
        do {
            try await DisplayReconnector.reconnect(state.display) { [weak self] in self?.log($0) }
        } catch {
            log("reconnect failed: \(error)")
            hiDPIError = String(localized: "The display couldn't be reconnected (\(error.description)). Unplug it and plug it back in to apply the change.")
            refresh()
            return
        }
        // The display may come back with another ID; find it by vendor and product.
        let id = DisplayReconnector.activeDisplays().first {
            CGDisplayVendorNumber($0) == state.vendor && CGDisplayModelNumber($0) == state.product
        } ?? state.display
        if id != selectedID { select(id) }

        let modes = DisplayModeReader.modes(of: id)
        log("reconnect end: extra sizes \(DisplayModeCatalog.hasHiDPIModes(state.extraSizes, in: modes) ? "present" : "absent")")
        if let current = DisplayModeReader.current(of: id),
           current.size != keep.size || current.isHiDPI != keep.isHiDPI,
           let again = modes.first(where: { $0.size == keep.size && $0.isHiDPI == keep.isHiDPI && $0.hasRate(keep.refreshRate) }) {
            modeSetter.keep()
            DisplayModeSetter.apply(again.id, on: id) { [weak self] in self?.log($0) }
        }
        refresh()
    }

    // MARK: - Restore

    /// Puts the override file back as it was before Cinemac's first change and reconnects.
    func restoreOriginal() {
        guard !hiDPIBusy, let state = modeState, let key = supportKey else { return }
        var support = CinemacSupport.loadState()
        guard let record = support.displays[key] else { return }
        hiDPIBusy = true
        Task {
            defer { hiDPIBusy = false }
            let path = HiDPIOverride.path(vendor: state.vendor, product: state.product)
            do {
                if let backup = record.backupPath {
                    // The exact bytes of the backup, checked to be a plist first.
                    let original = try Data(contentsOf: URL(fileURLWithPath: backup))
                    _ = try HiDPIOverride.parse(original)
                    try await install(data: original, at: path)
                    log("restored \(path) from \(backup)")
                } else {
                    try await writer.remove(path)
                    log("removed \(path) (there was none before Cinemac)")
                }
                support.displays[key] = nil
                try CinemacSupport.saveState(support)
            } catch PrivilegedWriteError.cancelled {
                log("password prompt cancelled, nothing restored")
                return
            } catch {
                log("restore failed: \(error)")
                hiDPIError = String(localized: "The original settings couldn't be restored: \(String(describing: error))")
                return
            }
            await reconnect(state)
        }
    }
}
