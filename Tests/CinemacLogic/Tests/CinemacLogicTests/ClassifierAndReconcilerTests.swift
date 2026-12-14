import Foundation
import Testing
@testable import CinemacLogic

@Suite struct ColorFormatTests {
    /// The 27B1's three options in mode #61, raw from SLSGetDisplayOutputModeLinkDescriptions.
    @Test func windowServerLinks() {
        #expect(WindowServerLink(words: [8, 0, 0, 1]).format
                == ColorFormat(encoding: .ycbcr444, range: .limited, bitDepth: 8, isSDR: true))
        #expect(WindowServerLink(words: [8, 1, 0, 0]).format == .rgbFull(bitDepth: 8))
        #expect(WindowServerLink(words: [8, 0, 0, 0]).format
                == ColorFormat(encoding: .rgb, range: .limited, bitDepth: 8, isSDR: true))
    }

    @Test func registersPackLittleEndian() {
        let link = WindowServerLink(words: [8, 1, 0, 0])
        #expect(link.registers.0 == 0x0000_0001_0000_0008)
        #expect(link.registers.1 == 0)
        let ycbcr = WindowServerLink(words: [8, 0, 0, 1])
        #expect(ycbcr.registers.1 == 0x0000_0001_0000_0000)
    }

    /// Live link data uses other numbers for the same things: range 0 is Full, 3 is YCbCr 4:4:4.
    @Test func liveLinkUsesItsOwnNumbering() throws {
        func data(encoding: UInt32, range: UInt32, depth: UInt32) -> LiveLinkData {
            var raw = [UInt8](repeating: 0, count: 256)
            func put(_ value: UInt32, at offset: Int) {
                withUnsafeBytes(of: value.littleEndian) { raw.replaceSubrange(offset..<offset + 4, with: $0) }
            }
            put(depth, at: 0x08)
            put(encoding, at: 0x0C)
            put(range, at: 0x10)
            return LiveLinkData(raw: raw)!
        }
        #expect(data(encoding: 3, range: 1, depth: 8).format
                == ColorFormat(encoding: .ycbcr444, range: .limited, bitDepth: 8, isSDR: true))
        #expect(data(encoding: 0, range: 0, depth: 8).format == .rgbFull(bitDepth: 8))
        #expect(LiveLinkData(raw: [0]) == nil)
    }
}

@Suite struct DisplayClassifierTests {
    let ycbcrLimited = ColorFormat(encoding: .ycbcr444, range: .limited, bitDepth: 8, isSDR: true)

    func edid(_ bytes: [UInt8] = Fixtures.aoc27B1) -> EDIDParser.Info {
        try! EDIDParser.parse(bytes).get()
    }

    @Test func aoc27B1IsAMonitorMisdetectedAsTV() {
        let verdict = DisplayClassifier.classify(edid: edid(), link: ycbcrLimited, offersRGBFull: true)
        #expect(verdict.isLikelyMonitorMisdetectedAsTV)
        #expect(verdict.reasons == [
            .underscanFlag, .ycbcrFlags, .tvVideoFormats([16, 31, 5, 20, 4, 19, 3, 18, 2, 17, 1]),
            .hdmiVSDBWithoutDeepColor, .monitorSize(inches: 27), .linkIsYCbCr, .linkIsLimited,
        ])
    }

    @Test func alreadyRGBFullIsFine() {
        let verdict = DisplayClassifier.classify(edid: edid(), link: .rgbFull(bitDepth: 8), offersRGBFull: true)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
    }

    @Test func largeDisplayMayBeATV() {
        // 110 × 62 cm ≈ 50".
        let verdict = DisplayClassifier.classify(edid: edid(Fixtures.aoc27B1(widthCm: 110, heightCm: 62)),
                                                 link: ycbcrLimited, offersRGBFull: true)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
        #expect(!verdict.reasons.contains { if case .monitorSize = $0 { true } else { false } })
    }

    @Test func unknownSizeNeverQualifies() {
        let verdict = DisplayClassifier.classify(edid: edid(Fixtures.aoc27B1(widthCm: 0, heightCm: 0)),
                                                 link: ycbcrLimited, offersRGBFull: true)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
    }

    @Test func noWayOutMeansNoBanner() {
        let verdict = DisplayClassifier.classify(edid: edid(), link: ycbcrLimited, offersRGBFull: false)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
    }

    @Test func unreadableLinkMeansNoBanner() {
        let verdict = DisplayClassifier.classify(edid: edid(), link: nil, offersRGBFull: true)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
    }

    @Test func monitorWithoutCTAIsNotFlagged() {
        let baseOnly = edid(Array(Fixtures.aoc27B1.prefix(128)))
        let verdict = DisplayClassifier.classify(edid: baseOnly, link: ycbcrLimited, offersRGBFull: true)
        #expect(!verdict.isLikelyMonitorMisdetectedAsTV)
    }
}

@Suite struct ColorModeReconcilerTests {
    let rgb = ColorFormat.rgbFull(bitDepth: 8)
    let ycbcr = ColorFormat(encoding: .ycbcr444, range: .limited, bitDepth: 8, isSDR: true)

    @Test func noPreferenceNoCheck() {
        #expect(ColorModeReconciler.decide(desired: nil, observation: .link(ycbcr), ownChangeInFlight: false) == .nothingToCheck)
    }

    @Test func sleepingDisplayIsNotAMismatch() {
        #expect(ColorModeReconciler.decide(desired: rgb, observation: .noLink, ownChangeInFlight: false) == .waitingForLink)
    }

    @Test func ownChangeIsIgnored() {
        #expect(ColorModeReconciler.decide(desired: rgb, observation: .link(ycbcr), ownChangeInFlight: true) == .ignoredOwnChange)
    }

    @Test func matchAndMismatch() {
        #expect(ColorModeReconciler.decide(desired: rgb, observation: .link(rgb), ownChangeInFlight: false) == .matches)
        #expect(ColorModeReconciler.decide(desired: rgb, observation: .link(ycbcr), ownChangeInFlight: false)
                == .mismatch(expected: rgb, actual: ycbcr))
    }

    @Test func bitDepthOnlyCountsWhenKnown() {
        let tenBit = ColorFormat.rgbFull(bitDepth: 10)
        #expect(!ColorModeReconciler.matches(rgb, tenBit))
        #expect(ColorModeReconciler.matches(.rgbFull(bitDepth: 0), tenBit))
    }
}
