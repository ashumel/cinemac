import CoreGraphics
import Foundation
import Observation

/// Reads a display's modes from CoreGraphics and switches between them. Changes are made
/// `.permanently`: WindowServer stores them and restores them after sleep, unlock and reboot
/// on its own, so Cinemac never has to re-apply anything.
enum DisplayModeReader {
    /// Every mode, low-resolution duplicates included, plus the hidden 2× ones, as plain values.
    static func modes(of id: CGDirectDisplayID) -> [CGModeInfo] {
        let visible = cgModes(of: id).map(CGModeInfo.init)
        return visible + WindowServerModes.hidden(of: id, visible: visible)
    }

    static func current(of id: CGDirectDisplayID) -> CGModeInfo? {
        CGDisplayCopyDisplayMode(id).map(CGModeInfo.init)
    }

    fileprivate static func cgModes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        var modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        // The current mode isn't always in the list (e.g. one another app injected).
        if let current = CGDisplayCopyDisplayMode(id),
           !modes.contains(where: { $0.ioDisplayModeID == current.ioDisplayModeID }) {
            modes.append(current)
        }
        return modes
    }
}

/// Applies modes and, for risky ones, waits for the user to keep them.
@MainActor
@Observable
final class DisplayModeSetter {
    /// A mode waiting for Keep; the previous one comes back when time runs out.
    struct Pending: Equatable {
        var display: CGDirectDisplayID
        var previous: Int32
        var secondsLeft: Int
    }

    static let confirmationSeconds = 15

    private(set) var pending: Pending?
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored var log: (String) -> Void = { _ in }
    /// Called after every change this setter makes, so the UI can re-read.
    @ObservationIgnored var didChange: () -> Void = {}

    /// Switches `id` to the mode with this `ioDisplayModeID`, permanently. A hidden mode (not in
    /// `CGDisplayCopyAllDisplayModes`) goes by its number through `CGSConfigureDisplayMode`,
    /// which is all `CGConfigureDisplayWithDisplayMode` sends WindowServer anyway.
    @discardableResult
    static func apply(_ modeID: Int32, on id: CGDirectDisplayID, log: (String) -> Void) -> Bool {
        let visible = DisplayModeReader.cgModes(of: id).first { $0.ioDisplayModeID == modeID }
        let info = visible.map(CGModeInfo.init)
            ?? DisplayModeReader.modes(of: id).first { $0.id == modeID && $0.isHidden }
        guard let info else {
            log("mode: \(modeID) not found on display \(id)")
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        let set = visible.map { CGConfigureDisplayWithDisplayMode(config, id, $0, nil) }
            ?? WindowServerModes.configure(config, display: id, modeNumber: modeID)
        guard set == .success else {
            CGCancelDisplayConfiguration(config)
            log("mode: configure \(modeID) failed (\(set.rawValue))")
            return false
        }
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        log("mode: display \(id) → \(info.width)×\(info.height)\(info.isHiDPI ? " HiDPI" : "")\(info.isHidden ? " (hidden)" : "") "
            + "@\(Int(info.refreshRate.rounded())) Hz (id \(modeID)) permanently: \(result == .success ? "ok" : "error \(result.rawValue)")")
        return result == .success
    }

    /// Applies `modeID`. When `needsConfirmation`, the user has 15 s to keep it.
    func select(_ modeID: Int32, on id: CGDirectDisplayID, needsConfirmation: Bool) {
        guard let current = DisplayModeReader.current(of: id), current.id != modeID else { return }
        // Going back to the mode we'd revert to anyway ends the countdown.
        if let pending, pending.display == id, pending.previous == modeID {
            Self.apply(modeID, on: id, log: log)
            keep()
            didChange()
            return
        }
        let previous = pending?.display == id ? pending!.previous : current.id
        guard Self.apply(modeID, on: id, log: log) else { didChange(); return }
        didChange()
        guard needsConfirmation else {
            keep()
            return
        }
        pending = Pending(display: id, previous: previous, secondsLeft: Self.confirmationSeconds)
        countdown?.cancel()
        countdown = Task { [weak self] in
            for _ in 0..<Self.confirmationSeconds {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.pending?.secondsLeft -= 1
            }
            self?.log("mode: not kept within \(Self.confirmationSeconds) s, reverting")
            self?.revert()
        }
    }

    func keep() {
        countdown?.cancel()
        pending = nil
    }

    func revert() {
        countdown?.cancel()
        guard let pending else { return }
        self.pending = nil
        Self.apply(pending.previous, on: pending.display, log: log)
        didChange()
    }
}

/// WindowServer's own mode list, which `CGDisplayCopyAllDisplayModes` filters: it drops modes
/// without the Safe flag, among them the 2× variants macOS keeps of the panel's timings
/// (1920 × 1080 at 3840 × 2160 on a 1080p panel). Read with the private
/// `CGSGetDisplayModeDescriptionOfLength`, as display utilities do.
enum WindowServerModes {
    /// The mode description struct: number, flags, width, height, depth (5 × UInt32), 170 bytes
    /// we don't use, refresh rate (UInt16), 16 more bytes, density (Float32). 212 bytes.
    private static let descriptionLength = 212
    private static let rateOffset = 190
    private static let densityOffset = 208

    private typealias Count = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias Describe = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> CGError
    private typealias Configure = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Int32) -> CGError

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) } // RTLD_DEFAULT
    }

    private static let count = symbol("CGSGetNumberOfDisplayModes", as: Count.self)
    private static let describe = symbol("CGSGetDisplayModeDescriptionOfLength", as: Describe.self)
    private static let configureMode = symbol("CGSConfigureDisplayMode", as: Configure.self)

    private struct RawMode {
        var number: Int32
        var flags: UInt32
        var width: Int
        var height: Int
        var refreshRate: Int
        var density: Float
    }

    private static func rawModes(of id: CGDirectDisplayID) -> [RawMode] {
        guard let count, let describe else { return [] }
        var total: Int32 = 0
        guard count(id, &total) == .success, total > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: descriptionLength)
        return (0..<total).compactMap { index in
            buffer.withUnsafeMutableBytes { raw -> RawMode? in
                guard describe(id, index, raw.baseAddress!, Int32(descriptionLength)) == .success else { return nil }
                return RawMode(
                    number: raw.loadUnaligned(fromByteOffset: 0, as: Int32.self),
                    flags: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
                    width: Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                    height: Int(raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                    refreshRate: Int(raw.loadUnaligned(fromByteOffset: rateOffset, as: UInt16.self)),
                    density: raw.loadUnaligned(fromByteOffset: densityOffset, as: Float32.self)
                )
            }
        }
    }

    /// The hidden 2× modes: valid (flag 0x1), not in `visible`, density 2. Nothing when the
    /// struct doesn't read back the visible modes as CoreGraphics reports them, so a layout
    /// change in a future macOS hides the extra modes instead of offering garbage.
    static func hidden(of id: CGDirectDisplayID, visible: [CGModeInfo]) -> [CGModeInfo] {
        let raw = rawModes(of: id)
        let visibleByID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let checked = raw.filter { visibleByID[$0.number] != nil }
        guard !checked.isEmpty, checked.allSatisfy({ mode in
            let info = visibleByID[mode.number]!
            return info.width == mode.width && info.height == mode.height
                && abs(Double(info.pixelWidth) - Double(mode.width) * Double(mode.density)) < 1
        }) else { return [] }
        let validFlag: UInt32 = 0x1
        /// Set on WindowServer's internal stand-ins (400 × 300 and the like), never shown.
        let internalFlag: UInt32 = 0x4000_0000
        return raw.compactMap { mode in
            guard visibleByID[mode.number] == nil, abs(mode.density - 2) < 0.01,
                  mode.flags & validFlag != 0, mode.flags & internalFlag == 0,
                  mode.width > 0, mode.height > 0 else { return nil }
            return CGModeInfo(id: mode.number, width: mode.width, height: mode.height,
                              pixelWidth: mode.width * 2, pixelHeight: mode.height * 2,
                              refreshRate: Double(mode.refreshRate), ioFlags: mode.flags,
                              isUsableForDesktopGUI: true, isHidden: true)
        }
    }

    static func configure(_ config: CGDisplayConfigRef?, display: CGDirectDisplayID, modeNumber: Int32) -> CGError {
        guard let configureMode else { return .notImplemented }
        return configureMode(config, display, modeNumber)
    }
}
