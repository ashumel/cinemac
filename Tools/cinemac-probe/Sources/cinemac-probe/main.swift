import Foundation

let usage = """
cinemac-probe: research tool for the color-mode work (RGB/YCbCr link selection)

  info [--display ID|UUID] [--all-modes]
      Read-only. Identity, EDID (+ CTA flags), live link (IOAVVideoInterfaceGetLinkData),
      display modes with their WindowServer link descriptions, LinkDescription entries in
      WindowServer's preferences.
  set-link <index|rgb-full> [--display ID|UUID]
      Select a link description of the current mode (SLSConfigureDisplayOutputMode in one
      permanent CG transaction). One retrain. Reverted unless confirmed within 15 s.
  set-mode <mode-number> [--display ID|UUID]
      Select a display mode by number (SLSConfigureDisplayMode). Reverted unless confirmed.
  set-edid <file.bin|patched> --mode <n> [--display ID|UUID]
      Set a virtual EDID (IOAVServiceSetVirtualEDIDMode). 'patched' = current EDID with CTA
      flags 0xF1 -> 0x41. Saves the current EDID first. Reverted unless confirmed.
      The meaning of non-zero --mode values is not known; do not use without agreement.
  clear-edid [--display ID|UUID]
      IOAVServiceSetVirtualEDIDMode(mode 0, NULL).
  watch [--interval seconds]
      Read-only event log with timestamps. Ctrl-C prints counts.
"""

var arguments = Array(CommandLine.arguments.dropFirst())

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard arguments.indices.contains(index + 1) else { fail("\(name) needs a value") }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

let display = option("--display")
let command = arguments.first ?? "help"

do {
    switch command {
    case "info":
        try Commands.info(selector: display, allModes: flag("--all-modes"))
    case "set-link":
        guard arguments.count == 2 else { fail("usage: set-link <index|rgb-full>") }
        try Commands.setLink(selector: display, choice: arguments[1])
    case "set-mode":
        guard arguments.count == 2, let number = Int32(arguments[1]) else { fail("usage: set-mode <mode-number>") }
        try Commands.setMode(selector: display, number: number)
    case "set-edid":
        guard let modeText = option("--mode"), let mode = UInt32(modeText) else { fail("set-edid needs --mode <n>") }
        guard arguments.count == 2 else { fail("usage: set-edid <file.bin|patched> --mode <n>") }
        try Commands.setEDID(selector: display, source: arguments[1], mode: mode)
    case "clear-edid":
        try Commands.clearEDID(selector: display)
    case "watch":
        let interval = option("--interval").flatMap(Double.init) ?? 0.25
        Watcher().run(interval: interval)
    default:
        print(usage)
    }
} catch {
    fail("\(error)")
}
