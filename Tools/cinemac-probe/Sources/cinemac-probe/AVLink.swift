import CoreFoundation
import Foundation
import IOKit

/// The DCP's view of the live link, as returned by `IOAVVideoInterfaceGetLinkData` (256 bytes).
///
/// Offsets were mapped by feeding marker values to `IOAVCreateStringWithVideoLinkData` (IOKit's own
/// formatter) and reading back which label each one printed:
///
///     0x00 u8   link mode        (0 Master, 1 Capture, 3 Slave)
///     0x01 u16  flags            (bit 0: DSC active)
///     0x04 u32  test mode
///     0x08      color data:  +0 u32 bit depth (bpc), +4 u32 pixel encoding, +8 u32 range,
///                            +12 u32 colorimetry, +16 u32 EOTF
///     0x28      timing data  (0x30 h active, 0x50 v active, 0x60 refresh 16.16)
///     0x78 u32  link ID (& 0xFFF)
///
/// Encoding enum (IOAVVideoPixelEncodingString): 0 RGB 4:4:4, 1 YCbCr 4:2:0, 2 YCbCr 4:2:2,
/// 3 YCbCr 4:4:4, 4+ Dolby Vision variants. Range enum (IOAVVideoColorDynamicRangeString):
/// 0 Full, 1 Limited. Note that WindowServer's LinkDescription numbers these differently.
struct VideoLinkData: Equatable {
    static let size = 256
    var raw: [UInt8]

    private func u32(_ offset: Int) -> UInt32 {
        UInt32(raw[offset]) | UInt32(raw[offset + 1]) << 8 | UInt32(raw[offset + 2]) << 16 | UInt32(raw[offset + 3]) << 24
    }

    var bitDepth: UInt32 { u32(0x08) }
    var pixelEncoding: UInt32 { u32(0x0C) }
    var range: UInt32 { u32(0x10) }
    var colorimetry: UInt32 { u32(0x14) }
    var eotf: UInt32 { u32(0x18) }
    var hActive: UInt32 { u32(0x30) }
    var vActive: UInt32 { u32(0x50) }
    var refreshHz: Double { Double(u32(0x60)) / 65536 }
    /// An all-zero record means no link (display asleep or unplugged).
    var isEmpty: Bool { raw.allSatisfy { $0 == 0 } }

    static func encodingName(_ value: UInt32) -> String {
        switch value {
        case 0: "RGB"
        case 1: "YCbCr 4:2:0"
        case 2: "YCbCr 4:2:2"
        case 3: "YCbCr 4:4:4"
        default: "encoding \(value)"
        }
    }

    static func rangeName(_ value: UInt32) -> String {
        switch value {
        case 0: "Full"
        case 1: "Limited"
        default: "range \(value)"
        }
    }

    /// Short form used in logs and for change detection.
    var summary: String {
        if isEmpty { return "no link" }
        return "\(Self.encodingName(pixelEncoding)) \(Self.rangeName(range)) \(bitDepth) bpc, "
            + "\(hActive)x\(vActive)@\(String(format: "%.2f", refreshHz)), EOTF \(eotf), colorimetry \(colorimetry)"
    }

    /// IOKit's own one-line rendering, as a cross-check of the offsets above.
    var appleSummary: String? {
        guard let format = PrivateAPI.createStringWithVideoLinkData else { return nil }
        return raw.withUnsafeBytes { buffer in
            format(nil, buffer.baseAddress!, 0, 1)?.takeRetainedValue() as String?
        }
    }

    var appleDescription: String? {
        guard let format = PrivateAPI.createStringWithVideoLinkData else { return nil }
        return raw.withUnsafeBytes { buffer in
            format(nil, buffer.baseAddress!, 1, 0)?.takeRetainedValue() as String?
        }
    }
}

enum AVLink {
    /// Opens an IOAVVideoInterface on the given `DCPAVVideoInterfaceProxy` entry.
    static func videoInterface(entryID: UInt64) throws -> CFTypeRef {
        guard let create = PrivateAPI.videoInterfaceCreate else { throw ProbeError("IOAVVideoInterfaceCreateWithService not found") }
        guard let service = Registry.service(entryID: entryID) else { throw ProbeError("video interface \(hex(entryID)) is gone") }
        defer { IOObjectRelease(service) }
        guard let object = create(kCFAllocatorDefault, service)?.takeRetainedValue() else {
            throw ProbeError("IOAVVideoInterfaceCreateWithService returned NULL")
        }
        return object
    }

    static func linkData(_ interface: CFTypeRef) throws -> VideoLinkData {
        guard let get = PrivateAPI.videoInterfaceGetLinkData else { throw ProbeError("IOAVVideoInterfaceGetLinkData not found") }
        var buffer = [UInt8](repeating: 0, count: VideoLinkData.size)
        let status = buffer.withUnsafeMutableBytes { get(interface, $0.baseAddress!) }
        guard status == kIOReturnSuccess else { throw ProbeError("IOAVVideoInterfaceGetLinkData failed: \(hexIOReturn(status))") }
        return VideoLinkData(raw: buffer)
    }

    static func linkData(entryID: UInt64) throws -> VideoLinkData {
        try linkData(videoInterface(entryID: entryID))
    }

    /// Opens an IOAVService on the given `DCPAVServiceProxy` entry.
    static func avService(entryID: UInt64) throws -> CFTypeRef {
        guard let create = PrivateAPI.avServiceCreate else { throw ProbeError("IOAVServiceCreateWithService not found") }
        guard let service = Registry.service(entryID: entryID) else { throw ProbeError("AV service \(hex(entryID)) is gone") }
        defer { IOObjectRelease(service) }
        guard let object = create(kCFAllocatorDefault, service)?.takeRetainedValue() else {
            throw ProbeError("IOAVServiceCreateWithService returned NULL")
        }
        return object
    }

    /// The EDID the DCP currently uses for this port (a virtual EDID, if one is set).
    static func copyEDID(_ service: CFTypeRef) throws -> Data {
        guard let copy = PrivateAPI.avServiceCopyEDID else { throw ProbeError("IOAVServiceCopyEDID not found") }
        var out: Unmanaged<CFData>?
        let status = copy(service, &out)
        guard status == kIOReturnSuccess, let data = out?.takeRetainedValue() else {
            throw ProbeError("IOAVServiceCopyEDID failed: \(hexIOReturn(status))")
        }
        return data as Data
    }

    /// Sets (mode != 0, edid != nil) or clears (mode 0, edid nil) the virtual EDID.
    static func setVirtualEDID(_ service: CFTypeRef, mode: UInt32, edid: Data?) throws {
        guard let set = PrivateAPI.avServiceSetVirtualEDIDMode else { throw ProbeError("IOAVServiceSetVirtualEDIDMode not found") }
        let status = set(service, mode, edid as CFData?)
        guard status == kIOReturnSuccess else {
            throw ProbeError("IOAVServiceSetVirtualEDIDMode(mode \(mode)) failed: \(hexIOReturn(status))")
        }
    }
}
