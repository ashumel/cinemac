import Foundation
import IOKit
import Synchronization

// MARK: - Private IOAVService API
//
// Private functions exported by IOKit.framework on Apple Silicon. Declared here from their
// observed C signatures (the same ones MonitorControl and m1ddc rely on); this code is our own.
// They take plain scalars and pointers, so binding them with @_silgen_name is ABI-safe on arm64.
//
//   CFTypeRef IOAVServiceCreateWithService(CFAllocatorRef, io_service_t);   // returns +1
//   IOReturn  IOAVServiceReadI2C (IOAVServiceRef, uint32_t chip, uint32_t offset, void *buf, uint32_t len);
//   IOReturn  IOAVServiceWriteI2C(IOAVServiceRef, uint32_t chip, uint32_t offset, void *buf, uint32_t len);
//
// Only "Get VCP Feature" and "Capabilities Request" are sent. Both are DDC/CI *read* requests:
// the request packet is written, then the reply is read. No Set VCP command exists in this file.

@_silgen_name("IOAVServiceCreateWithService")
private nonisolated func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceReadI2C")
private nonisolated func IOAVServiceReadI2C(
    _ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32,
    _ buffer: UnsafeMutableRawPointer, _ length: UInt32
) -> IOReturn

@_silgen_name("IOAVServiceWriteI2C")
private nonisolated func IOAVServiceWriteI2C(
    _ service: CFTypeRef, _ chipAddress: UInt32, _ dataAddress: UInt32,
    _ buffer: UnsafeMutableRawPointer, _ length: UInt32
) -> IOReturn

// MARK: - Results

nonisolated struct DDCTarget: Sendable {
    var displayID: UInt32
    /// Registry entry ID of the display's `DCPAVServiceProxy`.
    var avServiceEntryID: UInt64?
    var unavailableReason: String?
}

nonisolated struct VCPValue: Codable, Sendable {
    var current: Int
    var maximum: Int
    /// VCP type byte: 0 = set parameter, 1 = momentary.
    var type: Int
}

nonisolated struct VCPReading: Codable, Sendable {
    var code: String
    var name: String
    var result: Reading<VCPValue>
    var attempts: Int
    var lastReplyHex: Reading<String>
}

nonisolated struct DDCDisplayResult: Codable, Sendable {
    var displayID: UInt32
    var avServiceEntryID: Reading<UInt64>
    var status: String
    var vcp: [VCPReading]
    var capabilities: Reading<String>
    var elapsedMs: Int
}

// MARK: - Reader

/// DDC/CI reads over the private IOAVService API.
/// All I2C traffic runs on one serial background queue; callers await with a timeout.
nonisolated enum DDCReader {
    static let queue = DispatchQueue(label: "Cinemac.DDC", qos: .userInitiated)

    static let codes: [(UInt8, String)] = [
        (0x10, "brightness"),
        (0x12, "contrast"),
        (0x62, "volume"),
        (0x8D, "mute"),
        (0x14, "colorPreset"),
    ]

    // DDC/CI constants.
    private static let chipAddress: UInt32 = 0x37      // 7-bit display address (0x6E/0x6F on the wire)
    private static let dataAddress: UInt32 = 0x51      // host "source address" sub-address
    private static let destinationWrite: UInt8 = 0x6E  // seed for request checksum
    private static let replyChecksumSeed: UInt8 = 0x50 // virtual host address, seed for reply checksum

    // Timing. DDC is slow: the spec asks for ≥ 40 ms between request and reply read.
    private static let replyDelayMicros: UInt32 = 50_000
    private static let retryDelayMicros: UInt32 = 100_000
    private static let maxAttempts = 4
    private static let perDisplayBudget: TimeInterval = 8

    /// Runs all targets serially on `queue`. Returns timeout placeholders for targets that did not
    /// finish within `timeout` (the queue keeps going; it cannot interrupt a blocked I2C call).
    static func read(_ targets: [DDCTarget], timeout: Duration) async -> [DDCDisplayResult] {
        let fallback = targets.map {
            DDCDisplayResult(
                displayID: $0.displayID,
                avServiceEntryID: Reading($0.avServiceEntryID, reason: $0.unavailableReason ?? "unknown"),
                status: "timeout: DDC did not finish within \(timeout)",
                vcp: [],
                capabilities: .unavailable("timed out"),
                elapsedMs: Int(timeout.components.seconds * 1000)
            )
        }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18

        return await withCheckedContinuation { continuation in
            let once = Mutex(false)
            let finish: @Sendable ([DDCDisplayResult]) -> Void = { results in
                let first = once.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: results) }
            }
            queue.async {
                finish(targets.map(readDisplay))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                finish(fallback)
            }
        }
    }

    private static func readDisplay(_ target: DDCTarget) -> DDCDisplayResult {
        let start = Date()
        func result(_ status: String, vcp: [VCPReading] = [], caps: Reading<String>) -> DDCDisplayResult {
            DDCDisplayResult(
                displayID: target.displayID,
                avServiceEntryID: Reading(target.avServiceEntryID, reason: target.unavailableReason ?? "unknown"),
                status: status,
                vcp: vcp,
                capabilities: caps,
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        }

        guard let entryID = target.avServiceEntryID else {
            let reason = target.unavailableReason ?? "no AV service"
            return result("skipped: \(reason)", caps: .unavailable(reason))
        }
        guard let service = IORegistryReader.service(registryEntryID: entryID) else {
            return result("error: AV service entry \(entryID) no longer exists", caps: .unavailable("no AV service"))
        }
        defer { IOObjectRelease(service) }
        guard let av = IOAVServiceCreateWithService(kCFAllocatorDefault, service)?.takeRetainedValue() else {
            return result("error: IOAVServiceCreateWithService returned nil", caps: .unavailable("no IOAVService"))
        }

        let deadline = start.addingTimeInterval(perDisplayBudget)
        var readings: [VCPReading] = []
        for (code, name) in codes {
            guard Date() < deadline else {
                readings.append(VCPReading(code: Hex.format(code, width: 2), name: name,
                                           result: .unavailable("skipped: per-display DDC budget exhausted"),
                                           attempts: 0, lastReplyHex: .unavailable("not attempted")))
                continue
            }
            readings.append(getVCP(av, code: code, name: name))
            usleep(replyDelayMicros)
        }

        let caps: Reading<String> = Date() < deadline
            ? readCapabilities(av, deadline: deadline)
            : .unavailable("skipped: per-display DDC budget exhausted")

        let ok = readings.filter { $0.result.value != nil }.count
        return result("read \(ok)/\(readings.count) VCP codes", vcp: readings, caps: caps)
    }

    // MARK: Get VCP Feature (opcode 0x01, reply opcode 0x02)

    private static func getVCP(_ av: CFTypeRef, code: UInt8, name: String) -> VCPReading {
        var lastError = "no attempt made"
        var lastReply: [UInt8]?
        for attempt in 1...maxAttempts {
            if attempt > 1 { usleep(retryDelayMicros) }

            var request: [UInt8] = [0x82, 0x01, code]
            request.append(checksum(seed: destinationWrite ^ UInt8(dataAddress), request))
            let writeStatus = request.withUnsafeMutableBytes {
                IOAVServiceWriteI2C(av, chipAddress, dataAddress, $0.baseAddress!, UInt32($0.count))
            }
            guard writeStatus == kIOReturnSuccess else {
                lastError = "write failed: \(ioReturnString(writeStatus))"
                continue
            }

            usleep(replyDelayMicros)

            var reply = [UInt8](repeating: 0, count: 11)
            let readStatus = reply.withUnsafeMutableBytes {
                IOAVServiceReadI2C(av, chipAddress, dataAddress, $0.baseAddress!, UInt32($0.count))
            }
            guard readStatus == kIOReturnSuccess else {
                lastError = "read failed: \(ioReturnString(readStatus))"
                continue
            }
            lastReply = reply

            switch parseVCPReply(reply, expectedCode: code) {
            case .success(let value):
                return VCPReading(code: Hex.format(code, width: 2), name: name, result: .value(value),
                                  attempts: attempt, lastReplyHex: .value(Hex.string(reply)))
            case .failure(let error):
                lastError = error.message
                if error.isFinal { return failure(code, name, error.message, attempt, reply) }
            }
        }
        return failure(code, name, lastError, maxAttempts, lastReply)
    }

    private static func failure(_ code: UInt8, _ name: String, _ message: String, _ attempts: Int, _ reply: [UInt8]?) -> VCPReading {
        VCPReading(code: Hex.format(code, width: 2), name: name, result: .unavailable(message),
                   attempts: attempts, lastReplyHex: Reading(reply.map(Hex.string), reason: "no reply read"))
    }

    struct ReplyError: Error {
        var message: String
        /// The display answered properly but does not support the code: retrying won't help.
        var isFinal = false
    }

    /// Reply layout: 6E 88 02 rc code type maxHi maxLo curHi curLo checksum.
    static func parseVCPReply(_ reply: [UInt8], expectedCode: UInt8) -> Result<VCPValue, ReplyError> {
        guard reply.count >= 11 else { return .failure(ReplyError(message: "reply too short")) }
        if reply.allSatisfy({ $0 == 0 }) || reply.allSatisfy({ $0 == 0xFF }) {
            return .failure(ReplyError(message: "empty reply (display did not answer)"))
        }
        guard checksum(seed: replyChecksumSeed, reply[0..<10]) == reply[10] else {
            return .failure(ReplyError(message: "reply checksum mismatch"))
        }
        guard reply[2] == 0x02 else {
            return .failure(ReplyError(message: "unexpected reply opcode \(Hex.format(reply[2], width: 2))"))
        }
        guard reply[4] == expectedCode else {
            return .failure(ReplyError(message: "reply is for VCP \(Hex.format(reply[4], width: 2))"))
        }
        guard reply[3] == 0 else {
            return .failure(ReplyError(message: "display reports VCP code unsupported (result \(reply[3]))", isFinal: true))
        }
        return .success(VCPValue(
            current: Int(reply[8]) << 8 | Int(reply[9]),
            maximum: Int(reply[6]) << 8 | Int(reply[7]),
            type: Int(reply[5])
        ))
    }

    // MARK: Capabilities Request (opcode 0xF3, reply opcode 0xE3)

    /// Reads the capabilities string in fragments of up to 32 bytes, addressed by offset.
    private static func readCapabilities(_ av: CFTypeRef, deadline: Date) -> Reading<String> {
        var collected: [UInt8] = []
        let maxFragments = 64

        for _ in 0..<maxFragments {
            guard Date() < deadline else {
                return .unavailable("budget exhausted after \(collected.count) bytes: " + printable(collected))
            }
            let offset = UInt16(collected.count)
            var fragment: [UInt8]?
            var lastError = ""
            for attempt in 1...maxAttempts {
                if attempt > 1 { usleep(retryDelayMicros) }
                var request: [UInt8] = [0x83, 0xF3, UInt8(offset >> 8), UInt8(offset & 0xFF)]
                request.append(checksum(seed: destinationWrite ^ UInt8(dataAddress), request))
                let w = request.withUnsafeMutableBytes {
                    IOAVServiceWriteI2C(av, chipAddress, dataAddress, $0.baseAddress!, UInt32($0.count))
                }
                guard w == kIOReturnSuccess else { lastError = "write failed: \(ioReturnString(w))"; continue }
                usleep(replyDelayMicros)

                var reply = [UInt8](repeating: 0, count: 38)
                let r = reply.withUnsafeMutableBytes {
                    IOAVServiceReadI2C(av, chipAddress, dataAddress, $0.baseAddress!, UInt32($0.count))
                }
                guard r == kIOReturnSuccess else { lastError = "read failed: \(ioReturnString(r))"; continue }

                switch parseCapabilitiesFragment(reply, expectedOffset: offset) {
                case .success(let data):
                    fragment = data
                case .failure(let error):
                    lastError = error.message
                    continue
                }
                break
            }
            guard let fragment else {
                // TODO: capabilities reads are flaky on some displays; consider longer delays per fragment.
                return .unavailable("fragment at offset \(offset) failed: \(lastError)"
                                    + (collected.isEmpty ? "" : "; partial: " + printable(collected)))
            }
            if fragment.isEmpty { break }
            collected.append(contentsOf: fragment)
            usleep(replyDelayMicros)
        }

        let text = printable(collected)
        return text.isEmpty ? .unavailable("display returned an empty capabilities string") : .value(text)
    }

    /// Reply layout: 6E (0x80|len) E3 offHi offLo data… checksum, where len counts E3 + offset + data.
    static func parseCapabilitiesFragment(_ reply: [UInt8], expectedOffset: UInt16) -> Result<[UInt8], ReplyError> {
        guard reply.count >= 6 else { return .failure(ReplyError(message: "reply too short")) }
        let length = Int(reply[1] & 0x7F)
        guard reply[1] & 0x80 != 0, length >= 3, length + 3 <= reply.count else {
            return .failure(ReplyError(message: "bad length byte \(Hex.format(reply[1], width: 2))"))
        }
        guard checksum(seed: replyChecksumSeed, reply[0..<(2 + length)]) == reply[2 + length] else {
            return .failure(ReplyError(message: "reply checksum mismatch"))
        }
        guard reply[2] == 0xE3 else {
            return .failure(ReplyError(message: "unexpected reply opcode \(Hex.format(reply[2], width: 2))"))
        }
        let offset = UInt16(reply[3]) << 8 | UInt16(reply[4])
        guard offset == expectedOffset else {
            return .failure(ReplyError(message: "reply offset \(offset), expected \(expectedOffset)"))
        }
        return .success(Array(reply[5..<(2 + length)]))
    }

    // MARK: Helpers

    static func checksum<C: Collection>(seed: UInt8, _ bytes: C) -> UInt8 where C.Element == UInt8 {
        bytes.reduce(seed, ^)
    }

    private static func printable(_ bytes: [UInt8]) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func ioReturnString(_ status: IOReturn) -> String {
        "0x" + String(UInt32(bitPattern: status), radix: 16)
    }
}
