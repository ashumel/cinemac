import Foundation
import Testing
@testable import cinemac_probe

/// EDID of the AOC 27B1 test monitor, read from IOPortTransportStateDisplayPort on 2026-12-14.
let aoc27B1 = Data(hexString: """
00ffffffffffff0005e30127cbc50000341d0103803c22782ac2f1a3564e9e26145054bfef00d1c0b30095008180814081c001010101023a801871382d40582c\
450056502100001e000000ff00474d564b434841303530363335000000fc00323742310a2020202020202020000000fd00324c1e5311000a2020202020200118\
02031ef14b101f051404130312021101230907078301000065030c0010008c0ad08a20e02d10103e9600565021000018011d007251d01e206e28550056502100\
001e8c0ad08a20e02d10103e96005650210000188c0ad090204031200c4055005650210000180000000000000000000000000000000000000000000000000011
""")!

@Test func parsesCTAFlagsOf27B1() {
    let blocks = EDIDDump.ctaBlocks([UInt8](aoc27B1))
    #expect(blocks.count == 1)
    #expect(blocks[0].flags == 0xF1)
    #expect(blocks[0].checksumValid)
    #expect(blocks[0].hdmiVSDB == [0x10, 0x00])
    #expect(blocks[0].vics.map(\.vic) == [16, 31, 5, 20, 4, 19, 3, 18, 2, 17, 1])
}

@Test func patchClearsTVFlagsAndKeepsIdentity() throws {
    let patched = [UInt8](try EDIDDump.patchedForRGB(aoc27B1))
    let original = [UInt8](aoc27B1)
    #expect(patched[128 + 3] == 0x41)
    #expect(EDIDDump.checksumValid(patched, block: 0))
    #expect(EDIDDump.checksumValid(patched, block: 1))
    #expect(patched[0..<128] == original[0..<128])
    // Only the flags byte and the checksum of the CTA block differ.
    let differing = patched.indices.filter { patched[$0] != original[$0] }
    #expect(differing == [128 + 3, 255])
}

extension Data {
    init?(hexString: String) {
        let clean = hexString.filter(\.isHexDigit)
        guard clean.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
