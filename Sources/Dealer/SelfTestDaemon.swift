import AppKit
import DealerDaemonProtocol

// MARK: - Self-test section: dealer-daemon (#114)

/// A real `dealer-daemon` on a temp socket with `--exit-with-client`, driven through
/// DealerDaemonProtocol's client. The app never links vt, so snapshots are checked by piping them
/// through `dealer-daemon decode-snapshot`. Every daemon a step starts is reaped (or killed by
/// pid) before the section ends, and `--exit-with-client` takes its shells with it.
final class DaemonHarness {
    let paths = DaemonPaths.temporary(generation: DaemonHarness.generation)
    let pid: pid_t
    let control: DaemonConnection
    var exited = false

    /// The generation of the `dealer-daemon` next to the app (#118), which names its socket: its
    /// libghostty-vt version and this build's protocol.
    static let generation: DaemonGeneration = {
        let v = (try? GhosttyVersion.daemonVtVersion().get()) ?? ""
        return DaemonGeneration(protocolVersion: DaemonWire.protocolVersion, versionString: v)
    }()

    static var executable: String? {
        guard let exe = Bundle.main.executableURL else { return nil }
        let d = exe.deletingLastPathComponent().appendingPathComponent("dealer-daemon").path
        return FileManager.default.isExecutableFile(atPath: d) ? d : nil
    }

    /// Starts a daemon and connects. `extra`: more `serve` arguments. When the connection fails
    /// (a refusal, say), the daemon is killed by pid and reaped before the error is thrown.
    init(extra: [String] = []) throws {
        guard let exe = DaemonHarness.executable else { throw DaemonError("internal", "no dealer-daemon next to the app") }
        let paths = self.paths
        pid = try DaemonLauncher.spawn(executable: exe, paths: paths, exitWithClient: true,
                                       extraArguments: extra, logPath: paths.directory + ".log")
        var conn: DaemonConnection?
        var failure: Error = DaemonProtocolError.timedOut("connecting to the new daemon")
        _ = SelfTest.waitUntil(timeout: 10) {
            do { conn = try DaemonConnection(socket: paths.socket, client: "selftest"); return true } catch {
                failure = error
                if case DaemonProtocolError.rejected = error { return true }
                return false
            }
        }
        guard let conn else {
            kill(pid, SIGKILL)
            var st: Int32 = 0
            waitpid(pid, &st, 0)
            try? FileManager.default.removeItem(atPath: paths.directory)
            try? FileManager.default.removeItem(atPath: paths.directory + ".log")
            throw failure
        }
        control = conn
    }

    /// Reaps the daemon if it has exited (it's our child).
    func reapIfExited() -> Bool {
        if exited { return true }
        var st: Int32 = 0
        if waitpid(pid, &st, WNOHANG) == pid { exited = true }
        return exited
    }

    /// Closes the control connection (the daemon then exits with its panes) and waits for it;
    /// kills it by pid if it hangs. nil when it went by itself.
    func stop() -> String? {
        control.close()
        var problem: String?
        if !SelfTest.waitUntil(timeout: 8, { reapIfExited() }) {
            problem = "dealer-daemon \(pid) didn't exit with its client; killed it"
            kill(pid, SIGKILL)
            _ = SelfTest.waitUntil(timeout: 3) { reapIfExited() }
        }
        try? FileManager.default.removeItem(atPath: paths.directory)
        if SelfTest.env("SELFTEST_DAEMON_DEBUG") == nil { try? FileManager.default.removeItem(atPath: paths.directory + ".log") }
        return problem
    }

    /// The log's last lines, for a failure message (lifecycle only: no contents, no env).
    var logTail: String {
        let s = (try? String(contentsOfFile: paths.directory + ".log", encoding: .utf8)) ?? ""
        return s.split(separator: "\n").suffix(6).joined(separator: " | ")
    }

    /// The decoded grid and text of a GHOSTSNP snapshot.
    static func decode(_ snapshot: Data) -> (grid: String, text: String)? {
        guard let exe = executable else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["decode-snapshot"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        DispatchQueue.global().async {
            input.fileHandleForWriting.write(snapshot)
            try? input.fileHandleForWriting.close()
        }
        let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0, let nl = out.firstIndex(of: "\n") else { return nil }
        return (String(out[out.startIndex..<nl]).replacingOccurrences(of: "GHOSTSNP ", with: ""), String(out[out.index(after: nl)...]))
    }
}

/// What a pane stream delivered, collected off the main thread.
final class DaemonStreamLog: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var events: [DaemonPaneEvent] = []
    private var close: DaemonStreamClose?
    var output: String { lock.lock(); defer { lock.unlock() }; return String(decoding: bytes, as: UTF8.self) }
    var outputCount: Int { lock.lock(); defer { lock.unlock() }; return bytes.count }
    var allEvents: [DaemonPaneEvent] { lock.lock(); defer { lock.unlock() }; return events }
    var closed: DaemonStreamClose? { lock.lock(); defer { lock.unlock() }; return close }
    var handler: DaemonPaneStreamHandler {
        DaemonPaneStreamHandler(
            output: { [self] d in lock.lock(); bytes.append(d); lock.unlock() },
            event: { [self] e in lock.lock(); events.append(e); lock.unlock() },
            closed: { [self] c in lock.lock(); close = c; lock.unlock() })
    }
}

extension TerminalWindowController {
    func daemonSelfTestSteps(_ t: SelfTestKit) {
        var h: DaemonHarness?
        var startError: String?
        var pane: DaemonPaneID = 0
        var stream: DaemonPaneStream?
        var log = DaemonStreamLog()
        var trigger = ""
        let size = DaemonGridSize(cols: 80, rows: 24, widthPx: 640, heightPx: 480)

        func plan(_ argv: [String], wait: Bool = false, abnormalMs: UInt32 = 0) -> DaemonLaunchPlan {
            // A small, fixed environment: nothing of the user's.
            DaemonLaunchPlan(argv: argv, env: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=\(NSHomeDirectory())",
                                               "TERM=xterm-256color", "LANG=en_US.UTF-8", "PS1=daemon$ "],
                             cwd: NSTemporaryDirectory(), waitAfterCommand: wait, abnormalExitMs: abnormalMs)
        }
        func terminal(_ s: DaemonGridSize = size) -> DaemonTerminalConfig {
            DaemonTerminalConfig(size: s, modeDefaults: [DaemonModeDefault(mode: 2027, value: true)],
                                 theme: DaemonTheme(foreground: DaemonRGB(0xcc, 0xdd, 0xee), background: DaemonRGB(0x11, 0x22, 0x33), scheme: .dark),
                                 view: DaemonViewState(focused: true, visible: true),
                                 xtversion: "dealer-selftest 1.0")
        }
        func attach(_ id: DaemonPaneID, _ s: DaemonGridSize = size) throws -> (DaemonAttachment, DaemonPaneStream) {
            guard let h else { throw DaemonError("internal", "no daemon") }
            let conn = try DaemonConnection(socket: h.paths.socket, client: "selftest")
            let a = try conn.attach(pane: id, size: s, view: DaemonViewState(focused: true, visible: true))
            log = DaemonStreamLog()
            return (a, a.start(handler: log.handler))
        }
        func info(_ id: DaemonPaneID) -> DaemonPaneInfo? { (try? h?.control.list())?.first { $0.id == id } }
        func text(_ id: DaemonPaneID) -> String { (try? h?.control.text(id)) ?? "" }
        func waitText(_ id: DaemonPaneID, _ s: String, timeout: TimeInterval = 10) -> String? {
            SelfTest.waitUntil("the daemon's screen to show \"\(s)\"", timeout: timeout) { text(id).contains(s) }
        }
        func type(_ s: String) { stream?.send(input: Data(s.utf8)) }
        func touch(_ path: String) { FileManager.default.createFile(atPath: path, contents: Data()) }
        func failure(_ s: String?) -> String? { guard let s else { return nil }; return h.map { "\(s) [daemon log: \($0.logTail)]" } ?? s }

        t.step("daemon: a daemon starts on a temp socket, 0700/0600, and handshakes (protocol 1, a nonce, uid check)", nil, {
            if let startError { return startError }
            guard let h else { return "no daemon" }
            let w = h.control.welcome
            var st = stat()
            let dirMode = stat(h.paths.directory, &st) == 0 ? st.st_mode & 0o777 : 0
            let sockMode = stat(h.paths.socket, &st) == 0 ? st.st_mode & 0o777 : 0
            let status = try? h.control.status()
            return [w.protocolVersion == DaemonWire.protocolVersion ? nil : "protocol \(w.protocolVersion)",
                    w.nonce != 0 ? nil : "zero nonce",
                    w.daemonPID == h.pid ? nil : "welcome names pid \(w.daemonPID), spawned \(h.pid)",
                    dirMode == 0o700 ? nil : "directory mode \(String(dirMode, radix: 8))",
                    sockMode == 0o600 ? nil : "socket mode \(String(sockMode, radix: 8))",
                    // swift build signs ad-hoc, so the signature check must say it's off.
                    w.signatureCheck.hasPrefix("off: the daemon is ad-hoc signed") ? nil : "signature check: \(w.signatureCheck)",
                    status?.peerPID == getpid() ? nil : "the daemon read peer pid \(status?.peerPID ?? -1) from the audit token, we are \(getpid())",
                    status?.exitWithClient == true ? nil : "not --exit-with-client"].compactMap { $0 }.first
        }) {
            do { h = try DaemonHarness(extra: ["--max-behind", "262144"]) } catch { startError = "can't start dealer-daemon: \(error)" }
        }

        t.step("daemon: spawn, attach, and output arrives (input goes in on the same connection)", nil, {
            guard h != nil, pane != 0 else { return "no pane" }
            return failure(SelfTest.waitUntil("echoed output on the stream", timeout: 10) { log.output.contains("hello-42") })
        }) {
            guard let h else { return }
            do {
                pane = try h.control.allocateIDs(1)[0]
                try h.control.spawn(id: pane, plan: plan(["/bin/sh"]), terminal: terminal())
                let (_, s) = try attach(pane)
                stream = s
                type("echo hello-$((6*7))\r")
            } catch { print("  !! \(error)") }
        }

        t.step("daemon: detach, output keeps accumulating, and a reattach's snapshot shows it", nil, {
            guard h != nil, pane != 0 else { return "no pane" }
            let detached = SelfTest.waitUntil("the stream to close on detach") { log.closed == .detached }
            if let detached { return detached }
            touch(trigger)
            if let e = waitText(pane, "after-42") { return failure(e) }
            guard info(pane)?.attached == false else { return "the pane says it's still attached" }
            do {
                let (a, s) = try attach(pane)
                stream = s
                guard let decoded = DaemonHarness.decode(a.snapshot) else { return "the snapshot doesn't decode" }
                return [decoded.text.contains("after-42") ? nil : "the snapshot lacks the output made while detached",
                        decoded.text.contains("hello-42") ? nil : "the snapshot lost the earlier output",
                        decoded.grid == "80x24" ? nil : "snapshot grid \(decoded.grid)"].compactMap { $0 }.first
            } catch { return "reattach: \(error)" }
        }) {
            trigger = NSTemporaryDirectory() + "dealer-daemon-trigger-\(getpid())-\(Int.random(in: 0...99999))"
            type("while [ ! -e \(trigger) ]; do sleep 0.05; done; echo after-$((6*7))\r")
            _ = SelfTest.waitUntil(timeout: 5) { log.output.contains("sleep 0.05") }  // the shell has the line
            stream?.detach()
        }

        t.step("daemon: a second attach takes the pane over; the first is told it was replaced", nil, {
            guard let first = stream else { return "no stream" }
            let old = log
            do {
                let (_, s) = try attach(pane)
                stream = s
                _ = first
                return SelfTest.waitUntil("the first stream to get `replaced` and close") {
                    old.allEvents.contains(.replaced) && old.closed == .daemonClosed
                }
            } catch { return "second attach: \(error)" }
        }) {}

        t.step("daemon: resize while detached reaches the pty; a reattach at another size snapshots at it", nil, {
            guard let h, pane != 0 else { return "no pane" }
            do {
                try h.control.resize(pane, to: DaemonGridSize(cols: 100, rows: 30, widthPx: 800, heightPx: 600))
                if let e = SelfTest.waitUntil("list to report 100x30", { info(pane)?.size.cols == 100 && info(pane)?.size.rows == 30 }) { return e }
                let (a, s) = try attach(pane, DaemonGridSize(cols: 90, rows: 28, widthPx: 720, heightPx: 560))
                stream = s
                guard let decoded = DaemonHarness.decode(a.snapshot) else { return "the snapshot doesn't decode" }
                guard decoded.grid == "90x28" else { return "snapshot grid \(decoded.grid), expected the attach's 90x28" }
                type("stty size\r")
                return failure(SelfTest.waitUntil("stty size to say 28 90", timeout: 10) { log.output.contains("28 90") })
            } catch { return "\(error)" }
        }) {
            stream?.detach()
            _ = SelfTest.waitUntil(timeout: 5) { log.closed != nil }
        }

        /// Runs a perl one-off in the pane that sends `queries`, then DA1, and prints every byte
        /// that came back before DA1's `c` (replies come in order) between `MARK[` and `]END`.
        func query(_ mark: String, _ queries: String) {
            let perl = #"system "stty raw -echo"; $|=1; print "QUERIES\e[c"; my $s=""; while (sysread(STDIN, my $b, 1)) { $s .= $b; last if $b eq "c" && $s =~ /\e\[\?[0-9;]*c$/; } system "stty sane"; $s =~ s/\e/ESC/g; $s =~ s/\x07/BEL/g; print "\r\nMARK[$s]END\r\n";"#
                .replacingOccurrences(of: "QUERIES", with: queries).replacingOccurrences(of: "MARK", with: mark)
            type("clear; /usr/bin/perl -e '\(perl.replacingOccurrences(of: "'", with: "'\\''"))'\r")
        }
        func reply(_ mark: String) -> (String?, String) {
            if let e = waitText(pane, "\(mark)[ESC") { return (failure(e), "") }
            let screen = text(pane)
            guard let r = screen.range(of: "\(mark)[ESC", options: .backwards), let end = screen[r.upperBound...].range(of: "]END") else {
                return ("no reply line in \(screen.suffix(200))", "")
            }
            let reply = "ESC" + String(screen[r.upperBound..<end.lowerBound])
            if SelfTest.env("SELFTEST_DAEMON_DEBUG") != nil { print("  \(mark): \(reply)") }
            return (nil, reply)
        }

        t.step("daemon: queries get exactly one answer, from the daemon (CPR, DA1, DSR 996/998, OSC 10, XTVERSION, OSC 7501, XTGETTCAP, kitty, DECRQM, CSI 18 t, 1004); OSC 52 none", nil, {
            guard pane != 0 else { return "no pane" }
            let (e, reply) = reply("REPLY")
            if let e { return e }
            let cpr = reply.components(separatedBy: "R").count - 1
            let tn = Array("xterm-ghostty".utf8).map { String(format: "%02x", $0) }.joined()
            return [cpr == 1 ? nil : "\(cpr) CPR replies in \(reply)",
                    reply.contains("ESC[?997;1n") ? nil : "no dark color-scheme report",
                    reply.contains("ESC]10;rgb:cc") ? nil : "no OSC 10 answer from the pushed theme",
                    reply.contains("ESCP>|dealer-selftest 1.0") ? nil : "no XTVERSION from the terminal config",
                    reply.contains("ESC]7501;?:") ? nil : "no OSC 7501 support answer",
                    reply.contains("ESC[?999;1n") ? nil : "no \"visible\" visibility report",
                    reply.contains("ESC[I") ? nil : "enabling 1004 wasn't answered with focus-in",
                    reply.lowercased().contains("escp1+r544e=\(tn)") ? nil : "no XTGETTCAP TN answer",
                    reply.contains("ESC[?0u") ? nil : "no kitty keyboard answer",
                    reply.contains("ESC[?2027;1$y") ? nil : "DECRQM 2027 isn't set (mode defaults)",
                    reply.contains("ESC[8;24;80t") ? nil : "no CSI 18 t size report",
                    !reply.contains("]52;") ? nil : "the daemon answered OSC 52 while attached",
                    reply.hasSuffix("ESC[?62;22;52c") ? nil : "DA1 isn't last or isn't Ghostty's"].compactMap { $0 }.first
        }) {
            guard (try? attach(pane)).map({ stream = $0.1 }) != nil else { return }
            // The attached self-test client never answers anything, so whatever comes back is the
            // daemon's.
            query("REPLY", #"\e[6n\e]52;c;?\e\\\e[?996n\e]10;?\e\\\e[>q\e]7501;?\e\\\e[?998n\e[?1004h\eP+q544e\e\\\e[?u\e[?2027\$p\e[18t"#)
        }

        t.step("daemon: focus and visibility answers follow the app's pushed view state", nil, {
            let (e, reply) = reply("VIEW")
            if let e { return e }
            return [reply.contains("ESC[?999;2n") ? nil : "visibility should read \"not visible\": \(reply)",
                    reply.contains("ESC[O") ? nil : "re-enabling 1004 should answer focus-out: \(reply)"].compactMap { $0 }.first
        }) {
            stream?.setViewState(DaemonViewState(focused: false, visible: false))
            query("VIEW", #"\e[?998n\e[?1004l\e[?1004h\e[?1004l"#)
        }

        t.step("daemon: the child exits while detached; list and attach report its exit code", nil, {
            guard let h, pane != 0 else { return "no pane" }
            if let e = SelfTest.waitUntil("the detached stream to close", { log.closed == .detached }) { return e }
            touch(trigger + "-exit")
            if let e = SelfTest.waitUntil("list to report exit 7", timeout: 10, { info(pane)?.exit?.exitCode == 7 }) { return failure(e) }
            guard info(pane)?.pid == 0 else { return "an exited pane still names a pid" }
            do {
                _ = try attach(pane)
                return "attach to an exited pane (no wait-after-command) succeeded"
            } catch let e as DaemonError {
                guard e.code == "exited", e.exit?.exitCode == 7 else { return "attach failed with \(e)" }
            } catch { return "attach: \(error)" }
            try? h.control.kill(pane)
            return info(pane) == nil ? nil : "kill didn't forget the exit record"
        }) {
            type("while [ ! -e \(trigger)-exit ]; do sleep 0.05; done; exit 7\r")
            _ = SelfTest.waitUntil(timeout: 5) { log.output.contains("exit 7") }
            stream?.detach()
        }

        t.step("daemon: a client that stops reading is cut off past --max-behind (overflow), and a reattach resyncs", nil, {
            guard let h else { return "no daemon" }
            guard pane != 0 else { return "no pane" }
            // The pty is always drained: the command finishes although nobody reads the stream.
            if let e = waitText(pane, "flood-done-42", timeout: 20) { return failure(e) }
            if let e = SelfTest.waitUntil("the daemon to cut the slow client off", { info(pane)?.attached == false }) { return failure(e) }
            stream?.resumeReading()
            let old = log
            if let e = SelfTest.waitUntil("overflow, then the close", timeout: 10, { old.allEvents.contains(.overflow) && old.closed == .daemonClosed }) { return e }
            do {
                let (a, s) = try attach(pane)
                stream = s
                guard let decoded = DaemonHarness.decode(a.snapshot) else { return "the snapshot doesn't decode" }
                _ = h
                return decoded.text.contains("flood-done-42") ? nil : "the fresh snapshot lacks the end of the flood"
            } catch { return "reattach: \(error)" }
        }) {
            guard let h else { return }
            do {
                pane = try h.control.spawn(plan: plan(["/bin/sh"]), terminal: terminal())
                let (_, s) = try attach(pane)
                stream = s
                s.pauseReading()
                // ~3.4 MB of output against a 256 KiB limit.
                type("yes overflow-line-0123456789 | head -n 120000; echo flood-done-$((6*7))\r")
            } catch { print("  !! \(error)") }
        }

        t.step("daemon: exit screens are drawn daemon-side (failed-to-launch; wait-after-command's \"Process exited\")", nil, {
            guard let h else { return "no daemon" }
            do {
                let abnormal = try h.control.spawn(plan: plan(["/bin/sh", "-c", "exit 3"], abnormalMs: 60_000), terminal: terminal())
                let waiting = try h.control.spawn(plan: plan(["/bin/sh", "-c", "echo bye-$((6*7))"], wait: true), terminal: terminal())
                if let e = SelfTest.waitUntil("both to exit", timeout: 10, { info(abnormal)?.exit != nil && info(waiting)?.exit != nil }) { return e }
                let a = text(abnormal), w = text(waiting)
                let ae = info(abnormal)?.exit, we = info(waiting)?.exit
                defer { try? h.control.kill(abnormal); try? h.control.kill(waiting) }
                let (att, s) = try attach(waiting)
                stream = s
                let snap = DaemonHarness.decode(att.snapshot)?.text ?? ""
                let exitedEvent = SelfTest.waitUntil("the exited event after the snapshot") { log.allEvents.contains { if case .exited = $0 { return true }; return false } }
                return [a.contains("Ghostty failed to launch the requested command:") && a.contains("/bin/sh -c exit 3") && a.contains("Runtime:") ? nil : "no failed-to-launch screen: \(a.suffix(160))",
                        ae?.abnormal == true && ae?.exitCode == 3 ? nil : "abnormal exit record \(String(describing: ae))",
                        w.contains("bye-42") && w.contains("Process exited. Press any key to close the terminal.") ? nil : "no Process exited screen: \(w.suffix(160))",
                        we?.abnormal == false ? nil : "a normal exit counted abnormal",
                        snap.contains("Process exited.") ? nil : "the kept pane's snapshot lacks its exit screen",
                        exitedEvent].compactMap { $0 }.first
            } catch { return "\(error)" }
        }) {}

        t.step("daemon: a peer with another uid is refused (stubbed --require-peer-uid)", nil, {
            do {
                let other = try DaemonHarness(extra: ["--require-peer-uid", "\(getuid() + 1)", "--idle-exit", "2"])
                _ = other.stop()
                return "connected although the uid didn't match"
            } catch DaemonProtocolError.rejected(let r) {
                return r.reason == "peer" && r.message.contains("uid") ? nil : "rejected for \(r.reason): \(r.message)"
            } catch { return "unexpected: \(error)" }
        }) {}

        t.step("daemon: the signature check refuses a peer that misses the requirement and admits one that meets it", nil, {
            guard let id = (try? h?.control.status())?.peerIdentifier else { return "the daemon couldn't read our signing identifier" }
            do {
                let ok = try DaemonHarness(extra: ["--peer-requirement", "identifier \"\(id)\""])
                let stopped = ok.stop()
                if let stopped { return stopped }
                if ok.control.welcome.signatureCheck != "enforced (test requirement)" { return "signature check \(ok.control.welcome.signatureCheck)" }
            } catch { return "a peer meeting the requirement was refused: \(error)" }
            do {
                let no = try DaemonHarness(extra: ["--peer-requirement", "identifier \"dev.example.nobody\"", "--idle-exit", "2"])
                _ = no.stop()
                return "connected although the requirement fails"
            } catch DaemonProtocolError.rejected(let r) {
                return r.reason == "peer" && r.message.contains("signature requirement") ? nil : "rejected for \(r.reason): \(r.message)"
            } catch { return "unexpected: \(error)" }
        }) {}

        t.step("daemon: pane ids are durable across daemon restarts (only the counter is stored)", nil, {
            guard let exe = DaemonHarness.executable else { return "no daemon binary" }
            let paths = DaemonPaths.temporary(tag: "ids", generation: DaemonHarness.generation)
            defer { try? FileManager.default.removeItem(atPath: paths.directory) }
            func run() throws -> [DaemonPaneID] {
                var pid: pid_t = 0
                let c = try DaemonLauncher.connectOrSpawn(executable: exe, paths: paths, client: "selftest", exitWithClient: true, spawned: &pid)
                let ids = try c.allocateIDs(3)
                c.close()
                var st: Int32 = 0
                if !SelfTest.waitUntil(timeout: 8, { waitpid(pid, &st, WNOHANG) == pid }) { kill(pid, SIGKILL); waitpid(pid, &st, 0) }
                return ids
            }
            do {
                let a = try run(), b = try run()
                let stored = (try? String(contentsOfFile: paths.directory + "/pane-ids", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let files = (try? FileManager.default.contentsOfDirectory(atPath: paths.directory))?.sorted() ?? []
                return [a == [1, 2, 3] ? nil : "first run got \(a)",
                        b == [4, 5, 6] ? nil : "after a restart got \(b)",
                        stored == "6" ? nil : "pane-ids holds \(stored ?? "nothing")",
                        files == [paths.generation.fileStem + ".lock", "pane-ids", "pane-ids.lock"] ? nil : "the directory holds \(files)"].compactMap { $0 }.first
            } catch { return "\(error)" }
        }) {}

        t.step("daemon: a HELLO with another protocol version (or no magic) is refused", nil, {
            guard let h else { return "no daemon" }
            func hello(_ body: String) -> DaemonReject? {
                guard let fd = try? DaemonSocket.connect(path: h.paths.socket) else { return nil }
                defer { Darwin.close(fd) }
                DaemonSocket.setTimeouts(fd, 5)
                try? DaemonSocket.writeAll(fd, DaemonFrame(.hello, Data(body.utf8)).encoded())
                var d = DaemonFrameDecoder()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    if let f = try? d.next() { return f.kind == .reject ? try? f.decode(DaemonReject.self) : nil }
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return nil }
                    d.append(Data(buf[0..<n]))
                }
            }
            let v = hello(#"{"magic":"dealer-daemon","protocolVersion":99,"client":"selftest"}"#)
            let m = hello(#"{"magic":"something-else","protocolVersion":1,"client":"selftest"}"#)
            return [v?.reason == "protocol" && v?.supportedVersions == [DaemonWire.protocolVersion] ? nil : "version 99: \(String(describing: v))",
                    m?.reason == "magic" ? nil : "wrong magic: \(String(describing: m))"].compactMap { $0 }.first
        }) {}

        t.step("daemon: one daemon per directory (a second exits at once); without --exit-with-client an idle one exits by itself", nil, {
            guard let exe = DaemonHarness.executable else { return "no daemon binary" }
            let paths = DaemonPaths.temporary(tag: "idle", generation: DaemonHarness.generation)
            defer { try? FileManager.default.removeItem(atPath: paths.directory) }
            var first: pid_t = 0, st: Int32 = 0
            func reaped(_ pid: pid_t, _ timeout: TimeInterval) -> Bool {
                SelfTest.waitUntil(timeout: timeout) { waitpid(pid, &st, WNOHANG) == pid }
            }
            func cleanup(_ pids: [pid_t]) { for p in pids where p > 0 && waitpid(p, &st, WNOHANG) == 0 { kill(p, SIGKILL); waitpid(p, &st, 0) } }
            do {
                let c = try DaemonLauncher.connectOrSpawn(executable: exe, paths: paths, client: "selftest",
                                                          extraArguments: ["--idle-exit", "1"], spawned: &first)
                let second = try DaemonLauncher.spawn(executable: exe, paths: paths, extraArguments: ["--idle-exit", "1"])
                guard reaped(second, 5) else { cleanup([first, second]); return "a second daemon on the same directory kept running" }
                guard (st >> 8) & 0xff == 0, (try? c.status())?.daemonPID == first else { cleanup([first]); return "the first daemon should still answer" }
                c.close()
                guard reaped(first, 8) else { cleanup([first]); return "an idle daemon with no panes and no clients didn't exit" }
                return FileManager.default.fileExists(atPath: paths.socket) ? nil : "the socket should stay for a stale-socket cleanup on the next start"
            } catch { cleanup([first]); return "\(error)" }
        }) {}

        t.step("daemon: it exits with its last client and takes its shells along", nil, {
            guard let h else { return "no daemon" }
            let shells = ((try? h.control.list()) ?? []).map(\.pid).filter { $0 > 0 }
            if let p = h.stop() { return p }
            let alive = { shells.filter { kill($0, 0) == 0 } }
            return SelfTest.waitUntil("its shells \(shells) to be gone", timeout: 8) { alive().isEmpty }
        }) {
            stream?.detach()
            stream = nil
            for f in [trigger, trigger + "-exit"] where !trigger.isEmpty { try? FileManager.default.removeItem(atPath: f) }
        }
    }
}
