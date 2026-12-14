import Foundation

/// Minimal EDID reader for the probe: identity, CTA-861 flags and the data blocks that make
/// macOS treat a monitor as a TV. The production parser comes later (EDIDParser, step 4).
enum EDIDDump {
    static let blockSize = 128

    struct CTABlock {
        var index: Int
        var flags: UInt8
        var vics: [(vic: UInt8, native: Bool)]
        var hdmiVSDB: [UInt8]?       // payload after the OUI, if present
        var hdmiForumVSDB: Bool
        var checksumValid: Bool
    }

    static func checksumValid(_ bytes: [UInt8], block: Int) -> Bool {
        let start = block * blockSize
        guard bytes.count >= start + blockSize else { return false }
        return bytes[start..<(start + blockSize)].reduce(UInt8(0), &+) == 0
    }

    static func ctaBlocks(_ bytes: [UInt8]) -> [CTABlock] {
        let count = bytes.count / blockSize
        guard count > 1 else { return [] }
        return (1..<count).compactMap { index in
            let start = index * blockSize
            guard bytes[start] == 0x02 else { return nil }
            var block = CTABlock(index: index, flags: bytes[start + 3], vics: [], hdmiVSDB: nil,
                                 hdmiForumVSDB: false, checksumValid: checksumValid(bytes, block: index))
            let dtdOffset = Int(bytes[start + 2])
            var p = start + 4
            while dtdOffset >= 4, p < start + dtdOffset, p < start + blockSize {
                let tag = bytes[p] >> 5
                let length = Int(bytes[p] & 0x1F)
                let payload = Array(bytes[(p + 1)..<min(p + 1 + length, start + blockSize)])
                switch tag {
                case 2: // video data block
                    block.vics += payload.map { byte in
                        // VICs 1–64 use bit 7 as the "native" flag; 129–192 mean VIC (byte & 0x7F) native.
                        (byte >= 129 && byte <= 192) ? (byte & 0x7F, true) : (byte, false)
                    }
                case 3 where payload.count >= 3: // vendor-specific data block
                    let oui = UInt32(payload[0]) | UInt32(payload[1]) << 8 | UInt32(payload[2]) << 16
                    if oui == 0x000C03 { block.hdmiVSDB = Array(payload.dropFirst(3)) }
                    if oui == 0xC45DD8 { block.hdmiForumVSDB = true }
                default: break
                }
                p += 1 + length
            }
            return block
        }
    }

    static func describe(_ data: Data) -> String {
        let bytes = [UInt8](data)
        guard bytes.count >= blockSize, bytes[0..<8].elementsEqual([0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]) else {
            return "  not a valid EDID (\(bytes.count) bytes)"
        }
        let vendor = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        let product = UInt16(bytes[11]) << 8 | UInt16(bytes[10])
        let serial = UInt32(bytes[12]) | UInt32(bytes[13]) << 8 | UInt32(bytes[14]) << 16 | UInt32(bytes[15]) << 24
        var lines = [
            "  identity: vendor \(hex(vendor, 4)) product \(hex(product, 4)) serial \(serial), EDID \(bytes[18]).\(bytes[19]), "
                + "\(bytes[126]) extension(s), base checksum \(checksumValid(bytes, block: 0) ? "ok" : "BAD")",
            "  size: \(bytes[21]) x \(bytes[22]) cm (diagonal ~\(diagonalInches(bytes)) in)",
        ]
        for block in ctaBlocks(bytes) {
            let f = block.flags
            lines.append("  CTA block \(block.index): flags \(hex(f)) = underscan \(f & 0x80 != 0), audio \(f & 0x40 != 0), "
                         + "YCbCr444 \(f & 0x20 != 0), YCbCr422 \(f & 0x10 != 0), native DTDs \(f & 0x0F); "
                         + "checksum \(block.checksumValid ? "ok" : "BAD")")
            lines.append("    VICs: " + (block.vics.isEmpty ? "none"
                         : block.vics.map { "\($0.vic)\($0.native ? "*" : "")" }.joined(separator: " ")))
            if let vsdb = block.hdmiVSDB {
                let deepColor = vsdb.count >= 3 ? vsdb[2] : 0
                lines.append("    HDMI VSDB: present, payload \(vsdb.map { hex($0) }.joined(separator: " ")); "
                             + "deep color byte \(vsdb.count >= 3 ? hex(deepColor) : "absent")")
            } else {
                lines.append("    HDMI VSDB: absent")
            }
            lines.append("    HDMI Forum VSDB: \(block.hdmiForumVSDB ? "present" : "absent")")
        }
        return lines.joined(separator: "\n")
    }

    static func diagonalInches(_ bytes: [UInt8]) -> Int {
        let w = Double(bytes[21]), h = Double(bytes[22])
        return Int(((w * w + h * h).squareRoot() / 2.54).rounded())
    }

    /// Clears underscan (0x80), YCbCr 4:4:4 (0x20) and YCbCr 4:2:2 (0x10) in every CTA block and
    /// fixes the block checksums: 0xF1 becomes 0x41. Vendor, product and serial are untouched.
    static func patchedForRGB(_ data: Data) throws -> Data {
        var bytes = [UInt8](data)
        let blocks = ctaBlocks(bytes)
        guard !blocks.isEmpty else { throw ProbeError("EDID has no CTA-861 extension; nothing to patch") }
        for block in blocks {
            let start = block.index * blockSize
            bytes[start + 3] &= ~UInt8(0xB0)
            fixChecksum(&bytes, block: block.index)
        }
        return Data(bytes)
    }

    static func fixChecksum(_ bytes: inout [UInt8], block: Int) {
        let start = block * blockSize
        let sum = bytes[start..<(start + blockSize - 1)].reduce(UInt8(0), &+)
        bytes[start + blockSize - 1] = 0 &- sum
    }

    static func hexDump(_ data: Data) -> String {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 16).map { offset in
            "    " + String(format: "%04x: ", offset)
                + bytes[offset..<min(offset + 16, bytes.count)].map { String(format: "%02x", $0) }.joined(separator: " ")
        }.joined(separator: "\n")
    }
}
