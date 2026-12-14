import CoreGraphics

/// Where displays sit and which one is main or mirrored, through public CoreGraphics display
/// configuration. Every change is saved (`.permanently`), as System Settings does.
enum DisplayArrangement {
    /// Active displays, mirrored ones included.
    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// The main display is the one at the origin: move every display by the new main's offset.
    static func makeMain(_ id: CGDirectDisplayID) {
        let offset = CGDisplayBounds(id).origin
        guard offset != .zero else { return }
        configure { config in
            for display in activeDisplays() where CGDisplayMirrorsDisplay(display) == kCGNullDirectDisplay {
                let origin = CGDisplayBounds(display).origin
                CGConfigureDisplayOrigin(config, display, Int32(origin.x - offset.x), Int32(origin.y - offset.y))
            }
        }
    }

    static func mirror(_ id: CGDirectDisplayID, of master: CGDirectDisplayID) {
        configure { CGConfigureDisplayMirrorOfDisplay($0, id, master) }
    }

    static func stopMirroring(_ id: CGDirectDisplayID) {
        configure { CGConfigureDisplayMirrorOfDisplay($0, id, kCGNullDirectDisplay) }
    }

    /// Global top-left origins in points, main display at (0, 0).
    static func setOrigins(_ origins: [CGDirectDisplayID: CGPoint]) {
        configure { config in
            for (display, origin) in origins {
                CGConfigureDisplayOrigin(config, display, Int32(origin.x.rounded()), Int32(origin.y.rounded()))
            }
        }
    }

    private static func configure(_ changes: (CGDisplayConfigRef) -> Void) {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        changes(config)
        if CGCompleteDisplayConfiguration(config, .permanently) != .success {
            CGCancelDisplayConfiguration(config)
        }
    }

    /// Pure: where a display dropped at `proposed` lands. Like System Settings, displays must
    /// touch edge to edge and must not overlap; the closest such spot to the drop wins. Returns
    /// nil if there is none (it then goes back where it was).
    nonisolated static func snap(_ proposed: CGRect, against others: [CGRect]) -> CGPoint? {
        // How much of an edge two displays must share, so they don't meet at a corner only.
        func minOverlap(_ a: CGFloat, _ b: CGFloat) -> CGFloat { min(a, b) * 0.1 }
        var candidates: [CGPoint] = []
        for other in others {
            let w = proposed.width, h = proposed.height
            let overlapY = minOverlap(h, other.height)
            let overlapX = minOverlap(w, other.width)
            let y = min(max(proposed.minY, other.minY - h + overlapY), other.maxY - overlapY)
            let x = min(max(proposed.minX, other.minX - w + overlapX), other.maxX - overlapX)
            candidates += [
                CGPoint(x: other.maxX, y: y),       // right of it
                CGPoint(x: other.minX - w, y: y),   // left of it
                CGPoint(x: x, y: other.maxY),       // below it
                CGPoint(x: x, y: other.minY - h),   // above it
            ]
        }
        func distance(_ p: CGPoint) -> CGFloat { hypot(p.x - proposed.minX, p.y - proposed.minY) }
        return candidates
            .filter { origin in
                let rect = CGRect(origin: origin, size: proposed.size)
                return !others.contains { $0.intersection(rect).width > 0.5 && $0.intersection(rect).height > 0.5 }
            }
            .min { distance($0) < distance($1) }
    }
}
