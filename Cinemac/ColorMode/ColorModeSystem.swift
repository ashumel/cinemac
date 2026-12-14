import CoreGraphics
import Foundation
import IOKit

/// The system side of Color mode: WindowServer's output modes (SkyLight) and the DCP's live link
/// (IOKit). Every signature was read from the macOS 27.2.1 disassembly and checked against the
/// live link of an AOC 27B1; symbols are resolved at run time so a missing one disables the
/// feature instead of crashing.
///
/// Nothing here writes a file or an EDID. The only call that changes anything is
/// `configure(_:on:)`: one CG transaction completed permanently, after which WindowServer stores
/// the choice (`LinkDescription`) and restores it by itself on connect, wake and unlock.
nonisolated enum ColorModeSystem {
    // MARK: Symbols

    private typealias OutputModeLinks = @convention(c) (
        CGDirectDisplayID, Int32, UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>?
    ) -> CGError
    private typealias ConfigureOutputMode = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, UInt64, UInt64) -> CGError
    private typealias CurrentMode = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias ModeCount = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias ModeDescription = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> CGError
    private typealias VideoInterfaceCreate = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias GetLinkData = @convention(c) (CFTypeRef, UnsafeMutableRawPointer) -> IOReturn

    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    nonisolated(unsafe) private static let ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    /// `(display, modeIndex, LinkDescription *out, int *inOutCount, int *outCurrentIndex)`.
    private static let outputModeLinks = symbol(skyLight, "SLSGetDisplayOutputModeLinkDescriptions", as: OutputModeLinks.self)
    /// `(config, display, LinkDescription)`, the 16-byte struct by value in two registers.
    private static let configureOutputMode = symbol(skyLight, "SLSConfigureDisplayOutputMode", as: ConfigureOutputMode.self)
    /// Returns the mode NUMBER; the output-mode calls take the mode INDEX.
    private static let currentMode = symbol(skyLight, "SLSGetCurrentDisplayMode", as: CurrentMode.self)
    private static let modeCount = symbol(skyLight, "SLSGetNumberOfDisplayModes", as: ModeCount.self)
    private static let modeDescription = symbol(skyLight, "SLSGetDisplayModeDescriptionOfLength", as: ModeDescription.self)
    /// The service must be a `DCPAVVideoInterfaceProxy`. Returns +1.
    private static let videoInterfaceCreate = symbol(ioKit, "IOAVVideoInterfaceCreateWithService", as: VideoInterfaceCreate.self)
    /// Struct output of exactly 256 bytes. Read-only.
    private static let getLinkData = symbol(ioKit, "IOAVVideoInterfaceGetLinkData", as: GetLinkData.self)

    static var isAvailable: Bool {
        outputModeLinks != nil && configureOutputMode != nil && currentMode != nil && modeCount != nil
            && modeDescription != nil && videoInterfaceCreate != nil && getLinkData != nil
    }

    // MARK: WindowServer output modes

    struct OutputModes: Equatable, Sendable {
        var links: [WindowServerLink]
        /// Index into `links` of the link in use, if WindowServer reports a valid one.
        var currentIndex: Int?

        var current: WindowServerLink? { currentIndex.map { links[$0] } }
    }

    /// The link descriptions WindowServer offers for the display's current mode.
    static func outputModes(of id: CGDirectDisplayID) -> OutputModes? {
        guard let outputModeLinks, let index = currentModeIndex(of: id) else { return nil }
        let capacity: Int32 = 32
        var count = capacity
        var current: Int32 = -1
        var buffer = [UInt8](repeating: 0, count: Int(capacity) * 16)
        let error = buffer.withUnsafeMutableBytes { outputModeLinks(id, index, $0.baseAddress!, &count, &current) }
        guard error == .success else { return nil }
        let links = buffer.withUnsafeBytes { raw in
            (0..<Int(max(0, min(count, capacity)))).map { i in
                WindowServerLink(words: (0..<4).map { raw.loadUnaligned(fromByteOffset: i * 16 + $0 * 4, as: UInt32.self) })
            }
        }
        let currentIndex = links.indices.contains(Int(current)) ? Int(current) : nil
        return OutputModes(links: links, currentIndex: currentIndex)
    }

    /// Selects `link` in one permanent transaction: one link retrain (one blink).
    static func configure(_ link: WindowServerLink, on id: CGDirectDisplayID) -> CGError {
        guard let configureOutputMode else { return .notImplemented }
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success else { return begin }
        let (a, b) = link.registers
        let step = configureOutputMode(config, id, a, b)
        guard step == .success else {
            CGCancelDisplayConfiguration(config)
            return step
        }
        return CGCompleteDisplayConfiguration(config, .permanently)
    }

    /// The mode description struct: the mode number is its first Int32.
    private static func currentModeIndex(of id: CGDirectDisplayID) -> Int32? {
        guard let currentMode, let modeCount, let modeDescription else { return nil }
        var number: Int32 = -1
        var total: Int32 = 0
        guard currentMode(id, &number) == .success, modeCount(id, &total) == .success, total > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 212)
        for index in 0..<total {
            let found = buffer.withUnsafeMutableBytes { raw -> Bool in
                modeDescription(id, index, raw.baseAddress!, 212) == .success
                    && raw.loadUnaligned(fromByteOffset: 0, as: Int32.self) == number
            }
            if found { return index }
        }
        return nil
    }

    // MARK: Live link

    /// Reads the live link through the display's `DCPAVVideoInterfaceProxy`. An unreadable link
    /// (`0xe00002d7` while asleep or retraining) is `.noLink`, never an error.
    static func liveLink(videoInterfaceEntryID entryID: UInt64) -> LinkObservation {
        guard let videoInterfaceCreate, let getLinkData,
              let matching = IORegistryEntryIDMatching(entryID) else { return .noLink }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return .noLink }
        defer { IOObjectRelease(service) }
        guard let interface = videoInterfaceCreate(kCFAllocatorDefault, service)?.takeRetainedValue() else { return .noLink }
        var raw = [UInt8](repeating: 0, count: LiveLinkData.size)
        let status = raw.withUnsafeMutableBytes { getLinkData(interface, $0.baseAddress!) }
        guard status == kIOReturnSuccess, raw.contains(where: { $0 != 0 }), let data = LiveLinkData(raw: raw) else {
            return .noLink
        }
        return .link(data.format)
    }

    // MARK: Registry

    struct DisplayNodes: Equatable, Sendable {
        var videoInterfaceEntryID: UInt64?
        var edid: [UInt8]?
    }

    /// The display's video interface (for the live link) and its EDID, matched by vendor +
    /// product + serial. The proxies are rebuilt on every link bring-up, so look them up again
    /// each time instead of caching an entry ID.
    static func nodes(vendor: UInt32, product: UInt32, serial: UInt32, displayID: CGDirectDisplayID) -> DisplayNodes {
        let snapshot = IORegistryReader.snapshot()
        let key = DisplayMatcher.Key(displayID: displayID, vendor: vendor, model: product, serial: serial, isBuiltin: false)
        let match = DisplayMatcher.match(key, in: snapshot)
        var nodes = DisplayNodes()
        nodes.edid = match.port.value?.edidBytes.map { [UInt8]($0) }
        if let provider = match.framebuffer.value?.providerName, !provider.isEmpty {
            let interfaces = IORegistryReader.services(matching: "DCPAVVideoInterfaceProxy")
            nodes.videoInterfaceEntryID = interfaces.first { ($0.parentName ?? "").hasPrefix(provider + ":") }?.id
        }
        return nodes
    }
}
