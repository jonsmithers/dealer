// One persistent pane in the daemon (#114): a pty, the child on its slave side, and a headless
// libghostty-vt terminal fed every byte of output, attached or not. The terminal answers the
// program's queries itself (the app's remote surface drops its own replies, #108), so answers
// are always current and come exactly once. Everything here runs on the main queue.

import Darwin
import DealerDaemonProtocol
import Foundation
import GhosttyVt

final class Pane {
    let id: DaemonPaneID
    let plan: DaemonLaunchPlan
    private(set) var config: DaemonTerminalConfig
    let tty: String
    private(set) var pid: pid_t
    private(set) var master: Int32
    private(set) var terminal: OpaquePointer?
    let startedAt = Date()
    private let startedMono = DispatchTime.now()
    unowned let daemon: Daemon

    /// The connection streaming this pane, if any (one at a time).
    var attached: ClientConnection?
    private(set) var exit: DaemonExit?
    private(set) var title = ""
    private(set) var pwd = ""
    private(set) var progress: DaemonProgress?
    private(set) var programStatus: [DaemonProgramStatus] = []
    private(set) var process: DaemonProcessInfo

    // While no app is attached (#116), in memory only: the CLI's journal (hook calls and job
    // outcomes the app couldn't take), and the bells and desktop notifications the program sent.
    // Handed to the next attach (`takeAway`), which replays them.
    private var journal: [DaemonJournalEntry] = []
    private var awayBells = 0
    private var awayNotifications: [DaemonNotification] = []
    static let maxAwayNotifications = 32

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    /// Bytes for the program (client input and the terminal's own replies), in order.
    private var toPty = Data()
    /// Events raised while a chunk is parsed; sent after that chunk's OUTPUT.
    private var pendingEvents: [DaemonEventMessage] = []
    /// Drops the terminal's writes while the daemon itself resizes it: the 2048 report a resize
    /// triggers is the app's to send (#108).
    private var suppressTerminalWrites = false
    private var focusEventsWereOn = false
    private var compressionToken: UInt64 = 0
    private var compressionDone = false
    // Stable storage for the strings the terminal's callbacks return.
    private var xtversion: UnsafeMutablePointer<UInt8>?
    private var xtversionLen = 0
    private var enquiry: UnsafeMutablePointer<UInt8>?
    private var enquiryLen = 0

    var isAlive: Bool { exit == nil }
    /// After its child exits, a pane keeps its terminal (and its exit screen) only when the user
    /// must see it: `wait_after_command`, or the failed-to-launch screen.
    var keepsScreenAfterExit: Bool { plan.waitAfterCommand || (exit?.abnormal ?? false) }

    init(id: DaemonPaneID, plan: DaemonLaunchPlan, config: DaemonTerminalConfig, daemon: Daemon) throws {
        self.id = id
        // The environment (the user's secrets) and the initial input aren't kept past the spawn.
        var kept = plan
        kept.env = []
        kept.initialInput = Data()
        self.plan = kept
        self.config = config
        self.daemon = daemon
        var cfg = config
        cfg.size.cols = max(1, cfg.size.cols)
        cfg.size.rows = max(1, cfg.size.rows)
        self.config = cfg

        // The terminal first, so not a byte of output is missed.
        var t: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &t, cfg.size.cols, cfg.size.rows) == GHOSTTY_SUCCESS, let t else {
            throw SpawnError.bad("ghostty_terminal_new failed")
        }
        terminal = t
        let child: SpawnedChild
        do { child = try spawnInPty(plan: plan, size: cfg.size) } catch {
            ghostty_terminal_free(t)
            terminal = nil
            throw error
        }
        pid = child.pid
        master = child.master
        tty = child.tty
        process = DaemonProcessInfo(foregroundPID: child.pid, foregroundName: nil, tty: child.tty)
        configureTerminal(t)

        let r = DispatchSource.makeReadSource(fileDescriptor: master, queue: .main)
        r.setEventHandler { [weak self] in self?.readPty() }
        readSource = r
        r.resume()

        // Termio.threadEnter queues the initial input right after the backend starts. Written
        // once, here, never again on attach (#111).
        if !plan.initialInput.isEmpty { writeToPty(plan.initialInput) }
    }

    deinit {
        free(xtversion)
        free(enquiry)
        if let terminal { ghostty_terminal_free(terminal) }
    }

    // MARK: - Terminal setup

    private func configureTerminal(_ t: OpaquePointer) {
        // Before any output (#109): lets a snapshot be taken while the parser is mid-sequence.
        t.set(GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, Int(8 << 20))
        if let b = config.scrollbackBytes { t.set(GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, b) }
        // The app's default modes (grapheme clustering among them), so both parsers agree.
        for m in config.modeDefaults {
            t.set(GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, GhosttyTerminalModeConfig(mode: ghostty_mode_new(m.mode, m.ansi), value: m.value))
        }
        if let s = config.cursorStyle {
            let style: GhosttyTerminalCursorStyle
            switch s {
            case "bar": style = GHOSTTY_TERMINAL_CURSOR_STYLE_BAR
            case "underline": style = GHOSTTY_TERMINAL_CURSOR_STYLE_UNDERLINE
            case "block_hollow": style = GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK_HOLLOW
            default: style = GHOSTTY_TERMINAL_CURSOR_STYLE_BLOCK
            }
            t.set(GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, style)
        }
        if let b = config.cursorBlink { t.set(GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, b) }
        applyTheme(t, config.theme)
        t.set(GHOSTTY_TERMINAL_OPT_TITLE_REPORT, config.titleReport)
        config.terminfoName.withCString { p in
            t.set(GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, GhosttyString(ptr: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), len: strlen(p)))
        }
        (xtversion, xtversionLen) = Pane.copy(config.xtversion)
        (enquiry, enquiryLen) = Pane.copy(config.enquiryResponse)

        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(self).toOpaque())
        t.setCallback(GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(Pane.writePtyCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, unsafeBitCast(Pane.titleCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_PWD_CHANGED, unsafeBitCast(Pane.pwdCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_ENQUIRY, unsafeBitCast(Pane.enquiryCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_XTVERSION, unsafeBitCast(Pane.xtversionCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_SIZE, unsafeBitCast(Pane.sizeCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_COLOR_SCHEME, unsafeBitCast(Pane.colorSchemeCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_DEVICE_ATTRIBUTES, unsafeBitCast(Pane.deviceAttributesCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_CLIPBOARD_READ, unsafeBitCast(Pane.clipboardReadCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, unsafeBitCast(Pane.clipboardWriteCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, unsafeBitCast(Pane.progressCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, unsafeBitCast(Pane.programStatusCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_SEMANTIC_PROMPT, unsafeBitCast(Pane.semanticPromptCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_RESET, unsafeBitCast(Pane.resetCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_BELL, unsafeBitCast(Pane.bellCallback, to: UnsafeRawPointer.self))
        t.setCallback(GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, unsafeBitCast(Pane.desktopNotificationCallback, to: UnsafeRawPointer.self))
        resizeTerminal(config.size)
    }

    private static func copy(_ s: String) -> (UnsafeMutablePointer<UInt8>?, Int) {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty else { return (nil, 0) }
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes.count)
        p.initialize(from: bytes, count: bytes.count)
        return (p, bytes.count)
    }

    private func resizeTerminal(_ s: DaemonGridSize) {
        guard let terminal else { return }
        suppressTerminalWrites = true
        let cw = s.cols > 0 ? s.widthPx / UInt32(s.cols) : 0
        let ch = s.rows > 0 ? s.heightPx / UInt32(s.rows) : 0
        _ = ghostty_terminal_resize(terminal, s.cols, s.rows, cw, ch)
        suppressTerminalWrites = false
    }

    // MARK: - Callbacks (synchronous, inside ghostty_terminal_vt_write)

    private static func pane(_ ud: UnsafeMutableRawPointer?) -> Pane? {
        ud.map { Unmanaged<Pane>.fromOpaque($0).takeUnretainedValue() }
    }

    private static let writePtyCallback: GhosttyTerminalWritePtyFn = { _, ud, data, len in
        guard let pane = pane(ud), let data else { return }
        pane.terminalWrote(UnsafeRawBufferPointer(start: data, count: len))
    }
    private static let titleCallback: GhosttyTerminalTitleChangedFn = { _, ud in pane(ud)?.titleChanged() }
    private static let pwdCallback: GhosttyTerminalPwdChangedFn = { _, ud in pane(ud)?.pwdChanged() }
    private static let enquiryCallback: GhosttyTerminalEnquiryFn = { _, ud in
        guard let p = pane(ud), let e = p.enquiry else { return GhosttyString(ptr: nil, len: 0) }
        return GhosttyString(ptr: UnsafePointer(e), len: p.enquiryLen)
    }
    private static let xtversionCallback: GhosttyTerminalXtversionFn = { _, ud in
        guard let p = pane(ud), let v = p.xtversion else { return GhosttyString(ptr: nil, len: 0) }
        return GhosttyString(ptr: UnsafePointer(v), len: p.xtversionLen)
    }
    private static let sizeCallback: GhosttyTerminalSizeFn = { _, ud, out in
        guard let p = pane(ud), let out else { return false }
        let s = p.config.size
        out.pointee = GhosttySizeReportSize(rows: s.rows, columns: s.cols,
                                            cell_width: s.cols > 0 ? s.widthPx / UInt32(s.cols) : 0,
                                            cell_height: s.rows > 0 ? s.heightPx / UInt32(s.rows) : 0)
        return true
    }
    private static let colorSchemeCallback: GhosttyTerminalColorSchemeFn = { _, ud, out in
        guard let p = pane(ud), let out else { return false }
        out.pointee = p.config.theme.scheme == .light ? GHOSTTY_COLOR_SCHEME_LIGHT : GHOSTTY_COLOR_SCHEME_DARK
        return true
    }
    /// What Ghostty's stream handler answers (VT220: level 2, color text, and clipboard access
    /// unless `clipboard-write = deny`; DA2 `>1;10;0`).
    private static let deviceAttributesCallback: GhosttyTerminalDeviceAttributesFn = { _, ud, out in
        guard let p = pane(ud), let out else { return false }
        var a = GhosttyDeviceAttributes()
        a.primary.conformance_level = 62
        let features: [UInt16] = p.config.clipboardWriteAllowed ? [22, 52] : [22]
        withUnsafeMutableBytes(of: &a.primary.features) { raw in
            let f = raw.bindMemory(to: UInt16.self)
            for (i, v) in features.enumerated() { f[i] = v }
        }
        a.primary.num_features = features.count
        a.secondary = GhosttyDeviceAttributesSecondary(device_type: 1, firmware_version: 10, rom_cartridge: 0)
        out.pointee = a
        return true
    }
    /// Never answered by the daemon (#108): an attached app's surface parses the same request
    /// from the stream and answers it after its own confirmation (#55), so the reply this denial
    /// produces is dropped in `terminalWrote`. Detached, the denial stands.
    private static let clipboardReadCallback: GhosttyTerminalClipboardReadFn = { _, _, req in
        guard let req, let reply = req.pointee.reply else { return }
        var r = GhosttyClipboardReadReply()
        r.size = MemoryLayout<GhosttyClipboardReadReply>.size
        r.result = GHOSTTY_CLIPBOARD_READ_RESULT_DENIED
        reply(req, &r)
    }
    private static let clipboardWriteCallback: GhosttyTerminalClipboardWriteFn = { _, _, req in
        guard let req, let reply = req.pointee.reply else { return }
        var r = GhosttyClipboardWriteReply()
        r.size = MemoryLayout<GhosttyClipboardWriteReply>.size
        r.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_DENIED
        reply(req, &r)
    }
    private static let progressCallback: GhosttyTerminalProgressReportFn = { _, ud, report in
        guard let p = pane(ud), let report else { return }
        let state: String
        switch report.pointee.state {
        case GHOSTTY_TERMINAL_PROGRESS_STATE_SET: state = "set"
        case GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR: state = "error"
        case GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE: state = "indeterminate"
        case GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE: state = "pause"
        default: state = "remove"
        }
        let pct = report.pointee.progress >= 0 ? Int(report.pointee.progress) : nil
        p.progressChanged(state == "remove" ? nil : DaemonProgress(state: state, percent: pct))
    }
    private static let programStatusCallback: GhosttyTerminalProgramStatusFn = { _, ud, s in
        guard let p = pane(ud), let s else { return }
        let r = s.pointee
        let states = ["idle", "working", "done", "blocked", "error", "clear"]
        let kinds = ["", "permission", "question", "auth"]
        p.programStatusReported(DaemonProgramStatus(
            state: Int(r.state.rawValue) < states.count ? states[Int(r.state.rawValue)] : "idle",
            kind: Int(r.kind.rawValue) < kinds.count ? kinds[Int(r.kind.rawValue)] : "",
            progress: r.progress >= 0 ? Int(r.progress) : nil,
            id: vtString(r.id), app: vtString(r.app), title: vtString(r.title), message: vtString(r.message)))
    }
    private static let semanticPromptCallback: GhosttyTerminalSemanticPromptFn = { _, ud, e in
        guard let p = pane(ud), let e, e.pointee.kind == GHOSTTY_SEMANTIC_PROMPT_PROMPT_START else { return }
        p.dropRunningStatus()
    }
    /// An attached app's surface parses the same BEL and OSC 9/777 itself; only what nobody saw is kept (#116).
    private static let bellCallback: GhosttyTerminalBellFn = { _, ud in
        guard let p = pane(ud), p.attached == nil else { return }
        p.awayBells += 1
    }
    private static let desktopNotificationCallback: GhosttyTerminalDesktopNotificationFn = { _, ud, n in
        guard let p = pane(ud), p.attached == nil, let n else { return }
        // A sized struct: read only what this libghostty-vt filled in.
        guard n.pointee.size >= MemoryLayout<GhosttyTerminalDesktopNotification>.size else { return }
        let title = vtString(n.pointee.title), body = vtString(n.pointee.body)
        p.awayNotifications.append(DaemonNotification(title: String(title.prefix(256)), body: String(body.prefix(1024)),
                                                      atMs: UInt64(Date().timeIntervalSince1970 * 1000)))
        if p.awayNotifications.count > maxAwayNotifications {
            p.awayNotifications.removeFirst(p.awayNotifications.count - maxAwayNotifications)
        }
    }
    private static let resetCallback: GhosttyTerminalResetFn = { _, ud in
        guard let p = pane(ud) else { return }
        p.programStatus.removeAll()
        p.progressChanged(nil)
    }

    /// Every write the terminal makes to the program: query answers, mode reports.
    private func terminalWrote(_ bytes: UnsafeRawBufferPointer) {
        if suppressTerminalWrites { return }
        let data = Data(bytes)
        // OSC 52 and kitty OSC 5522 replies are the attached app's to give (#108).
        if attached != nil, data.starts(with: Pane.osc52) || data.starts(with: Pane.osc5522) { return }
        // libghostty-vt has no visibility input; its reports say "visible". Use the app's.
        if data == Pane.visible, !config.view.visible {
            writeToPty(Pane.notVisible)
            return
        }
        writeToPty(data)
    }
    private static let osc52 = Data("\u{1b}]52;".utf8)
    private static let osc5522 = Data("\u{1b}]5522;".utf8)
    private static let visible = Data("\u{1b}[?999;1n".utf8)
    private static let notVisible = Data("\u{1b}[?999;2n".utf8)

    private func titleChanged() {
        guard let terminal else { return }
        let t = terminal.string(GHOSTTY_TERMINAL_DATA_TITLE)
        guard t != title else { return }
        title = t
        var m = DaemonEventMessage(nonce: 0, type: .title)
        m.title = t
        pendingEvents.append(m)
    }

    private func pwdChanged() {
        guard let terminal else { return }
        let p = Pane.path(fromPwd: terminal.string(GHOSTTY_TERMINAL_DATA_PWD))
        guard p != pwd else { return }
        pwd = p
        var m = DaemonEventMessage(nonce: 0, type: .pwd)
        m.pwd = p
        pendingEvents.append(m)
    }

    /// libghostty-vt keeps OSC 7 as sent (`file://host/path`, `kitty-shell-cwd://host/path`);
    /// the app's surface keeps the path, so report that.
    static func path(fromPwd raw: String) -> String {
        guard let r = raw.range(of: "://") else { return raw }
        let rest = raw[r.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return raw }
        let path = String(rest[slash...])
        return path.removingPercentEncoding ?? path
    }

    private func progressChanged(_ p: DaemonProgress?) {
        guard p != progress else { return }
        progress = p
        var m = DaemonEventMessage(nonce: 0, type: .progress)
        m.progress = p ?? DaemonProgress(state: "remove", percent: nil)
        pendingEvents.append(m)
    }

    /// Keeps the records by the spec's rules (one per id; clear removes a subtree; at most 256)
    /// and passes the report on.
    private func programStatusReported(_ s: DaemonProgramStatus) {
        if s.state == "clear" {
            programStatus.removeAll { s.id.isEmpty || $0.id == s.id || $0.id.hasPrefix(s.id + "/") }
        } else {
            programStatus.removeAll { $0.id == s.id }
            programStatus.append(s)
            if programStatus.count > 256 { programStatus.removeFirst(programStatus.count - 256) }
        }
        var m = DaemonEventMessage(nonce: 0, type: .programStatus)
        m.programStatus = s
        pendingEvents.append(m)
    }

    /// A new prompt or the program's exit ends `working` and `blocked` records.
    private func dropRunningStatus() {
        programStatus.removeAll { $0.state == "working" || $0.state == "blocked" }
    }

    // MARK: - Output

    private func readPty() {
        var buf = [UInt8](repeating: 0, count: 65536)
        // A bounded batch per event, so one busy pane can't starve the others.
        for _ in 0..<16 {
            let n = read(master, &buf, buf.count)
            if n > 0 {
                buf.withUnsafeBytes { feed(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            // 0 or EIO: every slave fd is closed. The exit arrives through SIGCHLD.
            readSource?.cancel()
            readSource = nil
            return
        }
    }

    /// Parses output, then streams it (and what it raised) to the attached client.
    private func feed(_ bytes: UnsafeRawBufferPointer) {
        guard let terminal, let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return }
        // Enabling focus events (1004) is answered with the current focus, as Ghostty's stream
        // handler does; the app's own answer is dropped in remote mode (#108). libghostty-vt
        // doesn't answer it, so the daemon checks the mode, and to answer in order with the
        // replies that follow it, a chunk that may hold the sequence is parsed one escape
        // sequence at a time.
        if bytes.count >= 4, memmem(base, bytes.count, "1004", 4) != nil {
            var start = 0
            for i in 1..<bytes.count where base[i] == 0x1b {
                ghostty_terminal_vt_write(terminal, base + start, i - start)
                answerFocusEnable(terminal)
                start = i
            }
            ghostty_terminal_vt_write(terminal, base + start, bytes.count - start)
        } else {
            ghostty_terminal_vt_write(terminal, base, bytes.count)
        }
        answerFocusEnable(terminal)
        attached?.sendOutput(Data(bytes))
        flushEvents()
    }

    private func answerFocusEnable(_ terminal: OpaquePointer) {
        let on = terminal.mode(1004)
        if on && !focusEventsWereOn { writeToPty(Data(config.view.focused ? "\u{1b}[I".utf8 : "\u{1b}[O".utf8)) }
        focusEventsWereOn = on
    }

    private func flushEvents() {
        guard !pendingEvents.isEmpty else { return }
        let events = pendingEvents
        pendingEvents.removeAll()
        if let c = attached { events.forEach { c.sendEvent($0) } }
    }

    // MARK: - Input

    func writeToPty(_ data: Data) {
        guard master >= 0, exit == nil else { return }
        toPty.append(data)
        flushPty()
    }

    private func flushPty() {
        while !toPty.isEmpty {
            let n = toPty.withUnsafeBytes { write(master, $0.baseAddress!, $0.count) }
            if n > 0 { toPty.removeSubrange(toPty.startIndex..<(toPty.startIndex + n)); continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                if writeSource == nil {
                    let w = DispatchSource.makeWriteSource(fileDescriptor: master, queue: .main)
                    w.setEventHandler { [weak self] in
                        self?.writeSource?.cancel()
                        self?.writeSource = nil
                        self?.flushPty()
                    }
                    writeSource = w
                    w.resume()
                }
                return
            }
            toPty.removeAll()  // EIO: the child is gone
            return
        }
    }

    // MARK: - Requests

    func resize(_ size: DaemonGridSize) {
        var s = size
        s.cols = max(1, s.cols)
        s.rows = max(1, s.rows)
        guard s != config.size else { return }
        config.size = s
        if master >= 0 {
            var ws = winsize(ws_row: s.rows, ws_col: s.cols, ws_xpixel: UInt16(clamping: s.widthPx), ws_ypixel: UInt16(clamping: s.heightPx))
            _ = ioctl(master, TIOCSWINSZ, &ws)
        }
        resizeTerminal(s)
        var m = DaemonEventMessage(nonce: 0, type: .resized)
        m.size = s
        attached?.sendEvent(m)
    }

    func setTheme(_ theme: DaemonTheme) {
        config.theme = theme
        if let terminal { applyTheme(terminal, theme) }
    }

    func setView(_ view: DaemonViewState) { config.view = view }

    /// Text of the screen and scrollback.
    func text() -> String { terminal?.plainText() ?? "" }

    func snapshot() -> Data? { terminal?.snapshot() }

    /// The current state as events, sent to a client right after its snapshot. Title and pwd are
    /// in the snapshot too (#109), but a client without a surface needs them.
    func stateEvents() -> [DaemonEventMessage] {
        var out: [DaemonEventMessage] = []
        var m = DaemonEventMessage(nonce: 0, type: .resized); m.size = config.size; out.append(m)
        m = DaemonEventMessage(nonce: 0, type: .title); m.title = title; out.append(m)
        m = DaemonEventMessage(nonce: 0, type: .pwd); m.pwd = pwd; out.append(m)
        refreshProcess(notify: false)
        m = DaemonEventMessage(nonce: 0, type: .process); m.process = process; out.append(m)
        if let progress { m = DaemonEventMessage(nonce: 0, type: .progress); m.progress = progress; out.append(m) }
        for s in programStatus { m = DaemonEventMessage(nonce: 0, type: .programStatus); m.programStatus = s; out.append(m) }
        if let exit { m = DaemonEventMessage(nonce: 0, type: .exited); m.exit = exit; out.append(m) }
        return out
    }

    /// Reads the foreground process group; sends `process` when it changed and `notify`.
    func refreshProcess(notify: Bool = true) {
        guard master >= 0, exit == nil else { return }
        let pgid = tcgetpgrp(master)
        guard pgid > 0, pgid != process.foregroundPID || process.foregroundName == nil else { return }
        var name = [CChar](repeating: 0, count: 256)
        let n = proc_name(pgid, &name, UInt32(name.count))
        process = DaemonProcessInfo(foregroundPID: pgid, foregroundName: n > 0 ? String(cString: name) : nil, tty: tty)
        if notify, let c = attached {
            var m = DaemonEventMessage(nonce: 0, type: .process)
            m.process = process
            c.sendEvent(m)
        }
    }

    /// Compresses idle scrollback a step at a time (#110: 479 MB → 33 MB for 50 panes × 10k
    /// lines). Called from the daemon's idle timer.
    func compressIfIdle() {
        guard let terminal else { return }
        var token: UInt64 = 0
        guard ghostty_terminal_compression_activity(terminal, &token) == GHOSTTY_SUCCESS else { return }
        if token != compressionToken {
            compressionToken = token
            compressionDone = false
            return  // not idle yet: wait a full interval without activity
        }
        guard !compressionDone else { return }
        var result = GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING
        for _ in 0..<8 where result == GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING {
            _ = ghostty_terminal_compress(terminal, GHOSTTY_TERMINAL_COMPRESSION_MODE_INCREMENTAL, &result)
        }
        if result != GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING { compressionDone = true }
        _ = ghostty_terminal_compression_activity(terminal, &compressionToken)
    }

    func info() -> DaemonPaneInfo {
        DaemonPaneInfo(id: id, pid: exit == nil ? pid : 0, size: config.size, title: title, pwd: pwd,
                       process: process, progress: progress, programStatus: programStatus,
                       atPrompt: terminal?.bool(GHOSTTY_TERMINAL_DATA_CURSOR_AT_PROMPT) ?? false,
                       attached: attached != nil, exit: exit,
                       startedAtMs: UInt64(startedAt.timeIntervalSince1970 * 1000),
                       pending: journal.count + awayBells + awayNotifications.count)
    }

    // MARK: - While away (#116)

    /// Keeps a CLI call for the next attach (the caller validated it).
    func keep(_ entry: DaemonJournalEntry) {
        var e = entry
        e.atMs = UInt64(Date().timeIntervalSince1970 * 1000)
        journal.append(e)
        if journal.count > DaemonJournalEntry.maxPerPane { journal.removeFirst(journal.count - DaemonJournalEntry.maxPerPane) }
    }

    /// For an attach: what the app should replay, handed over once, plus the current progress and
    /// program status (a new surface doesn't get them from the snapshot). nil when there's nothing.
    func takeAway() -> DaemonAwayReport? {
        let r = DaemonAwayReport(journal: journal, bells: awayBells, notifications: awayNotifications,
                                 progress: progress, programStatus: programStatus)
        journal = []
        awayBells = 0
        awayNotifications = []
        return r.isEmpty ? nil : r
    }

    // MARK: - Exit

    /// SIGCHLD reaped our child with `status`.
    func childExited(status: Int32) {
        guard exit == nil else { return }
        let runtime = (DispatchTime.now().uptimeNanoseconds - startedMono.uptimeNanoseconds) / 1_000_000
        // What the child wrote before it died is in the pty already: parse it before the screen.
        readRemaining()
        let signaled = (status & 0x7f) != 0 && (status & 0x7f) != 0x7f
        let sig = status & 0x7f
        let code = signaled ? UInt32(128 + sig) : UInt32((status >> 8) & 0xff)
        let e = DaemonExit(exitCode: code, signal: signaled ? sig : nil, runtimeMs: runtime,
                           abnormal: runtime <= UInt64(plan.abnormalExitMs))
        // Surface.childExited's screens, drawn here so the daemon's terminal (and every later
        // snapshot) matches what the app shows; #113's remote surface skips its own (#111).
        let screen = e.abnormal ? abnormalExitScreen(runtimeMs: runtime) : Pane.normalExitScreen
        screen.withUnsafeBytes { feed($0) }
        dropRunningStatus()
        exit = e
        closePty()
        var m = DaemonEventMessage(nonce: 0, type: .exited)
        m.exit = e
        attached?.sendEvent(m)
    }

    private func readRemaining() {
        guard master >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<1024 {
            let n = read(master, &buf, buf.count)
            if n > 0 { buf.withUnsafeBytes { feed(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }; continue }
            if n < 0 && errno == EINTR { continue }
            return
        }
    }

    /// "Process exited. Press any key to close the terminal." (Surface.childExited, no native
    /// GUI: Dealer doesn't handle show_child_exited): cursor hidden, keyboard unlocked (KAM off),
    /// kitty keyboard off.
    static let normalExitScreen = Data("\r\nProcess exited. Press any key to close the terminal.\u{1b}[?25l\u{1b}[2l\u{1b}[=0;1u".utf8)

    /// Surface.childExitedAbnormally, as VT bytes (#111). macOS: no exit code line.
    func abnormalExitScreen(runtimeMs: UInt64) -> Data {
        var s = "\r\u{1b}[0m"
        if !(terminal?.plainText().isEmpty ?? true) {
            s += "\n" + String(repeating: "\u{2501}", count: Int(config.size.cols)) + "\r\n\n"
        }
        s += "\u{1b}[91m\u{1b}[1mGhostty failed to launch the requested command:\u{1b}[0m\r\n\n"
        s += plan.argv.joined(separator: " ") + "\u{1b}[0m\r\n\n"
        s += "Runtime: \u{1b}[31m\(runtimeMs) ms\u{1b}[0m\r\n\n"
        s += "Press any key to close the window.\u{1b}[?25l"
        return Data(s.utf8)
    }

    private func closePty() {
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        toPty.removeAll()
        if master >= 0 { close(master); master = -1 }
    }

    /// Ends the pane: SIGHUP to the child's process group (Exec.zig killCommand), then the
    /// master closes, which hangs up the rest of the session. The daemon's reaper SIGKILLs a
    /// group that ignores the hangup.
    func kill() {
        if exit == nil, pid > 0 {
            killpg(pid, SIGHUP)
            daemon.watchForStragglers(pid)
        }
        closePty()
        if let terminal { ghostty_terminal_free(terminal) }
        terminal = nil
    }

    /// Frees the terminal of an exited pane that keeps no screen (its exit record stays).
    func releaseTerminal() {
        if let terminal { ghostty_terminal_free(terminal) }
        terminal = nil
    }
}
