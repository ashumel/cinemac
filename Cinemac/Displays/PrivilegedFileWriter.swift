import AppKit
import Foundation

nonisolated enum PrivilegedWriteError: Error, Equatable {
    /// The user closed the password prompt.
    case cancelled
    /// The destination isn't a display override file.
    case refusedPath(String)
    case failed(String)
}

/// Writes display override files, which live in root-owned `/Library/Displays`. The UI only
/// talks to this protocol, so the AppleScript prompt can later become an `SMAppService.daemon`
/// helper without touching it.
@MainActor
protocol PrivilegedFileWriter {
    /// Puts `source` at `destination` as `root:wheel 0644`, creating its folder if needed.
    func install(_ source: URL, at destination: String) async throws(PrivilegedWriteError)
    /// Deletes `destination`.
    func remove(_ destination: String) async throws(PrivilegedWriteError)
}

/// Uses `do shell script … with administrator privileges`: the standard macOS password prompt,
/// naming Cinemac. The shell command is fixed; the only variable parts are the override path
/// (checked against the exact shape macOS uses, built from numbers) and our own temp file, and
/// both are single-quoted.
///
/// `NSAppleScript` runs on the main thread, so the Settings window doesn't redraw while the
/// password prompt (a separate process) is up. A launchd helper would fix that.
struct AppleScriptPrivilegedWriter: PrivilegedFileWriter {
    func install(_ source: URL, at destination: String) async throws(PrivilegedWriteError) {
        try Self.checkOverridePath(destination)
        guard Self.isSafe(source.path) else { throw .refusedPath(source.path) }
        let folder = (destination as NSString).deletingLastPathComponent
        let command = [
            "/bin/mkdir -p \(Self.quoted(folder))",
            "/bin/cp \(Self.quoted(source.path)) \(Self.quoted(destination))",
            "/usr/sbin/chown root:wheel \(Self.quoted(destination))",
            "/bin/chmod 644 \(Self.quoted(destination))",
        ].joined(separator: " && ")
        try run(command)
    }

    func remove(_ destination: String) async throws(PrivilegedWriteError) {
        try Self.checkOverridePath(destination)
        try run("/bin/rm -f \(Self.quoted(destination))")
    }

    private func run(_ command: String) throws(PrivilegedWriteError) {
        let source = "do shell script \"\(Self.appleScriptEscaped(command))\" with administrator privileges"
        guard let script = NSAppleScript(source: source) else { throw .failed("could not compile AppleScript") }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        guard let error else { return }
        if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw .cancelled }
        throw .failed(error[NSAppleScript.errorMessage] as? String ?? "\(error)")
    }

    // MARK: Pure helpers

    /// `/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<hex>/DisplayProductID-<hex>`.
    nonisolated static func checkOverridePath(_ path: String) throws(PrivilegedWriteError) {
        let pattern = #"^/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-[0-9a-f]{1,8}/DisplayProductID-[0-9a-f]{1,8}$"#
        guard path.range(of: pattern, options: .regularExpression) != nil else { throw .refusedPath(path) }
    }

    /// Our temp files: only plain path characters.
    nonisolated static func isSafe(_ path: String) -> Bool {
        path.hasPrefix("/") && path.range(of: #"^[A-Za-z0-9/._-]+$"#, options: .regularExpression) != nil
    }

    nonisolated static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    nonisolated static func appleScriptEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
