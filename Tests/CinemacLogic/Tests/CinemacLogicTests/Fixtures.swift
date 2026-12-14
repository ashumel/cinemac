import Foundation

enum Fixtures {
    /// EDID of the AOC 27B1 (vendor 0x05E3, product 0x2701, serial 50635), read from
    /// IOPortTransportStateDisplayPort over HDMI on 2026-12-14. CTA flags 0xF1, 11 VICs,
    /// a 5-byte HDMI VSDB without deep color, 60 × 34 cm.
    static let aoc27B1 = bytes("""
    00ffffffffffff0005e30127cbc50000341d0103803c22782ac2f1a3564e9e26145054bfef00d1c0b30095008180814081c001010101023a801871382d40582c\
    450056502100001e000000ff00474d564b434841303530363335000000fc00323742310a2020202020202020000000fd00324c1e5311000a2020202020200118\
    02031ef14b101f051404130312021101230907078301000065030c0010008c0ad08a20e02d10103e9600565021000018011d007251d01e206e28550056502100\
    001e8c0ad08a20e02d10103e96005650210000188c0ad090204031200c4055005650210000180000000000000000000000000000000000000000000000000011
    """)

    static func bytes(_ hex: String) -> [UInt8] {
        let clean = Array(hex.filter(\.isHexDigit))
        return stride(from: 0, to: clean.count, by: 2).map { UInt8(String(clean[$0...$0 + 1]), radix: 16)! }
    }

    /// The 27B1's EDID with its size bytes changed, for TV-sized cases.
    static func aoc27B1(widthCm: UInt8, heightCm: UInt8) -> [UInt8] {
        var edid = aoc27B1
        edid[21] = widthCm
        edid[22] = heightCm
        edid[127] = 0 &- edid[0..<127].reduce(UInt8(0), &+)
        return edid
    }
}
