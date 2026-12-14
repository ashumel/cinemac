import Foundation

/// What goes over the cable, in one vocabulary for both sources Cinemac reads:
/// WindowServer's link descriptions and the DCP's live link data. The two number their fields
/// differently (range is inverted, YCbCr 4:4:4 is 1 in one and 3 in the other), so raw values are
/// only ever converted here, never compared across sources.
nonisolated struct ColorFormat: Hashable, Sendable {
    enum Encoding: Hashable, Sendable {
        case rgb, ycbcr444, ycbcr422, ycbcr420
        case other(UInt32)

        var isYCbCr: Bool {
            switch self {
            case .ycbcr444, .ycbcr422, .ycbcr420: true
            case .rgb, .other: false
            }
        }
    }

    enum Range: Hashable, Sendable {
        case full, limited
        case other(UInt32)
    }

    var encoding: Encoding
    var range: Range
    /// Bits per component.
    var bitDepth: Int
    /// Standard dynamic range (EOTF 0 in both sources).
    var isSDR: Bool

    var isRGBFull: Bool { encoding == .rgb && range == .full }

    static func rgbFull(bitDepth: Int) -> ColorFormat {
        ColorFormat(encoding: .rgb, range: .full, bitDepth: bitDepth, isSDR: true)
    }
}

/// One entry of WindowServer's per-mode list (`SLSGetDisplayOutputModeLinkDescriptions`):
/// four UInt32 in the order of the `LinkDescription` keys WindowServer stores in its preferences.
nonisolated struct WindowServerLink: Hashable, Sendable {
    var bitDepth: UInt32
    /// 1 = full, 0 = limited.
    var range: UInt32
    /// 0 = SDR.
    var eotf: UInt32
    /// 0 = RGB, 1 = YCbCr 4:4:4, 2 = YCbCr 4:2:2.
    var encoding: UInt32

    init(bitDepth: UInt32, range: UInt32, eotf: UInt32, encoding: UInt32) {
        self.bitDepth = bitDepth
        self.range = range
        self.eotf = eotf
        self.encoding = encoding
    }

    init(words: [UInt32]) {
        precondition(words.count == 4)
        self.init(bitDepth: words[0], range: words[1], eotf: words[2], encoding: words[3])
    }

    var words: [UInt32] { [bitDepth, range, eotf, encoding] }

    /// The two registers `SLSConfigureDisplayOutputMode` takes the struct in (little-endian).
    var registers: (UInt64, UInt64) {
        (UInt64(bitDepth) | UInt64(range) << 32, UInt64(eotf) | UInt64(encoding) << 32)
    }

    var format: ColorFormat {
        let encoding: ColorFormat.Encoding = switch self.encoding {
        case 0: .rgb
        case 1: .ycbcr444
        case 2: .ycbcr422
        default: .other(self.encoding)
        }
        let range: ColorFormat.Range = switch self.range {
        case 1: .full
        case 0: .limited
        default: .other(self.range)
        }
        return ColorFormat(encoding: encoding, range: range, bitDepth: Int(bitDepth), isSDR: eotf == 0)
    }
}

/// The DCP's view of the live link (`IOAVVideoInterfaceGetLinkData`, 256 bytes). Offsets were
/// mapped against IOKit's own formatter, `IOAVCreateStringWithVideoLinkData`.
nonisolated struct LiveLinkData: Equatable, Sendable {
    static let size = 256
    var raw: [UInt8]

    init?(raw: [UInt8]) {
        guard raw.count == Self.size else { return nil }
        self.raw = raw
    }

    private func u32(_ offset: Int) -> UInt32 {
        UInt32(raw[offset]) | UInt32(raw[offset + 1]) << 8 | UInt32(raw[offset + 2]) << 16 | UInt32(raw[offset + 3]) << 24
    }

    var bitDepth: UInt32 { u32(0x08) }
    /// 0 RGB, 1 YCbCr 4:2:0, 2 YCbCr 4:2:2, 3 YCbCr 4:4:4, 4+ Dolby Vision.
    var pixelEncoding: UInt32 { u32(0x0C) }
    /// 0 Full, 1 Limited.
    var range: UInt32 { u32(0x10) }
    var eotf: UInt32 { u32(0x18) }
    var activeWidth: UInt32 { u32(0x30) }
    var activeHeight: UInt32 { u32(0x50) }

    var format: ColorFormat {
        let encoding: ColorFormat.Encoding = switch pixelEncoding {
        case 0: .rgb
        case 1: .ycbcr420
        case 2: .ycbcr422
        case 3: .ycbcr444
        default: .other(pixelEncoding)
        }
        let range: ColorFormat.Range = switch self.range {
        case 0: .full
        case 1: .limited
        default: .other(self.range)
        }
        return ColorFormat(encoding: encoding, range: range, bitDepth: Int(bitDepth), isSDR: eotf == 0)
    }
}

/// What the live link looks like at one moment.
nonisolated enum LinkObservation: Equatable, Sendable {
    /// No readable link: the display sleeps, retrains, or is being unplugged. Never "wrong".
    case noLink
    case link(ColorFormat)
}
