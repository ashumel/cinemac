import Foundation
import IOKit

// Which IORegistry classes we read, and why (verified with `ioreg -l` on a Mac17,2 running
// macOS 27.2 with an AOC 27B1 attached through a USB-C → HDMI adapter):
//
// * `IOMobileFramebuffer` (matched by superclass). On this machine every framebuffer is an
//   `IOMobileFramebufferShim`. Older Apple Silicon releases used `AppleCLCD2`, which is also an
//   `IOMobileFramebuffer` subclass, so the same match covers both. The node carries
//   `DisplayAttributes` (vendor / product / serial in `ProductAttributes`), `Transport`
//   (e.g. Upstream DP, Downstream HDMI), `EDID UUID` and `DCPIndex`, but no raw EDID.
//   Its provider is an `AppleARMIODevice` named `disp0` (built-in) or `dispextN` (external).
//
// * `IOPortTransportStateDisplayPort`: one per physical display output (USB-C, HDMI).
//   This is where the raw `EDID` bytes live, plus `ProductID`, `SerialNumber`,
//   `ManufacturerName`, `TransportType`, `TransportDescription`, link rate and `Metadata`.
//   The built-in panel has no such node.
//
// * `DCPAVServiceProxy`: the AV service that `IOAVServiceCreateWithService` accepts, and
//   therefore the DDC/CI path. It carries `Location` ("Embedded" / "External"). It is not in the
//   framebuffer's subtree: it hangs off the sibling `dcpextN` coprocessor node, under an
//   interface whose name starts with the framebuffer's provider name
//   ("dispext0:dcpav-service-epic:0"). That name prefix is how we link the two.
//
// `AppleCLCD2` is not present on macOS 27 here, and `IODisplayConnect` / `AppleDisplay`
// (the Intel-era path) do not exist on Apple Silicon.

nonisolated struct AVServiceNode: Codable, Sendable {
    var registryEntryID: UInt64
    var className: String
    var interfaceName: String
    var location: Reading<String>
}

nonisolated struct FramebufferNode: Codable, Sendable {
    var registryEntryID: UInt64
    var className: String
    /// Provider name: `disp0` for the built-in panel, `dispextN` for external outputs.
    var providerName: String
    var dcpIndex: Reading<Int>
    var vendorID: Reading<Int>
    var productID: Reading<Int>
    var serialNumber: Reading<Int>
    var productName: Reading<String>
    var edidUUID: Reading<String>
    var displayAttributes: Reading<JSONValue>
    var transport: Reading<JSONValue>
    var avService: Reading<AVServiceNode>

    /// A framebuffer with no `ProductAttributes` has nothing attached.
    var hasDisplay: Bool { productID.value != nil || vendorID.value != nil }
}

nonisolated struct DisplayPortNode: Codable, Sendable {
    var registryEntryID: UInt64
    var className: String
    var transportDescription: Reading<String>
    var active: Reading<Bool>
    var manufacturerName: Reading<String>
    var productName: Reading<String>
    var productID: Reading<Int>
    var serialNumber: Reading<Int>
    var transportType: Reading<JSONValue>
    var linkRateDescription: Reading<String>
    /// `Metadata` dictionary, minus its `EDID` copy (the EDID is reported separately).
    var metadata: Reading<JSONValue>
    var edidHex: Reading<String>

    var edidBytes: Data? { edidHex.value.flatMap(Data.init(hexString:)) }
}

nonisolated struct IORegistrySnapshot: Sendable {
    var framebuffers: [FramebufferNode]
    var ports: [DisplayPortNode]
    var avServices: [AVServiceNode]
}

/// Read-only IORegistry access. Never sets properties, never opens user clients.
nonisolated enum IORegistryReader {
    static let framebufferClass = "IOMobileFramebuffer"
    static let portClass = "IOPortTransportStateDisplayPort"
    static let avServiceClass = "DCPAVServiceProxy"

    static func snapshot() -> IORegistrySnapshot {
        let avServices = services(matching: avServiceClass).map(readAVService)
        let framebuffers = services(matching: framebufferClass).map { readFramebuffer($0, avServices: avServices) }
        let ports = services(matching: portClass).map(readPort)
        return IORegistrySnapshot(framebuffers: framebuffers, ports: ports, avServices: avServices)
    }

    /// Looks up a service again by its registry entry ID. The caller must release it.
    static func service(registryEntryID: UInt64) -> io_service_t? {
        guard let matching = IORegistryEntryIDMatching(registryEntryID) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        return service == IO_OBJECT_NULL ? nil : service
    }

    // MARK: - Node readers

    private static func readAVService(_ entry: Entry) -> AVServiceNode {
        AVServiceNode(
            registryEntryID: entry.id,
            className: entry.className,
            interfaceName: entry.parentName ?? "",
            location: entry.string("Location")
        )
    }

    private static func readFramebuffer(_ entry: Entry, avServices: [AVServiceNode]) -> FramebufferNode {
        let attributes = entry.raw("DisplayAttributes") as? [String: Any]
        let product = attributes?["ProductAttributes"] as? [String: Any]
        let provider = entry.parentName ?? ""
        let missingProduct = attributes == nil
            ? "no DisplayAttributes on framebuffer (nothing attached?)"
            : "key missing in DisplayAttributes.ProductAttributes"

        func productInt(_ key: String) -> Reading<Int> {
            Reading((product?[key] as? NSNumber)?.intValue, reason: missingProduct)
        }

        let av = avServices.first { service in
            !provider.isEmpty && service.interfaceName.split(separator: ":").first.map(String.init) == provider
        }

        return FramebufferNode(
            registryEntryID: entry.id,
            className: entry.className,
            providerName: provider,
            dcpIndex: entry.int("DCPIndex"),
            vendorID: productInt("LegacyManufacturerID"),
            productID: productInt("ProductID"),
            serialNumber: productInt("SerialNumber"),
            productName: Reading(product?["ProductName"] as? String, reason: missingProduct),
            edidUUID: entry.string("EDID UUID"),
            displayAttributes: entry.json("DisplayAttributes"),
            transport: entry.json("Transport"),
            avService: Reading(av, reason: "no \(avServiceClass) whose interface name starts with '\(provider):'")
        )
    }

    private static func readPort(_ entry: Entry) -> DisplayPortNode {
        let metadata: Reading<JSONValue>
        if var dict = entry.raw("Metadata") as? [String: Any] {
            dict.removeValue(forKey: "EDID")
            metadata = .value(.from(dict))
        } else {
            metadata = .unavailable("key 'Metadata' not present")
        }
        let edid: Reading<String>
        if let data = entry.raw("EDID") as? Data, !data.isEmpty {
            edid = .value(Hex.string(data))
        } else {
            edid = .unavailable("key 'EDID' not present or empty (port inactive?)")
        }

        return DisplayPortNode(
            registryEntryID: entry.id,
            className: entry.className,
            transportDescription: entry.string("TransportDescription"),
            active: entry.bool("Active"),
            manufacturerName: entry.string("ManufacturerName"),
            productName: entry.string("ProductName"),
            productID: entry.int("ProductID"),
            serialNumber: entry.int("SerialNumber"),
            transportType: entry.json("TransportType"),
            linkRateDescription: entry.string("LinkRateDescription"),
            metadata: metadata,
            edidHex: edid
        )
    }

    // MARK: - IOKit plumbing

    /// Snapshot of one registry entry; the io_object_t is released before this is returned.
    struct Entry {
        var id: UInt64
        var className: String
        var parentName: String?
        var properties: [String: Any]

        func raw(_ key: String) -> Any? { properties[key] }

        func string(_ key: String) -> Reading<String> {
            guard let value = properties[key] else { return .unavailable("key '\(key)' not present") }
            return Reading(value as? String, reason: "key '\(key)' is not a string")
        }

        func int(_ key: String) -> Reading<Int> {
            guard let value = properties[key] else { return .unavailable("key '\(key)' not present") }
            return Reading((value as? NSNumber)?.intValue, reason: "key '\(key)' is not a number")
        }

        func bool(_ key: String) -> Reading<Bool> {
            guard let value = properties[key] else { return .unavailable("key '\(key)' not present") }
            return Reading((value as? NSNumber)?.boolValue, reason: "key '\(key)' is not a boolean")
        }

        func json(_ key: String) -> Reading<JSONValue> {
            Reading(properties[key].map(JSONValue.from), reason: "key '\(key)' not present")
        }
    }

    static func services(matching className: String) -> [Entry] {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var entries: [Entry] = []
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            entries.append(entry(for: service))
            IOObjectRelease(service)
        }
        return entries
    }

    static func entry(for service: io_registry_entry_t) -> Entry {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &id)

        var properties: [String: Any] = [:]
        var dict: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(service, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let value = dict?.takeRetainedValue() as? [String: Any] {
            properties = value
        }

        var parentName: String?
        var parent: io_registry_entry_t = IO_OBJECT_NULL
        if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS {
            parentName = name(of: parent)
            IOObjectRelease(parent)
        }

        return Entry(id: id, className: className(of: service), parentName: parentName, properties: properties)
    }

    static func name(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else { return "" }
        return cString(buffer)
    }

    static func className(of object: io_object_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(object, &buffer) == KERN_SUCCESS else { return "" }
        return cString(buffer)
    }

    private static func cString(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// MARK: - Matching IORegistry nodes to CGDirectDisplayID

nonisolated struct DisplayRegistryMatch: Codable, Sendable {
    var framebuffer: Reading<FramebufferNode>
    var framebufferMatchedBy: String
    var port: Reading<DisplayPortNode>
    var portMatchedBy: String
}

nonisolated enum DisplayMatcher {
    struct Key: Sendable {
        var displayID: UInt32
        var vendor: UInt32
        var model: UInt32
        var serial: UInt32
        var isBuiltin: Bool
    }

    /// Matches by vendor + product + serial. The built-in panel's framebuffer reports a
    /// different product ID than CoreGraphics, so it falls back to vendor + "embedded".
    static func match(_ key: Key, in snapshot: IORegistrySnapshot) -> DisplayRegistryMatch {
        let (fb, fbHow) = matchFramebuffer(key, snapshot.framebuffers.filter(\.hasDisplay))
        let (port, portHow) = matchPort(key, snapshot.ports)
        return DisplayRegistryMatch(framebuffer: fb, framebufferMatchedBy: fbHow, port: port, portMatchedBy: portHow)
    }

    private static func matchFramebuffer(_ key: Key, _ nodes: [FramebufferNode]) -> (Reading<FramebufferNode>, String) {
        func eq(_ r: Reading<Int>, _ v: UInt32) -> Bool { r.value.map { UInt32(truncatingIfNeeded: $0) == v } ?? false }

        let exact = nodes.filter { eq($0.vendorID, key.vendor) && eq($0.productID, key.model) && eq($0.serialNumber, key.serial) }
        if exact.count == 1 { return (.value(exact[0]), "vendor+product+serial") }
        if exact.count > 1 { return (.unavailable("\(exact.count) framebuffers share vendor+product+serial"), "ambiguous") }

        if key.isBuiltin {
            let embedded = nodes.filter { node in
                eq(node.vendorID, key.vendor)
                    && (node.avService.value?.location.value == "Embedded" || node.providerName == "disp0")
            }
            if embedded.count == 1 { return (.value(embedded[0]), "builtin: vendor + embedded location") }
        }

        let loose = nodes.filter { eq($0.vendorID, key.vendor) && eq($0.productID, key.model) }
        if loose.count == 1 { return (.value(loose[0]), "vendor+product only (serial differs)") }
        return (.unavailable("no framebuffer with matching vendor/product/serial"), "none")
    }

    private static func matchPort(_ key: Key, _ nodes: [DisplayPortNode]) -> (Reading<DisplayPortNode>, String) {
        if key.isBuiltin {
            return (.unavailable("built-in panel has no \(IORegistryReader.portClass) node"), "n/a")
        }
        let withEDID = nodes.compactMap { node -> (DisplayPortNode, EDIDInfo)? in
            guard let data = node.edidBytes, case .success(let info) = EDID.decode(data) else { return nil }
            return (node, info)
        }
        let exact = withEDID.filter {
            UInt32($0.1.manufacturerCode) == key.vendor && UInt32($0.1.productCode) == key.model && $0.1.serialNumber == key.serial
        }
        if exact.count == 1 { return (.value(exact[0].0), "EDID vendor+product+serial") }
        if exact.count > 1 { return (.unavailable("\(exact.count) ports share EDID vendor+product+serial"), "ambiguous") }

        let loose = withEDID.filter { UInt32($0.1.manufacturerCode) == key.vendor && UInt32($0.1.productCode) == key.model }
        if loose.count == 1 { return (.value(loose[0].0), "EDID vendor+product only (serial differs)") }
        return (.unavailable("no \(IORegistryReader.portClass) with a matching EDID"), "none")
    }
}

nonisolated extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
