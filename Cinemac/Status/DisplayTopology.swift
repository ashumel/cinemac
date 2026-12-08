import CoreGraphics

/// What the user can see right now, reduced to what the status icon needs.
nonisolated struct DisplayTopology: Equatable, Sendable, Codable {
    /// The built-in panel is online and active. False in clamshell mode and on Macs without a panel.
    var builtInActive: Bool
    /// Visible external displays: active, not built-in, one per mirror set.
    /// Virtual displays are included (see `virtualCount`).
    var externalCount: Int
    /// How many of `externalCount` look virtual (AirPlay, and possibly Sidecar /
    /// `CGVirtualDisplay`-based ones like DeskPad). For now they count as external like any
    /// other display; this field exists so we can treat them differently later.
    var virtualCount: Int

    static let empty = DisplayTopology(builtInActive: false, externalCount: 0, virtualCount: 0)

    /// One online display, as read from CoreGraphics. Keyed by `CGDirectDisplayID` only for the
    /// duration of one computation: IDs change after a reconnect, so nothing is cached by ID.
    struct Sample: Sendable {
        var id: CGDirectDisplayID
        var isBuiltin: Bool
        var isActive: Bool
        /// `CGDisplayMirrorsDisplay`: the display this one mirrors, or `kCGNullDirectDisplay`.
        var mirrors: CGDirectDisplayID
        var isVirtual: Bool
    }

    /// Pure: groups active displays into mirror sets and counts them.
    /// A mirror set that contains the built-in panel counts as the built-in panel, not as an
    /// external display: mirroring the laptop screen to a monitor shows the laptop icon.
    static func compute(from samples: [Sample]) -> DisplayTopology {
        let byID = Dictionary(samples.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        func root(of sample: Sample) -> CGDirectDisplayID {
            var id = sample.id
            var hops = 0
            while let mirrored = byID[id]?.mirrors, mirrored != kCGNullDirectDisplay, hops < 8 {
                id = mirrored
                hops += 1
            }
            return id
        }

        let sets = Dictionary(grouping: samples.filter(\.isActive), by: root(of:))
        var topology = DisplayTopology.empty
        for members in sets.values {
            if members.contains(where: \.isBuiltin) {
                topology.builtInActive = true
            } else {
                topology.externalCount += 1
                if members.allSatisfy(\.isVirtual) {
                    topology.virtualCount += 1
                }
            }
        }
        return topology
    }

    /// Reads the live configuration. A display that is online but asleep (monitor in standby)
    /// stays active and is counted.
    @MainActor
    static func current() -> DisplayTopology {
        guard let ids = DisplayInspector.onlineDisplayIDs().value else { return .empty }
        return compute(from: ids.map { id in
            Sample(
                id: id,
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isActive: CGDisplayIsActive(id) != 0,
                mirrors: CGDisplayMirrorsDisplay(id),
                isVirtual: looksVirtual(id)
            )
        })
    }

    /// Best-effort heuristic, not verified against a real virtual display: CoreGraphics has no
    /// public "is virtual" query. AirPlay displays advertise modes with
    /// `kDisplayModeValidForAirPlayFlag`; physical panels here (built-in and the AOC 27B1) don't.
    /// Sidecar and `CGVirtualDisplay` displays may not be detected and then count as plain external.
    private static func looksVirtual(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(id) == 0, let mode = CGDisplayCopyDisplayMode(id) else { return false }
        let validForAirPlay: UInt32 = 0x0100_0000
        return mode.ioFlags & validForAirPlay != 0
    }
}
