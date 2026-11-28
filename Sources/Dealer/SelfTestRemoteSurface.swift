import AppKit
import Carbon.HIToolbox
import GhosttyKit

// MARK: - Self-test section: remote surfaces (#113; folds in the #108, #109 and #111 spikes)
//
// `DEALER_SELFTEST_ONLY=remote surface:`, self-contained. Needs the `dealer.2` runtime patch.
// A remote pane gets a `RemoteSurfaceIO` instead of a pty, driven by `FakeDaemon`, an in-process
// loopback that plays dealer-daemon's end: it records what the surface writes and resizes, feeds
// output from a serial queue (never main), and can play a cooked tty that echoes typing back.
// Snapshots come from libghostty-vt through `dealer-daemon encode-snapshot` (the app can't link
// vt). Launch-plan steps compare names only; environment values are never printed.

/// The daemon's end of a remote surface, in-process (self-test only).
final class FakeDaemon {
    let io: RemoteSurfaceIO
    private let lock = NSLock()
    private var _written = Data()
    private var _resizes: [RemoteSurfaceIO.Size] = []
    /// Play a cooked tty with ECHO: printable input comes back as output.
    var echo = false

    init(snapshot: Data? = nil) {
        io = RemoteSurfaceIO(initialSnapshot: snapshot)
        io.onWrite = { [weak self] d in self?.received(d) }
        io.onResize = { [weak self] s in self?.lock.withLock { self?._resizes.append(s) } }
    }

    var written: Data { lock.withLock { _written } }
    var writtenText: String { String(decoding: written, as: UTF8.self) }
    var resizes: [RemoteSurfaceIO.Size] { lock.withLock { _resizes } }
    func clearWritten() { lock.withLock { _written.removeAll() } }

    func feed(_ s: String, wait: Bool = true) {
        if wait { io.feedAndWait(Data(s.utf8)) } else { io.feed(Data(s.utf8)) }
    }

    private func received(_ data: Data) {
        guard !Thread.isMainThread else { fatalError("onWrite ran on main") }
        lock.withLock { _written.append(data) }
        guard echo else { return }
        var out = Data()
        for b in data {
            switch b {
            case 0x0D: out.append(contentsOf: [0x0D, 0x0A])
            case 0x7F: out.append(contentsOf: [0x08, 0x20, 0x08])
            case 0x20..<0x7F, 0x80...: out.append(b)
            default: break
            }
        }
        if !out.isEmpty { io.feed(out) }
    }

    /// GHOSTSNP bytes for `vt` played into a fresh libghostty-vt terminal of this grid, from
    /// `dealer-daemon encode-snapshot`, or the reason there are none.
    static func encodeSnapshot(_ vt: String, columns: Int, rows: Int) -> Result<Data, SnapshotError> {
        guard let exe = Bundle.main.executableURL else { return .failure(.init("no executable URL")) }
        let daemon = exe.deletingLastPathComponent().appendingPathComponent("dealer-daemon")
        guard FileManager.default.isExecutableFile(atPath: daemon.path) else {
            return .failure(.init("no dealer-daemon at \(daemon.path)"))
        }
        let p = Process()
        p.executableURL = daemon
        p.arguments = ["encode-snapshot", "--cols", String(columns), "--rows", String(rows)]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(.init("can't run dealer-daemon: \(error)")) }
        // Read while writing: a snapshot bigger than the pipe buffer would block the child.
        var out = Data()
        let reader = DispatchQueue(label: "dealer.selftest.snapshot-read")
        let done = DispatchSemaphore(value: 0)
        reader.async { out = output.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        input.fileHandleForWriting.write(Data(vt.utf8))
        try? input.fileHandleForWriting.close()
        done.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0, out.starts(with: Data("GHOSTSNP".utf8)) else {
            return .failure(.init("dealer-daemon encode-snapshot exited \(p.terminationStatus), \(out.count) bytes"))
        }
        return .success(out)
    }

    struct SnapshotError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }
}

extension TerminalWindowController {
    func remoteSurfaceSelfTestSteps(_ t: SelfTestKit) {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "dealer-remote-\(getpid())/work dir"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var daemon = FakeDaemon()
        var live = false
        var problem: String?

        func pane(_ n: String = "rs") -> Pane { t.pane(n) }
        func s(_ n: String = "rs") -> ghostty_surface_t? { pane(n).surface.surface }
        func screen(_ n: String = "rs") -> String { pane(n).surface.readText(scrollback: false) ?? "" }
        func esc(_ s: String) -> String {
            s.unicodeScalars.map { $0.value < 0x20 || $0.value == 0x7F ? String(format: "\\x%02x", $0.value) : String($0) }.joined()
        }
        func key(_ ch: String, _ code: Int, _ n: String = "rs") {
            let v = pane(n).surface
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: v.window?.windowNumber ?? 0, context: nil, characters: ch,
                                               charactersIgnoringModifiers: ch, isARepeat: false, keyCode: UInt16(code)) else { continue }
                if type == .keyDown { v.keyDown(with: e) } else { v.keyUp(with: e) }
            }
        }
        func skipped() -> String? {
            print("      (skipped: ghostty couldn't create terminal surfaces here)")
            return nil
        }
        func problems(_ list: [String]) -> String? { list.isEmpty ? nil : list.joined(separator: "; ") }
        /// A new tab holding a remote pane for `d`, focused.
        @discardableResult
        func openRemote(_ d: FakeDaemon, _ name: String, input: String? = nil, command: String? = nil) -> Pane? {
            guard let deck = self.focusedDeck else { return nil }
            let p = self.makePane(workingDirectory: nil, command: command, input: input, remote: d.io)
            let tab = Tab(root: Node(p))
            deck.tabs.insert(tab, at: deck.activeIndex + 1)
            deck.activeIndex += 1
            self.finishChange(focus: p, change: .newTab)
            t.named(p, name)
            return p
        }
        // MARK: Launch plan (#111)

        t.step("remote surface: libghostty plans what a pane would exec (login shell, env_vars, cwd, input)", nil, {
            let id = 999_113
            guard let p = LaunchPlan.forPane(id: id, workingDirectory: dir, input: "echo planned\r") else {
                return "ghostty_surface_launch_plan returned nil"
            }
            print("      \(p)")
            var bad: [String] = []
            if p.argv.first != "/usr/bin/login" { bad.append("argv[0] is \(p.argv.first ?? "nil"), not macOS's login wrapper") }
            if !p.argv.contains("-flp") { bad.append("no -flp login flags") }
            if p.cwd.map(ControlJobs.canonical) != ControlJobs.canonical(dir) { bad.append("cwd isn't the requested directory") }
            if p.value(of: "PWD") != p.cwd { bad.append("PWD isn't the cwd") }
            if p.value(of: "DEALER_PANE_ID") != String(id) { bad.append("env_vars (DEALER_PANE_ID) missing") }
            if p.value(of: "TERM") != "xterm-ghostty" { bad.append("TERM isn't xterm-ghostty") }
            for k in ["TERMINFO", "GHOSTTY_RESOURCES_DIR", "GHOSTTY_SHELL_FEATURES", "TERM_PROGRAM"] where p.value(of: k) == nil {
                bad.append("\(k) missing")
            }
            if p.value(of: "GHOSTTY_SURFACE_ID") != String(format: "0x%016llx", p.surfaceID) { bad.append("GHOSTTY_SURFACE_ID != surface_id") }
            if p.input != Data("echo planned\r".utf8) { bad.append("input isn't the raw bytes passed (\(p.input.count) bytes)") }
            if p.waitAfterCommand { bad.append("a shell pane shouldn't wait after its command") }
            if p.abnormalExitMs == 0 { bad.append("abnormal_exit_ms is 0") }
            guard let c = LaunchPlan.forPane(id: id, workingDirectory: dir, command: "false") else { return "no --command plan" }
            if !c.waitAfterCommand { bad.append("a --command plan should wait after its command") }
            if c.argv.last != "exec -l false" { bad.append("the command isn't wrapped as `exec -l false`") }
            return problems(bad)
        }) {}

        // A normal pane whose command (run by ghostty as `login … bash -c 'exec -l CMD'`, no rc
        // files) writes its environment's names, and the values of a few non-secret variables,
        // to files; its plan must name the same variables. Values are compared, never printed.
        let ownVars = ["TERM", "TERMINFO", "TERM_PROGRAM", "COLORTERM", "GHOSTTY_RESOURCES_DIR",
                       "GHOSTTY_SHELL_FEATURES", "DEALER_PANE_ID", "DEALER_SOCKET", "DEALER_CLI"]
        let namesFile = dir + "/env.names", valsFile = dir + "/env.vals"
        let envCommand = "/bin/sh -c " + CLI.shellQuote(
            // NUL-separated, so a value with newlines can't pass for a name.
            "/usr/bin/env -0 | /usr/bin/tr '\\n\\000' '\\r\\n' | /usr/bin/sed 's/=.*//' > '\(namesFile).tmp'; "
                + "for k in \(ownVars.joined(separator: " ")); do printf '%s=%s\\n' \"$k\" \"$(printenv \"$k\")\"; done > '\(valsFile)'; "
                + "mv '\(namesFile).tmp' '\(namesFile)'")
        var normal: Pane?
        t.step("remote surface: the launch plan's environment names match a normal pane's", nil, {
            guard let n = normal, n.surface.surface != nil else { return skipped() }
            if let w = SelfTest.waitUntil("the normal pane's env dump", timeout: 10, { fm.fileExists(atPath: namesFile) }) { return w }
            defer { try? fm.removeItem(atPath: namesFile); try? fm.removeItem(atPath: valsFile) }
            guard let plan = LaunchPlan.forPane(id: n.id, workingDirectory: dir, command: envCommand) else { return "no plan" }
            func lines(_ f: String) -> [String] {
                ((try? String(contentsOfFile: f, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            }
            let a = Set(plan.envNames), b = Set(lines(namesFile))
            // What `login -p`, bash and sh set or drop on their way to the command.
            let onTheWay: Set<String> = ["_", "SHLVL", "OLDPWD", "PWD", "HOME", "SHELL", "USER", "LOGNAME", "PATH"]
            // Only Ghostty's and Dealer's own names are shown; the rest are the user's, counted.
            func shown(_ names: Set<String>) -> String {
                let own = names.filter { $0.hasPrefix("GHOSTTY_") || $0.hasPrefix("DEALER_") || $0.hasPrefix("TERM") }
                return "\(own.sorted())\(names.count > own.count ? " + \(names.count - own.count) other" : "")"
            }
            let missing = a.subtracting(b).subtracting(onTheWay), extra = b.subtracting(a).subtracting(onTheWay)
            print("      names: plan \(a.count), pane \(b.count); only in plan: \(shown(missing)); only in pane: \(shown(b.subtracting(a)))")
            var bad: [String] = []
            if !missing.isEmpty { bad.append("the plan sets names the pane doesn't get: \(shown(missing))") }
            if !extra.isEmpty { bad.append("the pane gets names the plan lacks: \(shown(extra))") }
            var vals: [String: String] = [:]
            for l in lines(valsFile) { if let eq = l.firstIndex(of: "=") { vals[String(l[..<eq])] = String(l[l.index(after: eq)...]) } }
            for k in ownVars where (plan.value(of: k) ?? "") != (vals[k] ?? "") { bad.append("\(k) differs") }
            return problems(bad)
        }) {
            guard let deck = self.focusedDeck else { return }
            let p = self.controlNewTab(in: deck, after: nil, workingDirectory: dir, command: envCommand, title: nil, focus: true)
            t.named(p, "rs-normal")
            normal = p
        }

        // MARK: A remote pane (#108)

        t.step("remote surface: a remote pane has no pty, types no initial input, and follows fed prompt marks", nil, {
            guard live else { return skipped() }
            return problem
        }) {
            daemon = FakeDaemon()
            // An initial input (a ghostty `input`, session restore's resume) is the daemon's to type.
            openRemote(daemon, "rs", input: "remote-initial-input\r")
            live = s() != nil
            guard let s = s() else { return }
            var bad: [String] = []
            if ghostty_surface_foreground_pid(s) != 0 { bad.append("foreground_pid \(ghostty_surface_foreground_pid(s))") }
            let tty = ghostty_surface_tty_name(s)
            if tty.len != 0 { bad.append("tty_name not empty") }
            ghostty_string_free(tty)
            if ghostty_surface_process_exited(s) { bad.append("process_exited") }
            // needs_confirm_quit reads this side's terminal: busy until a prompt (OSC 133;A) is fed.
            let busyBefore = ghostty_surface_needs_confirm_quit(s)
            daemon.feed("\u{1B}]133;A\u{07}remote $ ")
            let atPrompt = SelfTest.waitUntil(timeout: 2) { !ghostty_surface_needs_confirm_quit(s) }
            if !busyBefore || !atPrompt { bad.append("needs_confirm_quit before/after a fed prompt: \(busyBefore)/\(!atPrompt)") }
            if !SelfTest.waitUntil(timeout: 2, { screen().contains("remote $") }) { bad.append("fed prompt not on screen") }
            _ = SelfTest.waitUntil(timeout: 0.5) { !daemon.written.isEmpty }
            if daemon.writtenText.contains("remote-initial-input") { bad.append("the initial input was written") }
            problem = problems(bad)
        }

        // #109: Surface.init's resize (at the embedded apprt's 800x600) and the layout's first
        // set_size are coalesced on the io thread, so the program sees one resize, to the real
        // size. A snapshot taken at the pane's grid then needs no reflow (see the snapshot step).
        t.step("remote surface: the first resize is coalesced: resize_cb sees only the pane's real size", nil, {
            guard live, let s = s() else { return skipped() }
            let size = ghostty_surface_size(s)
            let want = "\(size.columns)x\(size.rows)"
            if let w = SelfTest.waitUntil("resize_cb", timeout: 3, { !daemon.resizes.isEmpty }) { return w }
            print("      resize_cb: \(daemon.resizes), surface \(want)")
            let grids = daemon.resizes.map { "\($0.columns)x\($0.rows)" }
            return grids.allSatisfy({ $0 == want }) ? nil : "resize_cb saw \(grids), want only \(want)"
        }) {}

        t.step("remote surface: typing goes out through write_cb and echoes back through io_feed", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            daemon.echo = true
            daemon.feed("\r\nremote $ ")
            daemon.clearWritten()
            key("a", kVK_ANSI_A); key("b", kVK_ANSI_B); key("c", kVK_ANSI_C)
            let echoed = SelfTest.waitUntil(timeout: 3) { screen().contains("remote $ abc") }
            problem = daemon.writtenText == "abc" && echoed ? nil
                : "written \"\(esc(daemon.writtenText))\", screen \"\(esc(screen().trimmingCharacters(in: .whitespacesAndNewlines)))\""
            daemon.echo = false
        }

        t.step("remote surface: the program's queries get no reply from this side (\\e[6n, DA, DSR, XTVERSION, colors, sizes, ...)", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            daemon.clearWritten()
            let queries = [
                "\u{1B}[6n", "\u{1B}[c", "\u{1B}[>c", "\u{1B}[5n", "\u{1B}[?6n", "\u{1B}[>q", "\u{1B}[?u",
                "\u{1B}]10;?\u{07}", "\u{1B}]11;?\u{07}", "\u{1B}]4;1;?\u{07}", "\u{1B}]21;foreground=?\u{07}",
                "\u{1B}]7501;?\u{07}", "\u{1B}[?2004$p", "\u{1B}[4$p", "\u{1B}P+q544e\u{1B}\\", "\u{1B}P$qm\u{1B}\\",
                "\u{1B}[14t", "\u{1B}[16t", "\u{1B}[18t", "\u{1B}[21t", "\u{05}", "\u{1B}[?996n",
                "\u{1B}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1B}\\",
                // Mode sets that answer at once: 2048 (size), 1004 (focus), 2031 (color scheme), 2033 (visibility).
                "\u{1B}[?2048h", "\u{1B}[?1004h", "\u{1B}[?2031h", "\u{1B}[?2033h",
            ]
            daemon.feed(queries.joined())
            // Anything those queued for the termio thread is ahead of this key in its mailbox.
            pane().surface.typeText("Z")
            let got = SelfTest.waitUntil(timeout: 3) { daemon.writtenText.contains("Z") }
            problem = got && daemon.writtenText == "Z" ? nil : "written \"\(esc(daemon.writtenText))\""
            print("      after \(queries.count) queries, written: \"\(esc(daemon.writtenText))\"")
        }

        t.step("remote surface: focus changes go out as focus reports (mode 1004), as input", nil, {
            live ? problem : skipped()
        }) {
            guard live, let s = s() else { return }
            daemon.clearWritten()
            ghostty_surface_set_focus(s, false)
            ghostty_surface_set_focus(s, true)
            let ok = SelfTest.waitUntil(timeout: 3) {
                daemon.writtenText.contains("\u{1B}[O") && daemon.writtenText.contains("\u{1B}[I")
            }
            problem = ok ? nil : "written \"\(esc(daemon.writtenText))\""
        }

        t.step("remote surface: a resize goes out through resize_cb, and the 2048 in-band report as input", nil, {
            live ? problem : skipped()
        }) {
            guard live, let s = s() else { return }
            daemon.clearWritten()
            let before = daemon.resizes.count
            let original = ghostty_surface_size(s)
            let scale = pane().surface.window?.backingScaleFactor ?? 2
            ghostty_surface_set_size(s, UInt32(600 * scale), UInt32(300 * scale))
            let ok = SelfTest.waitUntil(timeout: 3) { daemon.resizes.count > before && daemon.writtenText.contains("\u{1B}[48;") }
            let size = ghostty_surface_size(s)
            let want = "\(size.columns)x\(size.rows)"
            let last = daemon.resizes.last.map { "\($0.columns)x\($0.rows)" }
            problem = ok && last == want ? nil
                : "resizes \(daemon.resizes), want \(want), written \"\(esc(daemon.writtenText))\""
            // Back to the layout's size, and wait until that resize has gone out: it's coalesced
            // (25 ms) on the io thread, so its 2048 report would otherwise land in the next step's
            // writes, ahead of what that step waits for.
            ghostty_surface_set_size(s, original.width_px, original.height_px)
            let report = "\u{1B}[48;\(original.rows);\(original.columns);"
            if let w = SelfTest.waitUntil("the resize back to \(original.columns)x\(original.rows)", timeout: 3, {
                daemon.resizes.last.map { $0.columns == original.columns && $0.rows == original.rows } == true
                    && daemon.writtenText.contains(report)
            }) { problem = problem ?? w }
            daemon.io.outbound.sync {}  // nothing it queued is still on its way
        }

        let pb = NSPasteboard(name: NSPasteboard.Name("dealer-selftest-remote-\(getpid())"))
        let cbConfig = NSTemporaryDirectory() + "dealer-selftest-remote-\(getpid()).ghostty"
        t.step("remote surface: an OSC 52 read asks through the #55 question and answers through write_cb", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            let saved = (GhosttyClipboard.pasteboard, GhosttyClipboard.isKey, GhosttyRuntime.configFileOverride)
            defer {
                GhosttyClipboard.pasteboard = saved.0
                GhosttyClipboard.isKey = saved.1
                GhosttyRuntime.configFileOverride = saved.2
                _ = GhosttyRuntime.shared.reloadConfig()
                pb.releaseGlobally()
            }
            pb.clearContents()
            pb.setString("remote-ok", forType: .string)
            GhosttyClipboard.pasteboard = pb
            GhosttyClipboard.isKey = { _ in true }
            try? "clipboard-read = ask\nclipboard-write = allow\n".write(toFile: cbConfig, atomically: true, encoding: .utf8)
            GhosttyRuntime.configFileOverride = cbConfig
            _ = GhosttyRuntime.shared.reloadConfig()
            daemon.clearWritten()
            let before = Confirmation.autoAccepted.count
            daemon.feed("\u{1B}]52;c;?\u{07}")
            let want = "\u{1B}]52;c;" + Data("remote-ok".utf8).base64EncodedString()
            // Among the writes, wherever it lands: a report (focus, 2048) may go out around it.
            let ok = SelfTest.waitUntil(timeout: 5) { daemon.writtenText.contains(want + "\u{1B}\\") }
            problem = ok && Confirmation.autoAccepted.count == before + 1 ? nil
                : "written \"\(esc(daemon.writtenText))\", \(Confirmation.autoAccepted.count - before) question(s)"
            try? fm.removeItem(atPath: cbConfig)
        }

        t.step("remote surface: pushed process info shows in dealer list (tty, foreground) and clears", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            func row() -> [String: Any]? {
                let r = ControlHandler.handle(["cmd": "list", "args": [:]])
                func rows(_ v: Any?, _ keys: ArraySlice<String>) -> [[String: Any]] {
                    let list = v as? [[String: Any]] ?? []
                    guard let k = keys.first else { return list }
                    return list.flatMap { rows($0[k], keys.dropFirst()) }
                }
                let windows = (r["result"] as? [String: Any])?["windows"]
                return rows(windows, ["workspaces", "decks", "tabs", "panes"]).first { $0["id"] as? Int == pane().id }
            }
            var bad: [String] = []
            // Our own pid stands in for the remote program: a real process the list can describe.
            daemon.io.setProcessInfo(pid: UInt64(getpid()), ttyName: "/dev/ttys-remote-test")
            if let r = row() {
                if r["tty"] as? String != "/dev/ttys-remote-test" { bad.append("tty \(r["tty"] ?? "nil")") }
                if (r["foreground"] as? [String: Any])?["pid"] as? Int != Int(getpid()) { bad.append("foreground \(r["foreground"] ?? "nil")") }
            } else { bad.append("the remote pane isn't in dealer list") }
            if let s = s(), ghostty_surface_foreground_pid(s) != UInt64(getpid()) { bad.append("ghostty_surface_foreground_pid") }
            // From a background thread too (the daemon client's), applied on main.
            let cleared = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { daemon.io.setProcessInfo(pid: 0, ttyName: ""); cleared.signal() }
            cleared.wait()
            _ = SelfTest.waitUntil(timeout: 2) { (row()?["tty"] as? String) == nil }
            if let r = row(), !(r["tty"] is NSNull) || !(r["foreground"] is NSNull) { bad.append("not cleared: tty \(r["tty"] ?? "nil")") }
            problem = problems(bad)
        }

        // MARK: Snapshot (#109)

        var snapPane: Pane?
        var snapGrid = (columns: 0, rows: 0)
        t.step("remote surface: a pane created from a snapshot renders it (history, screen, title, pwd, scroll region)", nil, {
            guard live else { return skipped() }
            return problem
        }) {
            // A new tab in this deck gets the deck's grid, which "rs" has again.
            guard live, let s = s() else { return }
            let size = ghostty_surface_size(s)
            let cols = Int(size.columns), rows = Int(size.rows)
            snapGrid = (cols, rows)
            // History (ED 2 then clears the screen's own rows), then a header and a footer outside a scroll region, a line
            // exactly as wide as the grid (a reflow to another width would break it), a title and
            // an OSC 7 cwd, and finally a CSI cut in half (the continuation).
            var vt = ""
            for i in 1...300 { vt += "history line \(i)\r\n" }
            vt += "\u{1B}[2J\u{1B}[H" + "HEADER" + "\u{1B}[\(rows);1H" + "FOOTER"
            vt += "\u{1B}[2;\(rows - 1)r\u{1B}[3;1H"
            vt += String(repeating: "=", count: cols - 1) + "|"
            vt += "\u{1B}[5;1Hbody"
            vt += "\u{1B}]2;restored title\u{07}\u{1B}]7;file://localhost/tmp/remote-snap\u{07}"
            vt += "\u{1B}[6;1H\u{1B}[3"
            switch FakeDaemon.encodeSnapshot(vt, columns: cols, rows: rows) {
            case .failure(let e): problem = "\(e)"; return
            case .success(let snap):
                let d = FakeDaemon(snapshot: snap)
                guard let p = openRemote(d, "rs-snap") else { problem = "no pane"; return }
                snapPane = p
                var bad: [String] = []
                let all = p.surface.readText(scrollback: true) ?? ""
                let active = p.surface.readText(scrollback: false) ?? ""
                for want in ["history line 1\n", "history line 2\n", "history line 200\n"] where !all.contains(want) {
                    bad.append("scrollback lacks \"\(esc(want))\" (starts \"\(esc(String(all.prefix(60))))\")")
                }
                let lines = active.components(separatedBy: "\n")
                if lines.first?.hasPrefix("HEADER") != true { bad.append("first row isn't HEADER") }
                if !lines.contains(String(repeating: "=", count: cols - 1) + "|") { bad.append("the full-width line didn't survive") }
                if !active.contains("body") { bad.append("no body") }
                // Post-cut output continues the CSI (`\e[3` + `1mRED` is SGR 31), then scrolls inside
                // the region only.
                d.feed("1mRED\u{1B}[0m" + String(repeating: "\r\n", count: rows))
                let after = p.surface.readText(scrollback: false)?.components(separatedBy: "\n") ?? []
                if after.first?.hasPrefix("HEADER") != true || !(after.last { !$0.isEmpty }?.hasPrefix("FOOTER") ?? false) {
                    bad.append("header/footer moved: the scroll region was lost")
                }
                if after.contains(where: { $0.contains("1mRED") }) { bad.append("the continuation leaked as text") }
                if !SelfTest.waitUntil(timeout: 2, { p.title.contains("restored title") }) { bad.append("title \"\(p.title)\"") }
                if !SelfTest.waitUntil(timeout: 2, { p.pwd == "/tmp/remote-snap" }) { bad.append("pwd \(p.pwd ?? "nil"), not a path") }
                // Taken at the pane's grid: no resize to any other size (#109's coalesced first resize).
                let grids = d.resizes.map { "\($0.columns)x\($0.rows)" }
                print("      snapshot \(snap.count) bytes at \(cols)x\(rows); resize_cb \(grids)")
                if !grids.allSatisfy({ $0 == "\(cols)x\(rows)" }) { bad.append("resized away from the snapshot's grid: \(grids)") }
                if let z = p.surface.surface.map(ghostty_surface_size), "\(z.columns)x\(z.rows)" != "\(cols)x\(rows)" {
                    bad.append("the pane is \(z.columns)x\(z.rows), not the snapshot's grid")
                }
                problem = problems(bad)
            }
        }

        // MARK: Exit (#111: the daemon draws the exit message, this side writes none)

        t.step("remote surface: io_exited marks the pane exited, writes nothing, and closes it", nil, {
            live ? problem : skipped()
        }) {
            guard live, let p = snapPane, let s = p.surface.surface else { return }
            _ = snapGrid
            let before = p.surface.readText(scrollback: false) ?? ""
            p.surface.remote?.exited(status: 0, runtimeMs: 60_000)
            let exited = SelfTest.waitUntil(timeout: 3) { p.surface.surface == nil || ghostty_surface_process_exited(s) }
            let closed = SelfTest.waitUntil(timeout: 5) { p.view.window == nil }
            var bad: [String] = []
            if !exited || !closed { bad.append("exited \(exited), closed \(closed)") }
            if let text = p.surface.readText(scrollback: false), text != before, text.contains("Process exited") {
                bad.append("this side drew the exit message")
            }
            problem = problems(bad)
        }

        t.step("remote surface: an abnormally short run stays open with no message of its own, and a key closes it", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            daemon.clearWritten()
            pane().surface.remote?.exited(status: 1, runtimeMs: 5)
            guard let s = s() else { return }
            var bad: [String] = []
            if !SelfTest.waitUntil(timeout: 3, { ghostty_surface_process_exited(s) }) { bad.append("not marked exited") }
            // Writes from before the exit (the focus report from the previous step's tab switch)
            // may still be on their way: let them land, then nothing more may go out.
            daemon.io.outbound.sync {}
            daemon.clearWritten()
            _ = SelfTest.waitUntil(timeout: 0.3) { pane().view.window == nil }  // must not close on its own
            if pane().view.window == nil { bad.append("closed on its own") }
            let text = screen()
            if text.contains("failed to launch") || text.contains("Process exited") { bad.append("this side drew an exit message") }
            key("q", kVK_ANSI_Q)
            if !SelfTest.waitUntil(timeout: 5, { pane().view.window == nil }) { bad.append("a key didn't close it") }
            daemon.io.outbound.sync {}
            if !daemon.written.isEmpty { bad.append("wrote \"\(esc(daemon.writtenText))\" after the exit") }
            problem = problems(bad)
        }

        t.step("remote surface: with the plan's wait_after_command, a finished pane stays until a key", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            let d = FakeDaemon()
            d.io.waitAfterCommand = true
            guard let p = openRemote(d, "rs-wait"), let s = p.surface.surface else { problem = "no pane"; return }
            d.feed("done\r\n")
            d.io.exited(status: 0, runtimeMs: 60_000)
            var bad: [String] = []
            if !SelfTest.waitUntil(timeout: 3, { ghostty_surface_process_exited(s) }) { bad.append("not marked exited") }
            _ = SelfTest.waitUntil(timeout: 0.3) { p.view.window == nil }
            if p.view.window == nil { bad.append("closed without waiting") }
            if screen("rs-wait").contains("Process exited") { bad.append("this side drew the exit message") }
            key("q", kVK_ANSI_Q, "rs-wait")
            if !SelfTest.waitUntil(timeout: 5, { p.view.window == nil }) { bad.append("a key didn't close it") }
            problem = problems(bad)
        }

        // MARK: Memory (#43): a closed remote pane frees its surface, view and RemoteSurfaceIO

        t.step("remote surface: closed remote panes free their surfaces and RemoteSurfaceIO", nil, {
            live ? problem : skipped()
        }) {
            guard live else { return }
            let baseline = LiveObjects.snapshot
            var ios: [WeakRef<RemoteSurfaceIO>] = []
            for _ in 0..<3 {
                autoreleasepool {
                    guard let deck = self.focusedDeck else { return }
                    let d = FakeDaemon()
                    ios.append(WeakRef(d.io))
                    let p = self.makePane(workingDirectory: nil, remote: d.io)
                    deck.tabs.insert(Tab(root: Node(p)), at: deck.activeIndex + 1)
                    deck.activeIndex += 1
                    self.finishChange(focus: p, change: .newTab)
                    d.feed("hello\r\n", wait: false)
                    self.remove(p)
                }
            }
            self.layoutNow()
            let now = LiveObjects.snapshot
            let moved = LiveObjects.Kind.allCases.filter { now[$0] != baseline[$0] }
                .map { "\($0.rawValue) \(baseline[$0] ?? 0)→\(now[$0] ?? 0)" }
            let alive = ios.filter { $0.value != nil }.count
            problem = moved.isEmpty && alive == 0 ? nil : "left behind: \(moved.joined(separator: ", ")); RemoteSurfaceIO alive \(alive)"
        }
    }
}
