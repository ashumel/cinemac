import Foundation

/// Decoded basic fields of an EDID 1.x base block plus CTA-861 extension summaries.
nonisolated struct EDIDInfo: Codable, Sendable, Equatable {
    var byteCount: Int
    var headerValid: Bool
    var baseBlockChecksumValid: Bool
    var manufacturerID: String
    /// The two raw manufacturer bytes as a big-endian number. This is the value macOS
    /// reports as the display vendor ID (e.g. `0x05E3` for "AOC").
    var manufacturerCode: UInt16
    var manufacturerCodeHex: String
    var productCode: UInt16
    var productCodeHex: String
    var serialNumber: UInt32
    /// 1–54 = week, 0 = not specified, 0xFF = `year` is a model year.
    var weekOfManufacture: UInt8
    var year: Int
    var yearIsModelYear: Bool
    var version: String
    var extensionCount: Int
    var displayName: Reading<String>
    var serialString: Reading<String>
    var ctaExtensions: [CTA861Info]
}

nonisolated struct CTA861Info: Codable, Sendable, Equatable {
    var blockIndex: Int
    var revision: UInt8
    var flagsByte: UInt8
    var flagsByteHex: String
    var underscanSupported: Bool
    var basicAudioSupported: Bool
    var ycbcr444Supported: Bool
    var ycbcr422Supported: Bool
    var nativeDTDCount: Int
    var checksumValid: Bool
}

nonisolated enum EDIDDecodeError: Error, Equatable, CustomStringConvertible {
    case tooShort(Int)
    case badHeader

    var description: String {
        switch self {
        case .tooShort(let n): "EDID too short (\(n) bytes, need at least 128)"
        case .badHeader: "EDID header is not 00 FF FF FF FF FF FF 00"
        }
    }
}

/// Pure EDID decoding functions. No I/O, no state: unit-testable in isolation.
nonisolated enum EDID {
    static let blockSize = 128
    static let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    static func decode(_ data: Data) -> Result<EDIDInfo, EDIDDecodeError> {
        decode([UInt8](data))
    }

    static func decode(_ bytes: [UInt8]) -> Result<EDIDInfo, EDIDDecodeError> {
        guard bytes.count >= blockSize else { return .failure(.tooShort(bytes.count)) }
        guard Array(bytes[0..<8]) == header else { return .failure(.badHeader) }

        let week = bytes[16]
        let descriptors = (0..<4).map { 54 + $0 * 18 }

        return .success(EDIDInfo(
            byteCount: bytes.count,
            headerValid: true,
            baseBlockChecksumValid: blockChecksumValid(bytes[0..<blockSize]),
            manufacturerID: manufacturerID(bytes[8], bytes[9]),
            manufacturerCode: manufacturerCode(bytes[8], bytes[9]),
            manufacturerCodeHex: Hex.format(manufacturerCode(bytes[8], bytes[9])),
            productCode: productCode(bytes[10], bytes[11]),
            productCodeHex: Hex.format(productCode(bytes[10], bytes[11])),
            serialNumber: serialNumber(bytes[12], bytes[13], bytes[14], bytes[15]),
            weekOfManufacture: week,
            year: Int(bytes[17]) + 1990,
            yearIsModelYear: week == 0xFF,
            version: "\(bytes[18]).\(bytes[19])",
            extensionCount: Int(bytes[126]),
            displayName: Reading(descriptors.lazy.compactMap { descriptorText(bytes, at: $0, tag: 0xFC) }.first,
                                 reason: "no 0xFC display name descriptor"),
            serialString: Reading(descriptors.lazy.compactMap { descriptorText(bytes, at: $0, tag: 0xFF) }.first,
                                  reason: "no 0xFF serial string descriptor"),
            ctaExtensions: ctaExtensions(bytes)
        ))
    }

    /// Bytes 8–9: three 5-bit letters, big-endian, 1 = "A".
    static func manufacturerID(_ hi: UInt8, _ lo: UInt8) -> String {
        let value = manufacturerCode(hi, lo)
        let letters = [(value >> 10) & 0x1F, (value >> 5) & 0x1F, value & 0x1F]
        return String(letters.map { code -> Character in
            (1...26).contains(code) ? Character(UnicodeScalar(UInt8(code) + 0x40)) : "?"
        })
    }

    static func manufacturerCode(_ hi: UInt8, _ lo: UInt8) -> UInt16 {
        UInt16(hi) << 8 | UInt16(lo)
    }

    /// Bytes 10–11, little-endian.
    static func productCode(_ lo: UInt8, _ hi: UInt8) -> UInt16 {
        UInt16(hi) << 8 | UInt16(lo)
    }

    /// Bytes 12–15, little-endian.
    static func serialNumber(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> UInt32 {
        UInt32(b0) | UInt32(b1) << 8 | UInt32(b2) << 16 | UInt32(b3) << 24
    }

    /// All 128 bytes of a block must sum to 0 mod 256.
    static func blockChecksumValid(_ block: ArraySlice<UInt8>) -> Bool {
        block.count == blockSize && block.reduce(UInt8(0), &+) == 0
    }

    /// Text from an 18-byte display descriptor (0xFC name, 0xFF serial, 0xFE text), if it has `tag`.
    static func descriptorText(_ bytes: [UInt8], at offset: Int, tag: UInt8) -> String? {
        guard offset + 18 <= bytes.count,
              bytes[offset] == 0, bytes[offset + 1] == 0, bytes[offset + 2] == 0,
              bytes[offset + 3] == tag else { return nil }
        let raw = bytes[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A && $0 != 0x00 }
        let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// CTA-861 extension blocks (tag 0x02). Byte 3 is the flags byte:
    /// bit 7 underscan, bit 6 basic audio, bit 5 YCbCr 4:4:4, bit 4 YCbCr 4:2:2, bits 0–3 native DTDs.
    static func ctaExtensions(_ bytes: [UInt8]) -> [CTA861Info] {
        let blockCount = bytes.count / blockSize
        guard blockCount > 1 else { return [] }
        return (1..<blockCount).compactMap { index in
            let start = index * blockSize
            let block = bytes[start..<(start + blockSize)]
            guard block[start] == 0x02 else { return nil }
            let flags = block[start + 3]
            return CTA861Info(
                blockIndex: index,
                revision: block[start + 1],
                flagsByte: flags,
                flagsByteHex: Hex.format(flags, width: 2),
                underscanSupported: flags & 0x80 != 0,
                basicAudioSupported: flags & 0x40 != 0,
                ycbcr444Supported: flags & 0x20 != 0,
                ycbcr422Supported: flags & 0x10 != 0,
                nativeDTDCount: Int(flags & 0x0F),
                checksumValid: blockChecksumValid(block)
            )
        }
    }
}
