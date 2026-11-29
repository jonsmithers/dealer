// Attach as VT (#118): for a client whose Ghostty can't read this daemon's GHOSTSNP snapshots
// (another commit or runtime-patch level, after a Dealer update), the pane's screen goes out as
// plain VT sequences from libghostty-vt's VT formatter. Any terminal parses them; the client
// feeds them to a fresh surface, then the stream's raw output as usual. A stable part of protocol
// 1 (docs/daemon-protocol.md, "Stability"): today's daemons must keep serving tomorrow's apps.

import DealerDaemonProtocol
import Foundation
import GhosttyVt

extension OpaquePointer {
    /// The active screen, scrollback included, as VT: content with styles and hyperlinks, then
    /// the state a program relies on (modes that differ from the defaults, scrolling region, tab
    /// stops, keyboard modes, OSC 7 pwd, cursor position and style, charsets, kitty keyboard).
    /// Not the palette: the client keeps its own theme. Soft-wrapped lines go out whole, so a
    /// client at another width rewraps them; trailing blank rows stay, so the cursor lands where
    /// it was. nil when the formatter fails.
    func vtScreen() -> Data? {
        var opts = GhosttyFormatterTerminalOptions()
        opts.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        opts.emit = GHOSTTY_FORMATTER_FORMAT_VT
        opts.unwrap = true
        opts.trim = false
        opts.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        opts.extra.palette = false
        opts.extra.modes = true
        opts.extra.scrolling_region = true
        opts.extra.tabstops = true
        opts.extra.pwd = true
        opts.extra.keyboard = true
        opts.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        opts.extra.screen.cursor = true
        opts.extra.screen.style = true
        opts.extra.screen.hyperlink = true
        opts.extra.screen.protection = true
        opts.extra.screen.kitty_keyboard = true
        opts.extra.screen.charsets = true
        var f: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &f, self, opts) == GHOSTTY_SUCCESS, let f else { return nil }
        defer { ghostty_formatter_free(f) }
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ghostty_formatter_format_alloc(f, nil, &ptr, &len) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_free(nil, ptr, len) }
        guard let ptr, len > 0 else { return Data() }
        return Data(bytes: ptr, count: len)
    }
}

extension Pane {
    /// What `attach` with `format: "vt"` sends in place of the snapshot: the title (OSC 2; the
    /// formatter doesn't carry it), then the formatted screen. On the alternate screen it's that
    /// screen only: the formatter formats the active screen, so the primary screen's history
    /// isn't carried (the GHOSTSNP snapshot has both). An escape sequence the program left
    /// unfinished isn't carried either; its rest arrives as output.
    func vtScreen() -> Data? {
        guard let terminal, let screen = terminal.vtScreen() else { return nil }
        var out = Data()
        if !title.isEmpty {
            // Control characters can't end the OSC early: libghostty stored the title already parsed.
            out.append(Data("\u{1b}]2;\(title.filter { !$0.isASCII || $0.asciiValue! >= 0x20 })\u{1b}\\".utf8))
        }
        out.append(screen)
        return out
    }
}
