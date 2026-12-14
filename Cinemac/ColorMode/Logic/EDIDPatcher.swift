import Foundation

/// Produces a "monitor" EDID from one that makes macOS treat the display as a TV. Vendor,
/// product and serial are never touched, so the patched EDID still identifies the same display.
/// Used for exporting a file for a hardware EDID emulator; Cinemac never loads it into macOS.
nonisolated enum EDIDPatcher {
    struct Options: Equatable, Sendable {
        /// Clear underscan and the YCbCr 4:4:4 / 4:2:2 support bits: `0xF1` becomes `0x41`.
        var clearTVFlags = true
        /// VICs to drop from the video data block(s). Empty keeps every format.
        var removeVICs: Set<UInt8> = []
    }

    enum Failure: Error, Equatable {
        case invalid(EDIDParser.Failure)
        case noCTAExtension
        case wouldRemoveAllFormats
    }

    /// Bits of the CTA flags byte that mark a TV: underscan, YCbCr 4:4:4, YCbCr 4:2:2.
    static let tvFlagMask: UInt8 = 0xB0

    static func patch(_ data: Data, options: Options = Options()) -> Result<Data, Failure> {
        var bytes = [UInt8](data)
        let info: EDIDParser.Info
        switch EDIDParser.parse(bytes) {
        case .success(let parsed): info = parsed
        case .failure(let error): return .failure(.invalid(error))
        }
        guard !info.cta.isEmpty else { return .failure(.noCTAExtension) }

        for block in info.cta {
            let start = block.blockIndex * EDIDParser.blockSize
            if options.clearTVFlags {
                bytes[start + 3] &= ~tvFlagMask
            }
            if !options.removeVICs.isEmpty {
                guard removeVICs(options.removeVICs, from: block, in: &bytes) else { return .failure(.wouldRemoveAllFormats) }
            }
            fixChecksum(&bytes, block: block.blockIndex)
        }
        return .success(Data(bytes))
    }

    /// Rewrites the data block area of one CTA block without the given VICs, moves the detailed
    /// timing descriptors up to follow it, updates the DTD offset (byte 2) and zero-fills the rest.
    /// Returns false when that would leave a display with no video formats and no DTDs.
    private static func removeVICs(_ vics: Set<UInt8>, from block: EDIDParser.CTABlock, in bytes: inout [UInt8]) -> Bool {
        let start = block.blockIndex * EDIDParser.blockSize
        guard block.dtdOffset >= 4 else { return true }

        var area: [UInt8] = []
        var keptFormats = 0
        for data in block.dataBlocks {
            if data.tag == EDIDParser.DataBlock.videoTag {
                let kept = data.payload.filter { !vics.contains(EDIDParser.VideoFormat(byte: $0).vic) }
                keptFormats += kept.count
                guard !kept.isEmpty else { continue } // drop the empty video block entirely
                area.append(data.tag << 5 | UInt8(kept.count))
                area += kept
            } else {
                area.append(data.tag << 5 | UInt8(data.payload.count))
                area += data.payload
            }
        }

        let dtdStart = start + block.dtdOffset
        let dtdBytes = Array(bytes[dtdStart..<(start + EDIDParser.blockSize - 1)])
        // DTDs are 18 bytes each and end at the first descriptor whose pixel clock is zero.
        var dtds: [UInt8] = []
        var p = 0
        while p + 18 <= dtdBytes.count, dtdBytes[p] != 0 || dtdBytes[p + 1] != 0 {
            dtds += dtdBytes[p..<(p + 18)]
            p += 18
        }
        if keptFormats == 0 && dtds.isEmpty { return false }

        var body = area + dtds
        body += [UInt8](repeating: 0, count: EDIDParser.blockSize - 1 - 4 - body.count)
        bytes.replaceSubrange((start + 4)..<(start + EDIDParser.blockSize - 1), with: body)
        bytes[start + 2] = UInt8(4 + area.count)
        return true
    }

    static func fixChecksum(_ bytes: inout [UInt8], block: Int) {
        let start = block * EDIDParser.blockSize
        let sum = bytes[start..<(start + EDIDParser.blockSize - 1)].reduce(UInt8(0), &+)
        bytes[start + EDIDParser.blockSize - 1] = 0 &- sum
    }

    /// File name for an exported EDID: vendor, product and serial, as emulator tools expect a `.bin`.
    static func exportFileName(for info: EDIDParser.Info) -> String {
        String(format: "EDID-%04X-%04X-%u-monitor.bin", info.vendor, info.product, info.serial)
    }
}
