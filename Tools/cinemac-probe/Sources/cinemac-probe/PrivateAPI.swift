import CoreGraphics
import Foundation
import IOKit

// Private API bindings, resolved at run time with dlsym so a missing symbol is reported instead
// of crashing at launch. Every signature below was read from the macOS 27.2.1 (26B131)
// disassembly of IOKit.framework and SkyLight.framework (lldb `disassemble -n`); the struct
// layouts were checked against the live link of an AOC 27B1. All of them take plain scalars,
// pointers and CF objects, so binding them as @convention(c) function pointers is ABI-safe on
// arm64.

enum PrivateAPI {
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    // MARK: IOKit / IOAV

    /// `CFTypeRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t)`; returns +1.
    typealias AVServiceCreate = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    /// `IOReturn IOAVServiceCopyEDID(IOAVServiceRef, CFDataRef *)`. User-client method 26.
    typealias AVServiceCopyEDID = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
    /// `IOReturn IOAVServiceSetVirtualEDIDMode(IOAVServiceRef, uint32_t mode, CFDataRef edid)`.
    /// User-client method 23: one scalar input (mode, passed BY VALUE) and the EDID bytes as the
    /// struct input (NULL/0 when `edid` is NULL). The meaning of non-zero `mode` values is unknown.
    typealias AVServiceSetVirtualEDIDMode = @convention(c) (CFTypeRef, UInt32, CFData?) -> IOReturn
    /// `CFTypeRef IOAVVideoInterfaceCreateWithService(CFAllocatorRef, io_service_t)`; returns +1.
    /// The service must conform to "IOAVVideoInterface" (class `DCPAVVideoInterfaceProxy`).
    typealias VideoInterfaceCreate = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    /// `IOReturn IOAVVideoInterfaceGetLinkData(IOAVVideoInterfaceRef, void *out)`. User-client
    /// method 2, scalar input 0, struct output of exactly 256 bytes. Read-only.
    typealias VideoInterfaceGetLinkData = @convention(c) (CFTypeRef, UnsafeMutableRawPointer) -> IOReturn
    /// `CFStringRef IOAVCreateStringWithVideoLinkData(CFAllocatorRef, const void *linkData,
    /// uint32_t indent, uint32_t options)`; bit 0 of options = one-line summary. Pure formatting.
    typealias CreateStringWithVideoLinkData = @convention(c) (CFAllocator?, UnsafeRawPointer, UInt32, UInt32) -> Unmanaged<CFString>?

    static let avServiceCreate = symbol(ioKit, "IOAVServiceCreateWithService", as: AVServiceCreate.self)
    static let avServiceCopyEDID = symbol(ioKit, "IOAVServiceCopyEDID", as: AVServiceCopyEDID.self)
    static let avServiceSetVirtualEDIDMode = symbol(ioKit, "IOAVServiceSetVirtualEDIDMode", as: AVServiceSetVirtualEDIDMode.self)
    static let videoInterfaceCreate = symbol(ioKit, "IOAVVideoInterfaceCreateWithService", as: VideoInterfaceCreate.self)
    static let videoInterfaceGetLinkData = symbol(ioKit, "IOAVVideoInterfaceGetLinkData", as: VideoInterfaceGetLinkData.self)
    static let createStringWithVideoLinkData = symbol(ioKit, "IOAVCreateStringWithVideoLinkData", as: CreateStringWithVideoLinkData.self)

    // MARK: SkyLight

    /// `CGError SLSGetNumberOfDisplayModes(CGDirectDisplayID, int *count)`.
    typealias ModeCount = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    /// `CGError SLSGetDisplayModeDescriptionOfLength(CGDirectDisplayID, int index, void *desc, int length)`.
    typealias ModeDescription = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> CGError
    /// `CGError SLSGetCurrentDisplayMode(CGDirectDisplayID, int *modeNumber)`. Returns the mode
    /// NUMBER (field +4 of the server's mode record), not its index.
    typealias CurrentMode = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    /// `CGError SLSConfigureDisplayMode(CGDisplayConfigRef, CGDirectDisplayID, int modeNumber)`.
    typealias ConfigureMode = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Int32) -> CGError
    /// `CGError SLSGetDisplayOutputModeCount(CGDirectDisplayID, int modeIndex, int *count)`.
    typealias OutputModeCount = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutablePointer<Int32>) -> CGError
    /// `CGError SLSGetDisplayOutputModeLinkDescriptions(CGDirectDisplayID, int modeIndex,
    /// LinkDescription *out, int *inOutCount, int *outCurrentIndex)`. `modeIndex` indexes the
    /// display's mode list (the same index as SLSGetDisplayModeDescriptionOfLength). Each entry is
    /// 16 bytes. `outCurrentIndex` may be NULL; it receives the display's current output-mode index.
    /// Client-side read from the shared display state; no server round trip.
    typealias OutputModeLinkDescriptions = @convention(c) (
        CGDirectDisplayID, Int32, UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>?
    ) -> CGError
    /// `CGError SLSConfigureDisplayOutputMode(CGDisplayConfigRef, CGDirectDisplayID, LinkDescription)`.
    /// The 16-byte struct is passed by value in two registers (x2, x3), hence two UInt64.
    /// Recorded in the transaction as operation 7; applied on CGCompleteDisplayConfiguration.
    typealias ConfigureOutputMode = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, UInt64, UInt64) -> CGError

    static let modeCount = symbol(skyLight, "SLSGetNumberOfDisplayModes", as: ModeCount.self)
    static let modeDescription = symbol(skyLight, "SLSGetDisplayModeDescriptionOfLength", as: ModeDescription.self)
    static let currentMode = symbol(skyLight, "SLSGetCurrentDisplayMode", as: CurrentMode.self)
    static let configureMode = symbol(skyLight, "SLSConfigureDisplayMode", as: ConfigureMode.self)
    static let outputModeCount = symbol(skyLight, "SLSGetDisplayOutputModeCount", as: OutputModeCount.self)
    static let outputModeLinkDescriptions = symbol(skyLight, "SLSGetDisplayOutputModeLinkDescriptions", as: OutputModeLinkDescriptions.self)
    static let configureOutputMode = symbol(skyLight, "SLSConfigureDisplayOutputMode", as: ConfigureOutputMode.self)

    static var missingSymbols: [String] {
        var missing: [String] = []
        if avServiceCreate == nil { missing.append("IOAVServiceCreateWithService") }
        if avServiceCopyEDID == nil { missing.append("IOAVServiceCopyEDID") }
        if avServiceSetVirtualEDIDMode == nil { missing.append("IOAVServiceSetVirtualEDIDMode") }
        if videoInterfaceCreate == nil { missing.append("IOAVVideoInterfaceCreateWithService") }
        if videoInterfaceGetLinkData == nil { missing.append("IOAVVideoInterfaceGetLinkData") }
        if createStringWithVideoLinkData == nil { missing.append("IOAVCreateStringWithVideoLinkData") }
        if modeCount == nil { missing.append("SLSGetNumberOfDisplayModes") }
        if modeDescription == nil { missing.append("SLSGetDisplayModeDescriptionOfLength") }
        if currentMode == nil { missing.append("SLSGetCurrentDisplayMode") }
        if configureMode == nil { missing.append("SLSConfigureDisplayMode") }
        if outputModeCount == nil { missing.append("SLSGetDisplayOutputModeCount") }
        if outputModeLinkDescriptions == nil { missing.append("SLSGetDisplayOutputModeLinkDescriptions") }
        if configureOutputMode == nil { missing.append("SLSConfigureDisplayOutputMode") }
        return missing
    }
}

func hexIOReturn(_ value: IOReturn) -> String {
    "0x" + String(UInt32(bitPattern: value), radix: 16)
}
