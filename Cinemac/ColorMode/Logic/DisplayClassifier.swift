import Foundation

/// Decides whether a display is a computer monitor that macOS drives like a TV (YCbCr and/or
/// limited range) because its EDID carries TV-style CTA-861 data. Pure: no I/O.
nonisolated enum DisplayClassifier {
    /// Above this size a display may well be a TV, and YCbCr may be what the user wants.
    static let maxMonitorDiagonalInches = 40.0

    enum Reason: Hashable, Sendable {
        /// CTA flags announce underscan, which only TVs do.
        case underscanFlag
        /// CTA flags announce YCbCr 4:4:4 / 4:2:2 support.
        case ycbcrFlags
        /// The extension lists CTA video formats (TV timings) and these VICs.
        case tvVideoFormats([UInt8])
        /// An HDMI 1.x vendor block without any deep color support: typical of TV-style firmware.
        case hdmiVSDBWithoutDeepColor
        /// Physical size from the EDID, below the TV threshold.
        case monitorSize(inches: Int)
        /// The live link is YCbCr.
        case linkIsYCbCr
        /// The live link uses limited range.
        case linkIsLimited
    }

    struct Verdict: Equatable, Sendable {
        var isLikelyMonitorMisdetectedAsTV: Bool
        /// Evidence found, whatever the verdict; shown to the user as the "why".
        var reasons: [Reason]
    }

    /// - Parameters:
    ///   - edid: the display's EDID, parsed.
    ///   - link: the live link format, if readable.
    ///   - offersRGBFull: WindowServer offers an RGB full-range SDR link for the current mode.
    static func classify(edid: EDIDParser.Info?, link: ColorFormat?, offersRGBFull: Bool) -> Verdict {
        var reasons: [Reason] = []
        var tvSignals = 0

        if let cta = edid?.cta.first {
            if cta.underscan { reasons.append(.underscanFlag); tvSignals += 1 }
            if cta.ycbcr444 || cta.ycbcr422 { reasons.append(.ycbcrFlags) }
            let vics = edid!.cta.flatMap(\.videoFormats).map(\.vic)
            if !vics.isEmpty { reasons.append(.tvVideoFormats(vics)); tvSignals += 1 }
            if let vsdb = cta.hdmiVSDB, !vsdb.supportsDeepColor {
                reasons.append(.hdmiVSDBWithoutDeepColor); tvSignals += 1
            }
        }

        var isMonitorSized = false
        if let inches = edid?.diagonalInches, inches < maxMonitorDiagonalInches {
            reasons.append(.monitorSize(inches: Int(inches.rounded())))
            isMonitorSized = true
        }

        var linkIsTVLike = false
        if let link {
            if link.encoding.isYCbCr { reasons.append(.linkIsYCbCr); linkIsTVLike = true }
            if link.range == .limited { reasons.append(.linkIsLimited); linkIsTVLike = true }
        }

        // All of: monitor-sized, at least one TV signal in the EDID, a TV-like live link, and a
        // way out that WindowServer itself offers. Unknown size (0 × 0) never qualifies.
        let likely = isMonitorSized && tvSignals > 0 && linkIsTVLike && offersRGBFull
        return Verdict(isLikelyMonitorMisdetectedAsTV: likely, reasons: reasons)
    }
}
