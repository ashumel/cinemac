import Foundation

/// Parses the parts of an EDID that decide how macOS drives a display: identity, physical size,
/// and the CTA-861 extension (flags byte, video formats, HDMI vendor blocks). Pure: no I/O.
nonisolated enum EDIDParser {
    static let blockSize = 128
    static let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
    /// IEEE OUI of HDMI Licensing (HDMI 1.x vendor-specific data block).
    static let hdmiOUI: UInt32 = 0x000C03
    /// IEEE OUI of the HDMI Forum (HF-VSDB, HDMI 2.x).
    static let hdmiForumOUI: UInt32 = 0xC45DD8

    struct Info: Equatable, Sendable {
        var vendor: UInt16
        var product: UInt16
        var serial: UInt32
        var name: String?
        /// Bytes 21–22. Zero when undefined (projectors, some TVs).
        var widthCm: Int
        var heightCm: Int
        var baseChecksumValid: Bool
        var cta: [CTABlock]

        /// Diagonal in inches, or nil when the EDID doesn't give a size.
        var diagonalInches: Double? {
            guard widthCm > 0, heightCm > 0 else { return nil }
            let w = Double(widthCm), h = Double(heightCm)
            return (w * w + h * h).squareRoot() / 2.54
        }
    }

    struct CTABlock: Equatable, Sendable {
        /// Index of the 128-byte block within the EDID (1 for the first extension).
        var blockIndex: Int
        var revision: UInt8
        /// Byte 3: bit 7 underscan, 6 basic audio, 5 YCbCr 4:4:4, 4 YCbCr 4:2:2, 0–3 native DTDs.
        var flags: UInt8
        /// Byte 2: offset of the first detailed timing descriptor within the block.
        var dtdOffset: Int
        var dataBlocks: [DataBlock]
        var checksumValid: Bool

        var underscan: Bool { flags & 0x80 != 0 }
        var basicAudio: Bool { flags & 0x40 != 0 }
        var ycbcr444: Bool { flags & 0x20 != 0 }
        var ycbcr422: Bool { flags & 0x10 != 0 }

        /// All short video descriptors, in order.
        var videoFormats: [VideoFormat] {
            dataBlocks.filter { $0.tag == DataBlock.videoTag }.flatMap { $0.payload.map(VideoFormat.init(byte:)) }
        }

        var hdmiVSDB: HDMIVSDB? {
            dataBlocks.lazy.compactMap { block -> HDMIVSDB? in
                guard block.tag == DataBlock.vendorTag, block.oui == EDIDParser.hdmiOUI else { return nil }
                return HDMIVSDB(payload: block.payload)
            }.first
        }

        var hasHDMIForumVSDB: Bool {
            dataBlocks.contains { $0.tag == DataBlock.vendorTag && $0.oui == EDIDParser.hdmiForumOUI }
        }

        /// Video Capability Data Block (extended tag 0), byte 1 bit 6: the sink lets the source
        /// pick the RGB quantization range (full / limited).
        var rgbQuantizationSelectable: Bool? {
            dataBlocks.first { $0.tag == DataBlock.extendedTag && $0.payload.first == 0 && $0.payload.count >= 2 }
                .map { $0.payload[1] & 0x40 != 0 }
        }
    }

    struct DataBlock: Equatable, Sendable {
        static let audioTag: UInt8 = 1
        static let videoTag: UInt8 = 2
        static let vendorTag: UInt8 = 3
        static let speakerTag: UInt8 = 4
        static let extendedTag: UInt8 = 7

        var tag: UInt8
        /// Offset of the block's header byte within the whole EDID.
        var offset: Int
        var payload: [UInt8]

        /// Vendor-specific blocks: the 24-bit IEEE OUI, little-endian.
        var oui: UInt32? {
            guard tag == Self.vendorTag, payload.count >= 3 else { return nil }
            return UInt32(payload[0]) | UInt32(payload[1]) << 8 | UInt32(payload[2]) << 16
        }
    }

    struct VideoFormat: Equatable, Sendable {
        var vic: UInt8
        var isNative: Bool

        /// Bytes 129–192 are VICs 1–64 marked native; every other byte is the VIC itself.
        init(byte: UInt8) {
            if (129...192).contains(byte) {
                vic = byte & 0x7F
                isNative = true
            } else {
                vic = byte
                isNative = false
            }
        }

        init(vic: UInt8, isNative: Bool = false) {
            self.vic = vic
            self.isNative = isNative
        }
    }

    struct HDMIVSDB: Equatable, Sendable {
        /// The payload after the OUI: physical address, then optional capability bytes.
        var payload: [UInt8]

        init(payload: [UInt8]) { self.payload = Array(payload.dropFirst(3)) }

        /// Byte 6 of the block (deep color flags), absent in short blocks.
        var deepColorByte: UInt8? { payload.count >= 3 ? payload[2] : nil }
        var supportsDeepColor: Bool { (deepColorByte ?? 0) & 0x70 != 0 }
        var supportsYCbCr444DeepColor: Bool { (deepColorByte ?? 0) & 0x08 != 0 }
    }

    enum Failure: Error, Equatable {
        case tooShort(Int)
        case badHeader
        case partialBlock(Int)
    }

    static func parse(_ data: Data) -> Result<Info, Failure> { parse([UInt8](data)) }

    static func parse(_ bytes: [UInt8]) -> Result<Info, Failure> {
        guard bytes.count >= blockSize else { return .failure(.tooShort(bytes.count)) }
        guard Array(bytes[0..<8]) == header else { return .failure(.badHeader) }
        guard bytes.count % blockSize == 0 else { return .failure(.partialBlock(bytes.count)) }

        let name = (0..<4).lazy.compactMap { descriptorText(bytes, at: 54 + $0 * 18, tag: 0xFC) }.first
        return .success(Info(
            vendor: UInt16(bytes[8]) << 8 | UInt16(bytes[9]),
            product: UInt16(bytes[11]) << 8 | UInt16(bytes[10]),
            serial: UInt32(bytes[12]) | UInt32(bytes[13]) << 8 | UInt32(bytes[14]) << 16 | UInt32(bytes[15]) << 24,
            name: name,
            widthCm: Int(bytes[21]),
            heightCm: Int(bytes[22]),
            baseChecksumValid: checksumValid(bytes, block: 0),
            cta: ctaBlocks(bytes)
        ))
    }

    static func checksumValid(_ bytes: [UInt8], block: Int) -> Bool {
        let start = block * blockSize
        guard bytes.count >= start + blockSize else { return false }
        return bytes[start..<(start + blockSize)].reduce(UInt8(0), &+) == 0
    }

    static func ctaBlocks(_ bytes: [UInt8]) -> [CTABlock] {
        let count = bytes.count / blockSize
        guard count > 1 else { return [] }
        return (1..<count).compactMap { index -> CTABlock? in
            let start = index * blockSize
            guard bytes[start] == 0x02 else { return nil }
            let dtdOffset = Int(bytes[start + 2])
            var blocks: [DataBlock] = []
            // Data blocks fill bytes 4 ..< dtdOffset. dtdOffset 0 means no data blocks and no DTDs.
            if dtdOffset >= 4 {
                let end = start + min(dtdOffset, blockSize - 1)
                var p = start + 4
                while p < end {
                    let tag = bytes[p] >> 5
                    let length = Int(bytes[p] & 0x1F)
                    guard p + 1 + length <= end else { break }
                    blocks.append(DataBlock(tag: tag, offset: p, payload: Array(bytes[(p + 1)..<(p + 1 + length)])))
                    p += 1 + length
                }
            }
            return CTABlock(blockIndex: index, revision: bytes[start + 1], flags: bytes[start + 3],
                            dtdOffset: dtdOffset, dataBlocks: blocks, checksumValid: checksumValid(bytes, block: index))
        }
    }

    static func descriptorText(_ bytes: [UInt8], at offset: Int, tag: UInt8) -> String? {
        guard offset + 18 <= bytes.count, bytes[offset] == 0, bytes[offset + 1] == 0,
              bytes[offset + 2] == 0, bytes[offset + 3] == tag else { return nil }
        let raw = bytes[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A && $0 != 0x00 }
        let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }
}
