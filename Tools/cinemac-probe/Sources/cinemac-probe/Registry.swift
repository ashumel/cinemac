import ColorSync
import CoreGraphics
import Foundation
import IOKit

/// One online display and the IORegistry nodes that belong to it.
///
/// Linking (verified with `ioreg` on Mac17,2, macOS 27.2): the `IOMobileFramebuffer` node's
/// parent is named `dispextN` (or `disp0`) and carries vendor/product/serial in
/// `DisplayAttributes.ProductAttributes`. The `DCPAVServiceProxy` and `DCPAVVideoInterfaceProxy`
/// hang off the sibling `dcpextN` node under interfaces named `dispextN:dcpav-service-epic:0`
/// and `dispextN:dcpav-video-interface-epic:0`. The name prefix links them.
struct DisplayRecord {
    var displayID: CGDirectDisplayID
    var uuid: String
    var vendor: UInt32
    var product: UInt32
    var serial: UInt32
    var isBuiltin: Bool
    var framebufferEntryID: UInt64?
    var providerName: String?
    var edidUUID: String?
    var avService: RegistryNode?
    var videoInterface: RegistryNode?

    var label: String {
        "display \(displayID) [\(hex(vendor, 4))/\(hex(product, 4)) serial \(serial)]" + (isBuiltin ? " built-in" : "")
    }
}

struct RegistryNode {
    var entryID: UInt64
    var className: String
    var parentName: String
    var location: String?
}

enum Registry {
    static let framebufferClass = "IOMobileFramebuffer"
    static let avServiceClass = "DCPAVServiceProxy"
    static let videoInterfaceClass = "DCPAVVideoInterfaceProxy"

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func uuid(of id: CGDirectDisplayID) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let string = CFUUIDCreateString(nil, uuid) as String? else { return "?" }
        return string
    }

    static func records() -> [DisplayRecord] {
        let framebuffers = nodes(matching: framebufferClass, properties: true)
        let services = nodes(matching: avServiceClass, properties: true).map(\.node)
        let interfaces = nodes(matching: videoInterfaceClass, properties: true).map(\.node)

        return onlineDisplays().map { id in
            var record = DisplayRecord(
                displayID: id, uuid: uuid(of: id),
                vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id), isBuiltin: CGDisplayIsBuiltin(id) != 0
            )
            let fb = framebuffers.first { fb in
                guard let product = (fb.properties["DisplayAttributes"] as? [String: Any])?["ProductAttributes"] as? [String: Any]
                else { return false }
                func value(_ key: String) -> UInt32? { (product[key] as? NSNumber).map { UInt32(truncatingIfNeeded: $0.int64Value) } }
                if record.isBuiltin { return fb.node.parentName == "disp0" }
                return value("LegacyManufacturerID") == record.vendor && value("ProductID") == record.product
                    && value("SerialNumber") == record.serial
            }
            if let fb {
                record.framebufferEntryID = fb.node.entryID
                record.providerName = fb.node.parentName
                record.edidUUID = fb.properties["EDID UUID"] as? String
                let prefix = fb.node.parentName + ":"
                record.avService = services.first { $0.parentName.hasPrefix(prefix) }
                record.videoInterface = interfaces.first { $0.parentName.hasPrefix(prefix) }
            }
            return record
        }
    }

    static func record(selector: String?) throws -> DisplayRecord {
        let all = records()
        if let selector {
            if let id = UInt32(selector), let match = all.first(where: { $0.displayID == id }) { return match }
            if let match = all.first(where: { $0.uuid.caseInsensitiveCompare(selector) == .orderedSame }) { return match }
            throw ProbeError("no online display with ID or UUID '\(selector)'")
        }
        let external = all.filter { !$0.isBuiltin }
        guard external.count == 1 else {
            throw ProbeError("\(external.count) external displays online; pass --display <ID|UUID>")
        }
        return external[0]
    }

    // MARK: IOKit plumbing

    static func nodes(matching className: String, properties: Bool) -> [(node: RegistryNode, properties: [String: Any])] {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var result: [(RegistryNode, [String: Any])] = []
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            let props = properties ? copyProperties(service) : [:]
            result.append((node(for: service, properties: props), props))
            IOObjectRelease(service)
        }
        return result
    }

    static func node(for service: io_service_t, properties: [String: Any]? = nil) -> RegistryNode {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &id)
        var parentName = ""
        var parent: io_registry_entry_t = IO_OBJECT_NULL
        if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS {
            parentName = name(of: parent)
            IOObjectRelease(parent)
        }
        let props = properties ?? copyProperties(service)
        return RegistryNode(entryID: id, className: className(of: service), parentName: parentName,
                            location: props["Location"] as? String)
    }

    static func copyProperties(_ service: io_service_t) -> [String: Any] {
        var dict: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let value = dict?.takeRetainedValue() as? [String: Any] else { return [:] }
        return value
    }

    /// Looks a service up again by entry ID. The caller releases it.
    static func service(entryID: UInt64) -> io_service_t? {
        guard let matching = IORegistryEntryIDMatching(entryID) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        return service == IO_OBJECT_NULL ? nil : service
    }

    static func name(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else { return "" }
        return String(cString: buffer)
    }

    static func className(of object: io_object_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(object, &buffer) == KERN_SUCCESS else { return "" }
        return String(cString: buffer)
    }
}

struct ProbeError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

func hex<T: BinaryInteger>(_ value: T, _ width: Int = 2) -> String {
    let digits = String(value, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, width - digits.count)) + digits
}
