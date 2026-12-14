import Foundation
import Testing
@testable import CinemacLogic

@Suite struct EDIDParserTests {
    let info = try! EDIDParser.parse(Fixtures.aoc27B1).get()

    @Test func identity() {
        #expect(info.vendor == 0x05E3)
        #expect(info.product == 0x2701)
        #expect(info.serial == 50635)
        #expect(info.name == "27B1")
        #expect(info.baseChecksumValid)
    }

    @Test func size() {
        #expect(info.widthCm == 60 && info.heightCm == 34)
        #expect(Int(info.diagonalInches!.rounded()) == 27)
    }

    @Test func ctaExtension() throws {
        let cta = try #require(info.cta.first)
        #expect(info.cta.count == 1)
        #expect(cta.flags == 0xF1)
        #expect(cta.underscan && cta.basicAudio && cta.ycbcr444 && cta.ycbcr422)
        #expect(cta.checksumValid)
        #expect(cta.dtdOffset == 0x1E)
        #expect(cta.videoFormats.map(\.vic) == [16, 31, 5, 20, 4, 19, 3, 18, 2, 17, 1])
        #expect(cta.dataBlocks.map(\.tag) == [2, 1, 4, 3])
    }

    @Test func hdmiVendorBlock() throws {
        let cta = try #require(info.cta.first)
        let vsdb = try #require(cta.hdmiVSDB)
        #expect(vsdb.payload == [0x10, 0x00])
        #expect(vsdb.deepColorByte == nil)
        #expect(!vsdb.supportsDeepColor)
        #expect(!cta.hasHDMIForumVSDB)
        #expect(cta.rgbQuantizationSelectable == nil)
    }

    @Test func nativeVICByte() {
        #expect(EDIDParser.VideoFormat(byte: 0x90) == EDIDParser.VideoFormat(vic: 16, isNative: true))
        #expect(EDIDParser.VideoFormat(byte: 16) == EDIDParser.VideoFormat(vic: 16, isNative: false))
        #expect(EDIDParser.VideoFormat(byte: 200).vic == 200)
    }

    @Test func rejectsBadInput() {
        #expect(EDIDParser.parse([UInt8](repeating: 0, count: 10)) == .failure(.tooShort(10)))
        #expect(EDIDParser.parse([UInt8](repeating: 0, count: 128)) == .failure(.badHeader))
        #expect(EDIDParser.parse(Array(Fixtures.aoc27B1.prefix(200))) == .failure(.partialBlock(200)))
    }
}

@Suite struct EDIDPatcherTests {
    @Test func clearsTVFlagsOnly() throws {
        let original = Fixtures.aoc27B1
        let patched = [UInt8](try EDIDPatcher.patch(Data(original)).get())
        #expect(patched[128 + 3] == 0x41)
        #expect(EDIDParser.checksumValid(patched, block: 0))
        #expect(EDIDParser.checksumValid(patched, block: 1))
        // Base block (vendor, product, serial, name) untouched; only flags and checksum differ.
        #expect(Array(patched[0..<128]) == Array(original[0..<128]))
        #expect(patched.indices.filter { patched[$0] != original[$0] } == [131, 255])
    }

    @Test func patchedEDIDParsesAsMonitor() throws {
        let patched = try EDIDPatcher.patch(Data(Fixtures.aoc27B1)).get()
        let cta = try #require(try EDIDParser.parse(patched).get().cta.first)
        #expect(!cta.underscan && !cta.ycbcr444 && !cta.ycbcr422)
        #expect(cta.basicAudio)
        #expect(cta.flags & 0x0F == 1)
    }

    @Test func removesVICsAndKeepsTheRestIntact() throws {
        let options = EDIDPatcher.Options(clearTVFlags: true, removeVICs: [1, 2, 3, 17, 18])
        let patched = [UInt8](try EDIDPatcher.patch(Data(Fixtures.aoc27B1), options: options).get())
        let info = try EDIDParser.parse(patched).get()
        let cta = try #require(info.cta.first)
        let before = try #require(try EDIDParser.parse(Fixtures.aoc27B1).get().cta.first)

        #expect(cta.videoFormats.map(\.vic) == [16, 31, 5, 20, 4, 19])
        #expect(cta.dtdOffset == before.dtdOffset - 5)
        #expect(cta.checksumValid)
        #expect(cta.hdmiVSDB == before.hdmiVSDB)
        #expect(cta.dataBlocks.map(\.tag) == [2, 1, 4, 3])
        // The detailed timing descriptors moved up unchanged.
        let oldDTDs = Array(Fixtures.aoc27B1[(128 + before.dtdOffset)..<(128 + before.dtdOffset + 72)])
        let newDTDs = Array(patched[(128 + cta.dtdOffset)..<(128 + cta.dtdOffset + 72)])
        #expect(oldDTDs == newDTDs)
        #expect(Array(patched[0..<128]) == Array(Fixtures.aoc27B1[0..<128]))
    }

    @Test func removingEveryVICDropsTheVideoBlock() throws {
        let all = Set<UInt8>([16, 31, 5, 20, 4, 19, 3, 18, 2, 17, 1])
        let patched = try EDIDPatcher.patch(Data(Fixtures.aoc27B1), options: .init(removeVICs: all)).get()
        let cta = try #require(try EDIDParser.parse(patched).get().cta.first)
        #expect(cta.videoFormats.isEmpty)
        #expect(cta.dataBlocks.map(\.tag) == [1, 4, 3])
        #expect(cta.checksumValid)
    }

    @Test func failsWithoutCTA() {
        let baseOnly = Data(Fixtures.aoc27B1.prefix(128))
        #expect(EDIDPatcher.patch(baseOnly) == .failure(.noCTAExtension))
    }

    @Test func exportFileName() throws {
        let info = try EDIDParser.parse(Fixtures.aoc27B1).get()
        #expect(EDIDPatcher.exportFileName(for: info) == "EDID-05E3-2701-50635-monitor.bin")
    }
}
