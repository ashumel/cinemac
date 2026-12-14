import AppKit
import CoreGraphics

/// Custom names for external monitors, kept in the `DisplayProductName` key of the display's
/// override file. The file is keyed by vendor and product, so two monitors of the same model
/// share one name, as they do in macOS itself.
///
/// macOS reads the override when the display connects, so a new name reaches the rest of the
/// system after the next reconnect. Cinemac never reconnects the display for a name: its own
/// UI shows the new name at once (`displayName(for:)`).
@MainActor
final class DisplayNameService {
    struct Identity: Equatable, Sendable {
        var vendor: UInt32
        var product: UInt32
        var serial: UInt32
    }

    enum NameError: Error, Equatable {
        case notRenamable
        case invalid(DisplayNameOverride.ValidationError)
        case unreadable(String)
        case write(PrivilegedWriteError)
    }

    private let writer: any PrivilegedFileWriter
    private let log: (String) -> Void
    /// EDIDs by identity: the registry walk is slow and the EDID doesn't change. Only found
    /// ones are kept, since the port's EDID shows up a little after the display does.
    private var edids: [String: [UInt8]] = [:]

    init(writer: any PrivilegedFileWriter, log: @escaping (String) -> Void = { _ in }) {
        self.writer = writer
        self.log = log
    }

    // MARK: Which displays

    /// External physical displays only: not built-in, and with an EDID on a real display port.
    /// Virtual displays, Sidecar and AirPlay have no such port, so they get no name option.
    func identity(for id: CGDirectDisplayID) -> Identity? {
        guard CGDisplayIsBuiltin(id) == 0 else { return nil }
        let identity = Identity(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id),
                                serial: CGDisplaySerialNumber(id))
        guard identity.vendor != 0, identity.vendor != 0xFFFF_FFFF, identity.product != 0xFFFF_FFFF,
              edidBytes(for: id, identity) != nil else { return nil }
        return identity
    }

    func canRename(_ id: CGDirectDisplayID) -> Bool { identity(for: id) != nil }

    // MARK: Reading

    /// The name in the monitor's EDID (descriptor `0xFC`), not the one macOS shows now, which
    /// may still be an old custom name.
    func defaultName(for id: CGDirectDisplayID) -> String? {
        guard let identity = identity(for: id), let bytes = edidBytes(for: id, identity) else { return nil }
        return try? EDIDParser.parse(bytes).get().name
    }

    func customName(for id: CGDirectDisplayID) -> String? {
        guard let identity = identity(for: id) else { return nil }
        return DisplayNameOverride.name(in: (try? readOverride(identity)) ?? nil)
    }

    /// What Cinemac shows: the custom name, else `fallback` (macOS's name for the display).
    func displayName(for id: CGDirectDisplayID, fallback: String) -> String {
        guard CGDisplayIsBuiltin(id) == 0 else { return fallback }
        let identity = Identity(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id), serial: 0)
        return DisplayNameOverride.name(in: (try? readOverride(identity)) ?? nil) ?? fallback
    }

    // MARK: Writing

    /// Validates and stores `raw`; an empty name resets to the default.
    func setName(_ raw: String, for id: CGDirectDisplayID) async throws(NameError) {
        switch DisplayNameOverride.validate(raw) {
        case .failure(let error): throw .invalid(error)
        case .success(let name): try await apply(name, to: id)
        }
    }

    func resetName(for id: CGDirectDisplayID) async throws(NameError) {
        try await apply(nil, to: id)
    }

    private func apply(_ name: String?, to id: CGDirectDisplayID) async throws(NameError) {
        guard let identity = identity(for: id) else { throw .notRenamable }
        let path = DisplayNameOverride.path(vendor: identity.vendor, product: identity.product)
        let change: DisplayNameOverride.FileChange
        do {
            change = try DisplayNameOverride.change(to: name, existing: readOverride(identity),
                                                    vendor: identity.vendor, product: identity.product)
        } catch {
            // A file we can't parse is someone else's: leave it alone rather than replace it.
            throw .unreadable(String(describing: error))
        }
        do {
            switch change {
            case .none:
                return
            case .write(let data):
                try await install(data, at: path)
                log("display name: wrote \(DisplayNameOverride.key) \(name.map { "“\($0)”" } ?? "removed") to \(path)")
            case .delete:
                try await writer.remove(path)
                log("display name: removed \(path) (nothing but its identity keys was left)")
            }
        } catch {
            throw .write(error)
        }
    }

    /// Through a temp file of ours: the privileged command only ever copies a fixed path.
    private func install(_ data: Data, at path: String) async throws(PrivilegedWriteError) {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "cinemac-override-\(UUID().uuidString).plist")
        do { try data.write(to: temp) } catch { throw .failed(error.localizedDescription) }
        defer { try? FileManager.default.removeItem(at: temp) }
        try await writer.install(temp, at: path)
    }

    // MARK: I/O

    private func readOverride(_ identity: Identity) throws -> [String: Any]? {
        let path = DisplayNameOverride.path(vendor: identity.vendor, product: identity.product)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try DisplayNameOverride.parse(Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func edidBytes(for id: CGDirectDisplayID, _ identity: Identity) -> [UInt8]? {
        let key = cacheKey(identity)
        if let cached = edids[key] { return cached }
        let bytes = ColorModeSystem.nodes(vendor: identity.vendor, product: identity.product,
                                          serial: identity.serial, displayID: id).edid
        if let bytes { edids[key] = bytes }
        return bytes
    }

    private func cacheKey(_ identity: Identity) -> String {
        "\(String(identity.vendor, radix: 16))-\(String(identity.product, radix: 16))-\(identity.serial)"
    }
}
