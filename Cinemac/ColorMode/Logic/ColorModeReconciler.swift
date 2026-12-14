import Foundation

/// The reconciler's rule, kept pure so it can be tested: compare the format the user chose with
/// the live link and say what to do. It never re-applies on its own. macOS restores the chosen
/// link itself on connect, wake and unlock (WindowServer keeps it as `LinkDescription`), so a
/// mismatch is shown to the user instead of being "fixed" with another blink.
nonisolated enum ColorModeReconciler {
    enum Decision: Equatable, Sendable {
        /// No preference stored for this display.
        case nothingToCheck
        /// Our own change is still settling; its events are ignored.
        case ignoredOwnChange
        /// No readable link (asleep, retraining, unplugging). Not a mismatch.
        case waitingForLink
        case matches
        case mismatch(expected: ColorFormat, actual: ColorFormat)
    }

    static func decide(desired: ColorFormat?, observation: LinkObservation, ownChangeInFlight: Bool) -> Decision {
        guard let desired else { return .nothingToCheck }
        if ownChangeInFlight { return .ignoredOwnChange }
        guard case .link(let actual) = observation else { return .waitingForLink }
        return matches(desired, actual) ? .matches : .mismatch(expected: desired, actual: actual)
    }

    /// Encoding, range and SDR must match. Bit depth only when both sides report one: the DCP may
    /// legitimately report a different depth after a mode change.
    static func matches(_ desired: ColorFormat, _ actual: ColorFormat) -> Bool {
        desired.encoding == actual.encoding && desired.range == actual.range && desired.isSDR == actual.isSDR
            && (desired.bitDepth == 0 || actual.bitDepth == 0 || desired.bitDepth == actual.bitDepth)
    }
}
