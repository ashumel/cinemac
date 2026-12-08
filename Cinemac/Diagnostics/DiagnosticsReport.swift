import AppKit
import Foundation

nonisolated struct DiagnosticsReport: Codable, Sendable {
    var schemaVersion = 1
    var generatedAt: String
    var app: AppInfo
    var system: SystemInfo
    /// Detected form factor, display topology and the menu-bar symbol it maps to.
    var statusIcon: StatusIconReport
    var displays: Reading<[DisplayReport]>
    var ioRegistry: IORegistrySummary
    var ddc: [DDCDisplayResult]
    var recentEvents: [DisplayEvent]
}

nonisolated struct AppInfo: Codable, Sendable {
    var bundleIdentifier: Reading<String>
    var version: Reading<String>
    var build: Reading<String>
    var isSandboxed: Bool
}

nonisolated struct SystemInfo: Codable, Sendable {
    var macOSVersion: String
    var macOSBuild: Reading<String>
    var macModel: Reading<String>
}

nonisolated struct EDIDSection: Codable, Sendable {
    var source: String
    var hex: String
    var decoded: Reading<EDIDInfo>
}

/// Steps 2–4 merged for one display.
nonisolated struct DisplayReport: Codable, Sendable {
    var display: DisplayInfo
    var ioRegistry: DisplayRegistryMatch
    var edid: Reading<EDIDSection>
    var override: OverrideInfo
    var linkDescription: Reading<[LinkDescriptionEntry]>
}

nonisolated struct IORegistrySummary: Codable, Sendable {
    var classesRead: [String]
    var framebufferCount: Int
    var framebuffersWithDisplayCount: Int
    var portCount: Int
    var avServiceCount: Int
    var notes: [String]
    /// Nodes with a display attached that no CGDirectDisplayID could be matched to.
    var unmatchedFramebuffers: [FramebufferNode]
    var unmatchedPorts: [DisplayPortNode]
    var avServices: [AVServiceNode]
}

@MainActor
enum DiagnosticsBuilder {
    static let ddcTimeout: Duration = .seconds(20)
    static let recentEventCount = 200

    static func build(eventLog: DisplayEventLog, status: StatusIconReport) async -> DiagnosticsReport {
        let registry = IORegistryReader.snapshot()
        let windowServer = OverrideReader.loadWindowServerPlist()

        var notes: [String] = []
        var matchedFramebuffers = Set<UInt64>()
        var matchedPorts = Set<UInt64>()
        var ddcTargets: [DDCTarget] = []

        let displays: Reading<[DisplayReport]>
        switch DisplayInspector.onlineDisplayIDs() {
        case .unavailable(let reason):
            displays = .unavailable(reason)
        case .value(let ids):
            displays = .value(ids.map { id in
                let info = DisplayInspector.inspect(id)
                let match = DisplayMatcher.match(
                    .init(displayID: id, vendor: info.vendorID, model: info.modelID,
                          serial: info.serialNumber, isBuiltin: info.isBuiltin),
                    in: registry
                )
                if let fb = match.framebuffer.value { matchedFramebuffers.insert(fb.registryEntryID) }
                if let port = match.port.value { matchedPorts.insert(port.registryEntryID) }

                let edidBytes = match.port.value?.edidBytes
                let edid: Reading<EDIDSection>
                if let edidBytes, let port = match.port.value {
                    let decoded: Reading<EDIDInfo> = switch EDID.decode(edidBytes) {
                    case .success(let i): .value(i)
                    case .failure(let e): .unavailable(e.description)
                    }
                    edid = .value(EDIDSection(source: "\(port.className) #\(port.registryEntryID) key EDID",
                                              hex: Hex.string(edidBytes), decoded: decoded))
                } else if info.isBuiltin {
                    edid = .unavailable("built-in panel: no EDID exposed in IORegistry")
                } else {
                    edid = .unavailable("no IORegistry port node with EDID matched this display")
                }

                let linkDescription: Reading<[LinkDescriptionEntry]>
                switch (windowServer, info.uuid) {
                case (.failure(let error), _): linkDescription = .unavailable(error.message)
                case (_, .unavailable(let reason)): linkDescription = .unavailable("display UUID unknown: \(reason)")
                case (.success(let plist), .value(let uuid)):
                    linkDescription = OverrideReader.linkDescriptions(uuid: uuid, in: plist)
                }

                if info.isBuiltin {
                    ddcTargets.append(DDCTarget(displayID: id, avServiceEntryID: nil,
                                                unavailableReason: "built-in display (DDC not applicable)"))
                } else if let av = match.framebuffer.value?.avService.value {
                    ddcTargets.append(DDCTarget(displayID: id, avServiceEntryID: av.registryEntryID, unavailableReason: nil))
                } else {
                    ddcTargets.append(DDCTarget(displayID: id, avServiceEntryID: nil,
                                                unavailableReason: "no DCPAVServiceProxy linked to this display"))
                }

                return DisplayReport(
                    display: info,
                    ioRegistry: match,
                    edid: edid,
                    override: OverrideReader.readOverride(vendorID: info.vendorID, productID: info.modelID,
                                                          systemEDID: edidBytes),
                    linkDescription: linkDescription
                )
            })
        }

        let unmatchedFramebuffers = registry.framebuffers.filter { $0.hasDisplay && !matchedFramebuffers.contains($0.registryEntryID) }
        let unmatchedPorts = registry.ports.filter { $0.edidBytes != nil && !matchedPorts.contains($0.registryEntryID) }
        if unmatchedFramebuffers.isEmpty && unmatchedPorts.isEmpty {
            notes.append("every IORegistry node with a display attached was matched to a CGDirectDisplayID")
        } else {
            notes.append("some IORegistry nodes could not be matched reliably; see unmatchedFramebuffers / unmatchedPorts")
        }
        notes.append("framebuffer ↔ CG: vendor+product+serial from DisplayAttributes.ProductAttributes; built-in falls back to vendor + embedded location")
        notes.append("port ↔ CG: vendor+product+serial decoded from the port's EDID")
        notes.append("AV service ↔ framebuffer: DCPAVServiceProxy interface name prefix equals framebuffer provider name (e.g. dispext0)")

        // DDC runs off the main thread on its own serial queue.
        let ddc = await DDCReader.read(ddcTargets, timeout: ddcTimeout)

        let framebuffersWithDisplay = registry.framebuffers.filter(\.hasDisplay).count
        return DiagnosticsReport(
            generatedAt: Date().ISO8601Format(.iso8601.time(includingFractionalSeconds: true).year().month().day()),
            app: appInfo(),
            system: systemInfo(),
            statusIcon: status,
            displays: displays,
            ioRegistry: IORegistrySummary(
                classesRead: [IORegistryReader.framebufferClass, IORegistryReader.portClass, IORegistryReader.avServiceClass],
                framebufferCount: registry.framebuffers.count,
                framebuffersWithDisplayCount: framebuffersWithDisplay,
                portCount: registry.ports.count,
                avServiceCount: registry.avServices.count,
                notes: notes,
                unmatchedFramebuffers: unmatchedFramebuffers,
                unmatchedPorts: unmatchedPorts,
                avServices: registry.avServices
            ),
            ddc: ddc,
            recentEvents: Array(eventLog.events.suffix(recentEventCount))
        )
    }

    nonisolated static func encode(_ report: DiagnosticsReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }

    private static func appInfo() -> AppInfo {
        let info = Bundle.main.infoDictionary ?? [:]
        return AppInfo(
            bundleIdentifier: Reading(Bundle.main.bundleIdentifier, reason: "no bundle identifier"),
            version: Reading(info["CFBundleShortVersionString"] as? String, reason: "CFBundleShortVersionString missing"),
            build: Reading(info["CFBundleVersion"] as? String, reason: "CFBundleVersion missing"),
            isSandboxed: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        )
    }

    private static func systemInfo() -> SystemInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return SystemInfo(
            macOSVersion: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            macOSBuild: sysctlString("kern.osversion"),
            macModel: sysctlString("hw.model")
        )
    }

    nonisolated static func sysctlString(_ name: String) -> Reading<String> {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return .unavailable("sysctlbyname(\(name)) failed: errno \(errno)")
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return .unavailable("sysctlbyname(\(name)) failed: errno \(errno)")
        }
        return .value(String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self))
    }
}
