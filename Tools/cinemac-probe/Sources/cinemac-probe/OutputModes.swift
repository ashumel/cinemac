import CoreGraphics
import Foundation

/// WindowServer's link description: what goes over the cable for a display mode.
/// 16 bytes, four UInt32. Field order and values as reported by open-source users of the API
/// (fortemoh/dusk-macos, olekovin/mac-rgb-lock#1); the probe prints the raw words too, so the
/// interpretation can be checked against the live link (`IOAVVideoInterfaceGetLinkData`).
///
///     +0 bitDepth (bpc)   +4 range (1 = full, 0 = limited)   +8 EOTF (0 = SDR)
///     +12 encoding (0 = RGB, 1 = YCbCr 4:4:4, 2 = YCbCr 4:2:2)
struct LinkDescription: Equatable, CustomStringConvertible {
    var words: [UInt32]   // exactly 4

    init(words: [UInt32]) { self.words = words }

    init(raw: UnsafeRawBufferPointer) {
        words = (0..<4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
    }

    var bitDepth: UInt32 { words[0] }
    var range: UInt32 { words[1] }
    var eotf: UInt32 { words[2] }
    var encoding: UInt32 { words[3] }

    /// The two register halves SLSConfigureDisplayOutputMode takes (little-endian packing).
    var registers: (UInt64, UInt64) {
        (UInt64(words[0]) | UInt64(words[1]) << 32, UInt64(words[2]) | UInt64(words[3]) << 32)
    }

    var isRGBFullSDR: Bool { encoding == 0 && range == 1 && eotf == 0 }

    var encodingName: String {
        switch encoding {
        case 0: "RGB"
        case 1: "YCbCr 4:4:4"
        case 2: "YCbCr 4:2:2"
        case 3: "YCbCr 4:2:0?"
        default: "encoding \(encoding)"
        }
    }

    var rangeName: String { range == 1 ? "Full" : range == 0 ? "Limited" : "range \(range)" }

    var description: String {
        "\(encodingName) \(rangeName) \(bitDepth) bpc EOTF \(eotf)  raw [\(words.map { String($0) }.joined(separator: " "))]"
    }
}

struct RawMode {
    var index: Int32
    var number: Int32
    var flags: UInt32
    var width: Int
    var height: Int
    var refreshRate: Int
    var density: Float
}

enum OutputModes {
    /// The mode description struct (212 bytes): number, flags, width, height, depth (5 × UInt32),
    /// refresh rate at 190 (UInt16), density at 208 (Float32). Same layout the app already uses.
    static let descriptionLength = 212

    static func modes(of id: CGDirectDisplayID) -> [RawMode] {
        guard let count = PrivateAPI.modeCount, let describe = PrivateAPI.modeDescription else { return [] }
        var total: Int32 = 0
        guard count(id, &total) == .success, total > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: descriptionLength)
        return (0..<total).compactMap { index in
            buffer.withUnsafeMutableBytes { raw -> RawMode? in
                guard describe(id, index, raw.baseAddress!, Int32(descriptionLength)) == .success else { return nil }
                return RawMode(
                    index: index,
                    number: raw.loadUnaligned(fromByteOffset: 0, as: Int32.self),
                    flags: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
                    width: Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
                    height: Int(raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                    refreshRate: Int(raw.loadUnaligned(fromByteOffset: 190, as: UInt16.self)),
                    density: raw.loadUnaligned(fromByteOffset: 208, as: Float32.self)
                )
            }
        }
    }

    static func currentModeNumber(of id: CGDirectDisplayID) -> Int32? {
        guard let current = PrivateAPI.currentMode else { return nil }
        var number: Int32 = -1
        return current(id, &number) == .success ? number : nil
    }

    /// Link descriptions offered for the mode at `modeIndex`, and the display's current
    /// output-mode index (WindowServer's own bookkeeping).
    static func linkDescriptions(of id: CGDirectDisplayID, modeIndex: Int32) throws -> (links: [LinkDescription], currentIndex: Int32) {
        guard let get = PrivateAPI.outputModeLinkDescriptions else {
            throw ProbeError("SLSGetDisplayOutputModeLinkDescriptions not found")
        }
        let capacity: Int32 = 64
        var count = capacity
        var current: Int32 = -1
        var buffer = [UInt8](repeating: 0, count: Int(capacity) * 16)
        let error = buffer.withUnsafeMutableBytes { get(id, modeIndex, $0.baseAddress!, &count, &current) }
        guard error == .success else { throw ProbeError("SLSGetDisplayOutputModeLinkDescriptions failed: \(error.rawValue)") }
        let links = buffer.withUnsafeBytes { raw in
            (0..<Int(max(0, min(count, capacity)))).map { LinkDescription(raw: UnsafeRawBufferPointer(rebasing: raw[($0 * 16)..<($0 * 16 + 16)])) }
        }
        return (links, current)
    }

    static func outputModeCount(of id: CGDirectDisplayID, modeIndex: Int32) -> Int32? {
        guard let get = PrivateAPI.outputModeCount else { return nil }
        var count: Int32 = -1
        return get(id, modeIndex, &count) == .success ? count : nil
    }

    /// One CG transaction, completed permanently (as System Settings does), so WindowServer
    /// records the choice in its display preferences.
    static func configureLink(_ link: LinkDescription, on id: CGDirectDisplayID) throws {
        guard let configure = PrivateAPI.configureOutputMode else { throw ProbeError("SLSConfigureDisplayOutputMode not found") }
        try transaction { config in
            let (a, b) = link.registers
            return configure(config, id, a, b)
        }
    }

    static func configureMode(number: Int32, on id: CGDirectDisplayID) throws {
        guard let configure = PrivateAPI.configureMode else { throw ProbeError("SLSConfigureDisplayMode not found") }
        try transaction { config in configure(config, id, number) }
    }

    private static func transaction(_ body: (CGDisplayConfigRef?) -> CGError) throws {
        var config: CGDisplayConfigRef?
        let begin = CGBeginDisplayConfiguration(&config)
        guard begin == .success else { throw ProbeError("CGBeginDisplayConfiguration failed: \(begin.rawValue)") }
        let step = body(config)
        guard step == .success else {
            CGCancelDisplayConfiguration(config)
            throw ProbeError("configure step failed: \(step.rawValue)")
        }
        let complete = CGCompleteDisplayConfiguration(config, .permanently)
        guard complete == .success else { throw ProbeError("CGCompleteDisplayConfiguration failed: \(complete.rawValue)") }
    }
}
