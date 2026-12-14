import CoreGraphics
import SwiftUI

/// One display mode as CoreGraphics (or WindowServer's raw list) reports it. A plain value, so
/// the list building below is pure and works on sample data.
nonisolated struct CGModeInfo: Identifiable, Hashable, Sendable {
    /// `CGDisplayModeGetIODisplayModeID`, unique per display.
    var id: Int32
    /// Size in points.
    var width: Int
    var height: Int
    /// Backing size in pixels.
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshRate: Double
    var ioFlags: UInt32
    var isUsableForDesktopGUI: Bool
    /// In WindowServer's own list but not in `CGDisplayCopyAllDisplayModes`, which leaves out
    /// modes without the Safe flag. macOS keeps 2× variants of the panel's timings there,
    /// 1920 × 1080 HiDPI on a 1080p panel among them: the mode BetterDisplay's HiDPI switch
    /// selects. Applied by mode number (`DisplayModeSetter`).
    var isHidden = false

    /// IOGraphics `kDisplayModeNativeFlag`: the panel's own pixel size.
    static let nativeFlag: UInt32 = 0x0200_0000
    /// IOGraphics `kDisplayModeValidForMirroringFlag`. On the AOC 27B1 it marks the hidden 2×
    /// variants of the panel's timings (and stays on such a mode while it is current); modes
    /// from our `scale-resolutions` entries don't carry it, so those are told apart by size.
    static let overrideFlag: UInt32 = 0x0020_0000

    var size: DisplaySize { DisplaySize(width: width, height: height) }
    var pixelSize: DisplaySize { DisplaySize(width: pixelWidth, height: pixelHeight) }
    /// Rendered at twice its point size.
    var isHiDPI: Bool { pixelWidth >= width * 2 && pixelHeight >= height * 2 }
    var isNativeFlagged: Bool { ioFlags & Self.nativeFlag != 0 }
    var isFromOverride: Bool { ioFlags & Self.overrideFlag != 0 }

    func hasRate(_ rate: Double) -> Bool { abs(refreshRate - rate) < 0.01 }

    init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int,
         refreshRate: Double, ioFlags: UInt32, isUsableForDesktopGUI: Bool = true, isHidden: Bool = false) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
        self.ioFlags = ioFlags
        self.isUsableForDesktopGUI = isUsableForDesktopGUI
        self.isHidden = isHidden
    }

    init(_ mode: CGDisplayMode) {
        self.init(id: mode.ioDisplayModeID, width: mode.width, height: mode.height,
                  pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight,
                  refreshRate: mode.refreshRate, ioFlags: mode.ioFlags,
                  isUsableForDesktopGUI: mode.isUsableForDesktopGUI())
    }
}

nonisolated struct DisplaySize: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    var width: Int
    var height: Int

    var description: String { "\(width)×\(height)" }
    /// "1920 × 1080", as System Settings writes it.
    var title: String { "\(width) × \(height)" }

    /// Largest first, the order System Settings lists sizes in.
    static func < (lhs: DisplaySize, rhs: DisplaySize) -> Bool {
        lhs.width != rhs.width ? lhs.width < rhs.width : lhs.height < rhs.height
    }

    func hasAspectRatio(of other: DisplaySize) -> Bool {
        guard height > 0, other.height > 0 else { return false }
        let ratio = Double(width) / Double(height)
        let otherRatio = Double(other.width) / Double(other.height)
        return abs(ratio - otherRatio) / otherRatio < 0.02
    }
}

/// Builds the resolution list (HiDPI off) and the thumbnails (HiDPI on) from a display's modes.
/// Pure: no CoreGraphics calls, no state.
nonisolated enum DisplayModeCatalog {
    struct Entry: Identifiable, Hashable, Sendable {
        var id: Int32 { mode.id }
        var mode: CGModeInfo
        /// The panel's native size: "(Default)".
        var isDefault: Bool
        /// A plain mode whose size also exists rendered at 2×: "(low resolution)".
        var isLowResolution: Bool
        /// Its size is listed at more than one refresh rate: the rate goes in the label.
        var showsRate: Bool
        /// Appears without Show All Resolutions. Anything else asks the user to keep it.
        var isInShortList: Bool
        /// The current mode is a HiDPI one that the list otherwise has no row for.
        var isHiDPIExtra: Bool = false
    }

    /// The HiDPI sizes Add Sizes… writes to the override, in points (backing is 2×). macOS has
    /// no 2× modes between 1024 × 576 and native on a 1080p panel; these fill the gap. Sizes of
    /// native or more can't be added: macOS ignores backings of 2× native and up.
    static let extraHiDPISizes: [DisplaySize] = [
        DisplaySize(width: 1280, height: 720),
        DisplaySize(width: 1440, height: 810),
        DisplaySize(width: 1600, height: 900),
    ]

    /// Most thumbnails shown at once, as in System Settings.
    static let maxThumbnails = 5

    /// The panel's native 1× mode: flagged native by IOGraphics, else the largest plain mode.
    static func nativeMode(in modes: [CGModeInfo]) -> CGModeInfo? {
        let plain = modes.filter { !$0.isHiDPI && $0.isUsableForDesktopGUI && $0.width == $0.pixelWidth }
        return plain.filter(\.isNativeFlagged).max { $0.size < $1.size || ($0.size == $1.size && $0.refreshRate < $1.refreshRate) }
            ?? plain.max { $0.size < $1.size || ($0.size == $1.size && $0.refreshRate < $1.refreshRate) }
    }

    /// The extra sizes that make sense for a panel of this native size: its aspect ratio (the
    /// list above is 16:9) and smaller than native.
    static func extraHiDPISizes(forNative native: DisplaySize) -> [DisplaySize] {
        extraHiDPISizes.filter { $0.hasAspectRatio(of: native) && $0.width < native.width }
    }

    /// True when macOS itself already offers real HiDPI modes for this display (4K and up),
    /// so the Sharp Text switch makes no sense.
    ///
    /// A HiDPI mode counts when its backing is at least the native size, it isn't hidden, it
    /// doesn't come from an override (`ownSizes`: the sizes the override file lists, plus
    /// ours; `overrideFlag` for modes injected some other way), and its point
    /// size is more than 0.6 × native. The last rule is needed because macOS adds a couple of
    /// 2× modes to every display: 960 × 540 (exactly half of 1080p) and 1024 × 576 (backing
    /// 2048 × 1152) on the AOC. A 4K panel's own modes (2560 × 1440 and up) pass easily.
    static func offersNativeHiDPI(modes: [CGModeInfo], native: CGModeInfo,
                                  ownSizes: Set<DisplaySize>) -> Bool {
        modes.contains { mode in
            mode.isHiDPI && !mode.isHidden && !mode.isFromOverride && !ownSizes.contains(mode.size)
                && mode.pixelWidth >= native.pixelWidth && mode.pixelHeight >= native.pixelHeight
                && Double(mode.width) > 0.6 * Double(native.width)
        }
    }

    /// The resolution list macOS shows for a non-Retina display.
    ///
    /// - Short list: modes usable for the desktop, with the native aspect ratio and the current
    ///   refresh rate, one per point size, largest first. `systemShortSizes`, when given, is
    ///   macOS's own short list (MonitorPanel): only those sizes are kept, which drops the
    ///   in-between sizes macOS adds (1344 × 756 and 1024 × 576 on a 1080p panel).
    /// - Show all: also other aspect ratios, low-resolution duplicates and every rate.
    /// - The current mode is always listed, even when only Show All would show it.
    ///
    /// Within one size the 2× mode is the plain entry and the 1× one the "(low resolution)"
    /// duplicate, as in System Settings. Hidden modes and the 2× modes of `extraSizes` (what Add
    /// Sizes… made) are left out: they belong to the HiDPI picker, so a click in this list never
    /// turns Sharp Text on.
    static func resolutionList(modes: [CGModeInfo], current: CGModeInfo, showAll: Bool,
                               systemShortSizes: Set<DisplaySize>? = nil,
                               extraSizes: Set<DisplaySize> = []) -> [Entry] {
        guard let native = nativeMode(in: modes) else { return [] }
        let candidates = modes.filter {
            $0.isUsableForDesktopGUI && !$0.isFromOverride && !$0.isHidden
                && !($0.isHiDPI && extraSizes.contains($0.size))
        }
        let hiDPISizes = Set(candidates.filter(\.isHiDPI).map(\.size))

        func isLowResolution(_ mode: CGModeInfo) -> Bool {
            !mode.isHiDPI && mode.size != native.size && hiDPISizes.contains(mode.size)
        }

        // Short list: one mode per size, preferring 2×, then the current mode.
        var short: [DisplaySize: CGModeInfo] = [:]
        for mode in candidates where mode.size.hasAspectRatio(of: native.size) && mode.hasRate(current.refreshRate) {
            if let systemShortSizes, !systemShortSizes.contains(mode.size) { continue }
            if mode.size == native.size && mode.isHiDPI { continue }
            if let existing = short[mode.size] {
                let better = (mode.id == current.id)
                    || (existing.id != current.id && mode.isHiDPI && !existing.isHiDPI && mode.size != native.size)
                if better { short[mode.size] = mode }
            } else {
                short[mode.size] = mode
            }
        }
        let shortIDs = Set(short.values.map(\.id))

        var listed: [CGModeInfo]
        if showAll {
            listed = candidates
        } else {
            listed = Array(short.values)
        }
        if !listed.contains(where: { $0.id == current.id }) {
            listed.append(current)
        }

        // Rates per (size, low-res) row, to know when the label needs the rate.
        var ratesPerRow: [String: Set<Int>] = [:]
        func rowKey(_ mode: CGModeInfo) -> String {
            "\(mode.size)-\(isLowResolution(mode))-\(mode.isHiDPI && mode.isFromOverride)"
        }
        for mode in listed {
            ratesPerRow[rowKey(mode), default: []].insert(Int((mode.refreshRate * 100).rounded()))
        }

        // "(Default)" goes on one row: the native size at the current rate when it has it.
        let defaultRate = candidates.contains { $0.size == native.size && !$0.isHiDPI && $0.hasRate(current.refreshRate) }
            ? current.refreshRate : native.refreshRate

        // One entry per (size, low-res, rate); when two modes share all three, keep the current.
        var seen: [String: Int] = [:]
        var entries: [Entry] = []
        for mode in listed {
            let key = "\(rowKey(mode))-\(Int((mode.refreshRate * 100).rounded()))"
            let entry = Entry(
                mode: mode,
                isDefault: mode.size == native.size && !mode.isHiDPI && mode.hasRate(defaultRate),
                isLowResolution: isLowResolution(mode),
                showsRate: showAll && (ratesPerRow[rowKey(mode)]?.count ?? 0) > 1,
                isInShortList: shortIDs.contains(mode.id),
                isHiDPIExtra: mode.id == current.id && mode.isFromOverride
            )
            if let index = seen[key] {
                if mode.id == current.id { entries[index] = entry }
                continue
            }
            seen[key] = entries.count
            entries.append(entry)
        }
        return entries.sorted { a, b in
            if a.mode.size != b.mode.size { return a.mode.size > b.mode.size }
            if a.isHiDPIExtra != b.isHiDPIExtra { return a.isHiDPIExtra }
            if a.isLowResolution != b.isLowResolution { return !a.isLowResolution }
            return a.mode.refreshRate > b.mode.refreshRate
        }
    }

    /// The thumbnails shown with HiDPI on, smallest first ("Larger Text" … "More Space").
    ///
    /// Every 2× size with the panel's aspect ratio from half the native width up to native:
    /// macOS's own (visible or hidden) and any an override added. One mode per size, at the
    /// current rate when it has it. With more than five sizes, five spread evenly, always
    /// with the smallest, native and the current one.
    static func hiDPIThumbnails(modes: [CGModeInfo], current: CGModeInfo, native: DisplaySize) -> [Entry] {
        var bySize: [DisplaySize: CGModeInfo] = [:]
        for mode in modes where mode.isHiDPI && (mode.isUsableForDesktopGUI || mode.id == current.id)
            && mode.size.hasAspectRatio(of: native)
            && mode.width * 2 >= native.width && mode.width <= native.width {
            guard let existing = bySize[mode.size] else {
                bySize[mode.size] = mode
                continue
            }
            func rank(_ mode: CGModeInfo) -> Double {
                (mode.id == current.id ? 4000 : 0) + (mode.hasRate(current.refreshRate) ? 2000 : 0)
                    + (mode.isHidden ? 0 : 1000) + mode.refreshRate
            }
            if rank(mode) > rank(existing) { bySize[mode.size] = mode }
        }
        let sizes = bySize.keys.sorted()
        var picked = Array(sizes.indices)
        if sizes.count > maxThumbnails {
            let last = sizes.count - 1
            picked = (0..<maxThumbnails).map { Int((Double($0 * last) / Double(maxThumbnails - 1)).rounded()) }
            if let currentIndex = sizes.firstIndex(of: current.size), current.isHiDPI, !picked.contains(currentIndex) {
                // Swap the current size in for its nearest inner neighbour.
                let inner = picked.indices.dropFirst().dropLast()
                if let slot = inner.min(by: { abs(picked[$0] - currentIndex) < abs(picked[$1] - currentIndex) }) {
                    picked[slot] = currentIndex
                    picked.sort()
                }
            }
        }
        return picked.map { index in
            let mode = bySize[sizes[index]]!
            return Entry(mode: mode, isDefault: mode.size == native, isLowResolution: false,
                         showsRate: false, isInShortList: true)
        }
    }

    /// The 2× mode of the native size, for turning HiDPI on: current rate preferred, then a
    /// visible mode over a hidden one. On a 1080p panel it is usually hidden (1920 × 1080 at
    /// 3840 × 2160).
    static func hiDPINativeMode(modes: [CGModeInfo], native: CGModeInfo,
                                preferredRate: Double) -> CGModeInfo? {
        let matches = modes.filter { $0.isHiDPI && $0.size == native.size && $0.isUsableForDesktopGUI }
        func rank(_ mode: CGModeInfo) -> Double {
            (mode.hasRate(preferredRate) ? 2000 : 0) + (mode.isHidden ? 0 : 1000) + mode.refreshRate
        }
        return matches.max { rank($0) < rank($1) }
    }

    /// The native 1× mode at this rate if it has it, for turning HiDPI off.
    static func plainNativeMode(modes: [CGModeInfo], preferredRate: Double) -> CGModeInfo? {
        guard let native = nativeMode(in: modes) else { return nil }
        let matches = modes.filter { !$0.isHiDPI && $0.size == native.size && $0.isUsableForDesktopGUI }
        return matches.first { $0.hasRate(preferredRate) } ?? native
    }

    /// Refresh rates for a 2× mode, fastest first, one mode per rate (the current one, else a
    /// visible one). Only rates a visible 1× mode of the same size has: macOS keeps 2× variants
    /// of every timing in the EDID, and on the AOC 27B1 the 75/72/70/56 Hz ones at 1920 × 1080
    /// match the VGA timings (800 × 600, 1024 × 768), not a 1080p signal.
    static func hiDPIRates(modes: [CGModeInfo], current: CGModeInfo) -> [CGModeInfo] {
        guard current.isHiDPI else { return [] }
        let plainRates = modes
            .filter { !$0.isHiDPI && !$0.isHidden && $0.size == current.size && $0.isUsableForDesktopGUI }
            .map { Int($0.refreshRate.rounded()) }
        let candidates = modes.filter { mode in
            mode.isHiDPI && mode.size == current.size && mode.isUsableForDesktopGUI
                && (mode.id == current.id || plainRates.contains(Int(mode.refreshRate.rounded())))
        }
        func rank(_ mode: CGModeInfo) -> Int { mode.id == current.id ? 2 : mode.isHidden ? 0 : 1 }
        var best: [Int: CGModeInfo] = [:]
        for mode in candidates {
            let rate = Int(mode.refreshRate.rounded())
            if let kept = best[rate], rank(kept) >= rank(mode) { continue }
            best[rate] = mode
        }
        return best.values.sorted { $0.refreshRate > $1.refreshRate }
    }

    /// True when every size in `sizes` exists as a 2× mode: the extra sizes are live.
    static func hasHiDPIModes(_ sizes: some Collection<DisplaySize>, in modes: [CGModeInfo]) -> Bool {
        let available = Set(modes.filter(\.isHiDPI).map(\.size))
        return !sizes.isEmpty && sizes.allSatisfy(available.contains)
    }
}

// MARK: - Sample data

nonisolated extension DisplayModeCatalog {
    /// The AOC 27B1's modes (1920 × 1080, HDMI, 60/50 Hz) as CoreGraphics listed them with
    /// `kCGDisplayShowDuplicateLowResolutionModes`, the hidden 2× ones from WindowServer's raw
    /// list, and the HiDPI ones Add Sizes… makes.
    static func sampleAOCModes(withOverride: Bool) -> [CGModeInfo] {
        var modes: [CGModeInfo] = []
        func add(_ id: Int32, _ w: Int, _ h: Int, _ pw: Int, _ ph: Int, _ rate: Double, _ flags: UInt32,
                 gui: Bool = true, hidden: Bool = false) {
            modes.append(CGModeInfo(id: id, width: w, height: h, pixelWidth: pw, pixelHeight: ph,
                                    refreshRate: rate, ioFlags: flags, isUsableForDesktopGUI: gui, isHidden: hidden))
        }
        add(0, 800, 600, 800, 600, 75, 0x3); add(1, 800, 600, 800, 600, 72, 0x3)
        add(2, 800, 600, 800, 600, 60, 0x3); add(3, 800, 600, 1600, 1200, 60, 0x3)
        add(4, 800, 600, 800, 600, 56, 0x3); add(5, 800, 600, 1600, 1200, 50, 0x3)
        add(6, 800, 600, 800, 600, 50, 0x3); add(7, 840, 525, 1680, 1050, 60, 0x3)
        add(8, 960, 540, 1920, 1080, 60, 0x0200_0003); add(9, 960, 540, 960, 540, 60, 0x3)
        add(10, 960, 540, 1920, 1080, 50, 0x0200_0003); add(11, 960, 540, 960, 540, 50, 0x3)
        add(12, 1024, 576, 2048, 1152, 60, 0x3); add(13, 1024, 576, 1024, 576, 60, 0x3)
        add(14, 1024, 576, 2048, 1152, 50, 0x3); add(15, 1024, 576, 1024, 576, 50, 0x3)
        add(16, 1024, 768, 1024, 768, 75, 0x3); add(17, 1024, 768, 1024, 768, 70, 0x3)
        add(18, 1024, 768, 1024, 768, 60, 0x3); add(19, 1024, 768, 1024, 768, 50, 0x3)
        add(20, 1280, 720, 1280, 720, 60, 0x3); add(21, 1280, 720, 1280, 720, 50, 0x3)
        add(22, 1280, 960, 1280, 960, 60, 0x3); add(23, 1280, 960, 1280, 960, 50, 0x3)
        add(24, 1280, 1024, 1280, 1024, 75, 0x3); add(25, 1280, 1024, 1280, 1024, 60, 0x3)
        add(26, 1344, 756, 1344, 756, 60, 0x3); add(27, 1344, 756, 1344, 756, 50, 0x3)
        add(28, 1344, 1008, 1344, 1008, 60, 0x3); add(29, 1344, 1008, 1344, 1008, 50, 0x3)
        add(30, 1440, 900, 1440, 900, 60, 0x3); add(31, 1600, 900, 1600, 900, 60, 0x3)
        add(32, 1600, 900, 1600, 900, 50, 0x3); add(35, 1680, 1050, 1680, 1050, 60, 0x3)
        add(36, 1920, 1080, 1920, 1080, 60, 0x0200_0007); add(37, 1920, 1080, 1920, 1080, 50, 0x0200_0003)
        add(58, 400, 300, 800, 600, 60, 0x1, gui: false)
        add(69, 640, 360, 1280, 720, 60, 0x1, gui: false)
        add(52, 1344, 756, 2688, 1512, 60, 0x0020_0001, hidden: true)
        add(53, 1344, 756, 2688, 1512, 50, 0x0020_0001, hidden: true)
        add(60, 1920, 1080, 3840, 2160, 70, 0x0020_0001, hidden: true)
        add(61, 1920, 1080, 3840, 2160, 60, 0x0020_0001, hidden: true)
        add(63, 1920, 1080, 3840, 2160, 50, 0x0020_0001, hidden: true)
        if withOverride {
            var id: Int32 = 100
            for size in extraHiDPISizes {
                for rate in [60.0, 50.0] {
                    add(id, size.width, size.height, size.width * 2, size.height * 2, rate, 0x3)
                    id += 1
                }
            }
        }
        return modes
    }

    /// macOS's own short list for the AOC (`-[MPDisplay resolutionsOfType:0]`).
    static let sampleAOCSystemShortSizes: Set<DisplaySize> = [
        DisplaySize(width: 1920, height: 1080), DisplaySize(width: 1600, height: 900),
        DisplaySize(width: 1280, height: 720), DisplaySize(width: 960, height: 540),
    ]
}

#Preview("Catalog — AOC sample") {
    let modes = DisplayModeCatalog.sampleAOCModes(withOverride: true)
    let current = modes.first { $0.id == 36 }!
    let short = DisplayModeCatalog.resolutionList(modes: modes, current: current, showAll: false,
                                                  systemShortSizes: DisplayModeCatalog.sampleAOCSystemShortSizes)
    let all = DisplayModeCatalog.resolutionList(modes: modes, current: current, showAll: true)
    let steps = DisplayModeCatalog.hiDPIThumbnails(modes: modes, current: current,
                                                   native: DisplaySize(width: 1920, height: 1080))
    return ScrollView {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "Short list").font(.headline)
            ForEach(short) { Text(verbatim: "\($0.mode.size.title)\($0.isDefault ? " (Default)" : "")") }
            Text(verbatim: "Show all").font(.headline).padding(.top)
            ForEach(all) { entry in
                Text(verbatim: "\(entry.mode.size.title)\(entry.isLowResolution ? " (low resolution)" : "")\(entry.showsRate ? ", \(Int(entry.mode.refreshRate)) Hz" : "")")
            }
            Text(verbatim: "HiDPI thumbnails").font(.headline).padding(.top)
            ForEach(steps) { Text(verbatim: "\($0.mode.size.title) @ \($0.mode.pixelSize)\($0.mode.isHidden ? " (hidden)" : "")") }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(width: 320, height: 640)
}
