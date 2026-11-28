// Thin Swift wrappers over libghostty-vt for the daemon's headless terminals.

import DealerDaemonProtocol
import Foundation
import GhosttyVt

func vtBuildInfo(_ key: GhosttyBuildInfo) -> String {
    var s = GhosttyString(ptr: nil, len: 0)
    guard ghostty_build_info(key, &s) == GHOSTTY_SUCCESS, let p = s.ptr else { return "" }
    return String(decoding: UnsafeBufferPointer(start: p, count: s.len), as: UTF8.self)
}

func vtString(_ s: GhosttyString) -> String {
    guard let p = s.ptr, s.len > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: p, count: s.len), as: UTF8.self)
}

extension OpaquePointer {
    /// `ghostty_terminal_set` with a pointer to a value.
    @discardableResult
    func set<T>(_ opt: GhosttyTerminalOption, _ value: T) -> GhosttyResult {
        var v = value
        return withUnsafePointer(to: &v) { ghostty_terminal_set(self, opt, $0) }
    }
    @discardableResult
    func setCallback(_ opt: GhosttyTerminalOption, _ fn: UnsafeRawPointer?) -> GhosttyResult {
        ghostty_terminal_set(self, opt, fn)
    }

    func string(_ data: GhosttyTerminalData) -> String {
        var s = GhosttyString(ptr: nil, len: 0)
        guard ghostty_terminal_get(self, data, &s) == GHOSTTY_SUCCESS else { return "" }
        return vtString(s)
    }

    func bool(_ data: GhosttyTerminalData) -> Bool {
        var b = false
        _ = ghostty_terminal_get(self, data, &b)
        return b
    }

    func mode(_ value: UInt16, ansi: Bool = false) -> Bool {
        var cfg = GhosttyTerminalModeConfig(mode: ghostty_mode_new(value, ansi), value: false)
        _ = ghostty_terminal_get(self, GHOSTTY_TERMINAL_DATA_MODE, &cfg)
        return cfg.value
    }

    /// The whole terminal (scrollback included) as plain text, soft wraps joined, trailing blanks
    /// trimmed.
    func plainText() -> String {
        var opts = GhosttyFormatterTerminalOptions()
        opts.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        opts.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        opts.unwrap = true  // soft-wrapped lines read as one
        opts.trim = true
        opts.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        opts.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        var f: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &f, self, opts) == GHOSTTY_SUCCESS, let f else { return "" }
        defer { ghostty_formatter_free(f) }
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ghostty_formatter_format_alloc(f, nil, &ptr, &len) == GHOSTTY_SUCCESS else { return "" }
        defer { ghostty_free(nil, ptr, len) }
        guard let ptr, len > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
    }

    /// A GHOSTSNP snapshot of the terminal, or nil (e.g. mid-sequence past the continuation limit).
    func snapshot() -> Data? {
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ghostty_snapshot_encode_alloc(self, nil, &ptr, &len) == GHOSTTY_SUCCESS, let ptr else { return nil }
        defer { ghostty_free(nil, ptr, len) }
        return Data(bytes: ptr, count: len)
    }
}

func rgb(_ c: DaemonRGB) -> GhosttyColorRgb { GhosttyColorRgb(r: c.r, g: c.g, b: c.b) }

/// Applies the app's colors as the terminal's defaults (OSC overrides a program set stay).
func applyTheme(_ t: OpaquePointer, _ theme: DaemonTheme) {
    func color(_ opt: GhosttyTerminalOption, _ c: DaemonRGB?) {
        if let c { t.set(opt, rgb(c)) } else { ghostty_terminal_set(t, opt, nil) }
    }
    color(GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, theme.foreground)
    color(GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, theme.background)
    color(GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, theme.cursor)
    if let p = theme.palette, p.count == 256 {
        let colors = p.map(rgb)
        _ = colors.withUnsafeBufferPointer { ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, $0.baseAddress) }
    } else {
        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil)
    }
}

/// `dealer-daemon decode-snapshot`: GHOSTSNP bytes on stdin, the decoded terminal's grid and
/// plain text on stdout. A test tool: it lets the app-side self-test (which can't link vt)
/// check that a snapshot really holds the screen. Nothing touches disk.
func decodeSnapshotMain() -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let text: String? = data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> String? in
        guard let base = p.bindMemory(to: UInt8.self).baseAddress else { return nil }
        var dec: GhosttySnapshotDecoder?
        guard ghostty_snapshot_decoder_new_buf(nil, &dec, base, p.count) == GHOSTTY_SUCCESS, let dec else { return nil }
        defer { ghostty_snapshot_decoder_free(dec) }
        var t: GhosttyTerminal?
        guard ghostty_snapshot_decoder_decode(dec, &t) == GHOSTTY_SUCCESS, let t else { return nil }
        defer { ghostty_terminal_free(t) }
        var cols: UInt16 = 0, rows: UInt16 = 0
        _ = ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_COLS, &cols)
        _ = ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ROWS, &rows)
        return "GHOSTSNP \(cols)x\(rows)\n" + t.plainText()
    }
    guard let text else {
        FileHandle.standardError.write(Data("dealer-daemon: not a decodable snapshot\n".utf8))
        exit(1)
    }
    FileHandle.standardOutput.write(Data(text.utf8))
    exit(0)
}
