import AppKit
import DealerDaemonProtocol
import GhosttyKit

// MARK: - Self-test section: what happened while Dealer was closed (#116)

/// Two halves, each against a real dealer-daemon on a temp socket (`--exit-with-client`):
///
/// - The daemon alone (`DaemonHarness`, `/bin/sh` panes): the journal op keeps only the CLI's hook
///   and job calls, the attach reply hands over the journal, bells, OSC 9 text and progress once,
///   the real `dealer` binary falls back to the pane's daemon (and never starts one), and #115's
///   client bug: a stream freed right after `detach()`/`kill()` still reaches the daemon.
/// - The app (`[sessions] keep_panes_running`, as `persist:`): daemon panes "detached" in-process
///   (snapshot, `detachAll`, close the window), things happen while nobody is attached (hook
///   calls through the CLI, `dealer run` jobs finishing, a bell, OSC 9, progress), then the
///   window is rebuilt from the snapshot and the replay shows them.
///
/// `DEALER_SELFTEST_ONLY=away:` runs it alone.
extension TerminalWindowController {
    func awaySelfTestSteps(_ t: SelfTestKit) {
        let pp = PersistentPanes.shared
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("dealer-away-\(getpid())")
        let deadSocket = dir + "/no-dealer.sock"
        func all(_ problems: String?...) -> String? {
            let p = problems.compactMap { $0 }
            return p.isEmpty ? nil : p.joined(separator: "; ")
        }
        /// The real CLI binary, as a hook would run it while Dealer is closed: the app's socket
        /// isn't answering, and the pane's daemon is `daemonSocket`.
        func cli(_ args: [String], pane: UInt64, daemonSocket: String?) -> (status: Int32, err: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["DEALER_SOCKET"] = deadSocket
            env["DEALER_PANE_ID"] = "\(pane)"
            env["DEALER_DAEMON_SOCKET"] = daemonSocket
            env.removeValue(forKey: "DEALER_SELFTEST")
            p.environment = env
            let err = Pipe()
            p.standardOutput = FileHandle.nullDevice
            p.standardError = err
            do { try p.run() } catch { return (-1, "\(error)") }
            _ = SelfTest.waitUntil(timeout: 10) { !p.isRunning }
            if p.isRunning { p.terminate(); return (-1, "timed out") }
            return (p.terminationStatus, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        // MARK: The daemon alone

        var h: DaemonHarness?
        var startError: String?
        var shPane: DaemonPaneID = 0
        func plan(input: String = "") -> DaemonLaunchPlan {
            DaemonLaunchPlan(argv: ["/bin/sh"], env: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=\(NSHomeDirectory())",
                                                      "TERM=xterm-256color", "LANG=en_US.UTF-8", "PS1=away$ "],
                             cwd: NSTemporaryDirectory(), initialInput: Data(input.utf8))
        }
        let size = DaemonGridSize(cols: 80, rows: 24, widthPx: 640, heightPx: 480)
        func terminal() -> DaemonTerminalConfig { DaemonTerminalConfig(size: size, xtversion: "dealer-selftest 1.0") }
        func info(_ id: DaemonPaneID) -> DaemonPaneInfo? { (try? h?.control.list())?.first { $0.id == id } }
        func attach(_ id: DaemonPaneID) throws -> DaemonAttachment {
            guard let h else { throw DaemonError("internal", "no daemon") }
            return try DaemonConnection(socket: h.paths.socket, client: "selftest").attach(pane: id, size: size)
        }
        func refused(_ e: DaemonJournalEntry, _ pane: DaemonPaneID, code: String) -> String? {
            do {
                try h?.control.journal(pane, e)
                return "the daemon kept a \(e.command) it should refuse"
            } catch let err as DaemonError {
                return err.code == code ? nil : "\(e.command): expected \(code), got \(err)"
            } catch { return "\(e.command): \(error)" }
        }

        t.step("away: the daemon records a bell, OSC 9 text and progress while detached, and hands them to the next attach once", nil, {
            if let startError { return startError }
            guard h != nil, shPane != 0 else { return "no pane" }
            if let e = SelfTest.waitUntil("the daemon to see them", timeout: 10, { info(shPane)?.progress?.percent == 42 && (info(shPane)?.pending ?? 0) >= 2 }) {
                return "\(e): \(String(describing: info(shPane)))"
            }
            do {
                let first = try attach(shPane).away
                let second = try attach(shPane).away  // takes over the first: nothing new since
                let a = first ?? DaemonAwayReport()
                return all(a.bells == 1 ? nil : "expected one bell, got \(a.bells)",
                           a.notifications.map(\.body) == ["away-osc-9"] ? nil : "notifications: \(a.notifications)",
                           a.progress == DaemonProgress(state: "set", percent: 42) ? nil : "progress: \(String(describing: a.progress))",
                           second?.bells == 0 && second?.notifications.isEmpty == true && second?.journal.isEmpty == true
                               ? nil : "the second attach should get only the current state: \(String(describing: second))",
                           second?.progress?.percent == 42 ? nil : "the current progress goes with every attach")
            } catch { return "attach: \(error)" }
        }) {
            do {
                h = try DaemonHarness()
                guard let h else { return }
                shPane = try h.control.allocateIDs(1)[0]
                try h.control.spawn(id: shPane, plan: plan(input: "printf '\\007\\033]9;away-osc-9\\007\\033]9;4;1;42\\007'\n"),
                                    terminal: terminal())
            } catch { startError = "can't start dealer-daemon: \(error)" }
        }

        t.step("away: the journal keeps the hook and job calls only, for live panes, until the next attach", nil, {
            guard let h, shPane != 0 else { return "no pane" }
            var notify = DaemonJournalEntry(command: "notify")
            notify.state = "waiting"
            notify.body = "Permission: Bash"
            var session = DaemonJournalEntry(command: "agent-session")
            session.agent = "claude"
            session.session = "3f2a9c1e-away"
            var job = DaemonJournalEntry(command: "job-done")
            job.status = 0
            var printForm = DaemonJournalEntry(command: "agent-session")
            printForm.agent = "claude"
            var badState = DaemonJournalEntry(command: "notify")
            badState.state = "urgent"
            do {
                for e in [notify, session, job] { try h.control.journal(shPane, e) }
            } catch { return "journal: \(error)" }
            let kept = info(shPane)?.pending
            let refusals = all(refused(DaemonJournalEntry(command: "send-text"), shPane, code: "bad_request"),
                               refused(DaemonJournalEntry(command: "spawn"), shPane, code: "bad_request"),
                               refused(printForm, shPane, code: "bad_request"),
                               refused(badState, shPane, code: "bad_request"),
                               refused(DaemonJournalEntry(command: "job-done"), shPane, code: "bad_request"),
                               refused(notify, 999_999, code: "no_such_pane"))
            let away = try? attach(shPane).away
            return all(kept == 3 ? nil : "the daemon should hold 3 entries, says \(kept ?? -1)", refusals,
                       away?.journal.map(\.command) == ["notify", "agent-session", "job-done"] ? nil
                           : "the attach should replay them in order: \(away?.journal.map(\.command) ?? [])",
                       away?.journal.first?.body == "Permission: Bash" && away?.journal.first?.atMs != nil ? nil : "entries keep their fields and a time",
                       info(shPane)?.pending == 0 ? nil : "handed over once")
        }) {}

        t.step("away: the dealer CLI falls back to the pane's daemon for those calls only, and never starts one", nil, {
            guard let h, shPane != 0 else { return "no pane" }
            let sock = h.paths.socket
            let notify = cli(["notify", "--state", "done", "--title", "Claude Code", "--body", "Finished",
                              "--internal-log-source", "claude:stop"], pane: shPane, daemonSocket: sock)
            let session = cli(["agent-session", "claude", "5e1b-away", "--transcript", dir + "/t.jsonl"], pane: shPane, daemonSocket: sock)
            let job = cli(["job-done", "7"], pane: shPane, daemonSocket: sock)
            let pendingAfterKept = info(shPane)?.pending
            let other = cli(["send-text", "--enter", "rm -rf /tmp/x"], pane: shPane, daemonSocket: sock)
            let printForm = cli(["agent-session"], pane: shPane, daemonSocket: sock)
            let targeted = cli(["notify", "-t", "pane:1", "--state", "done"], pane: shPane, daemonSocket: sock)
            let noVar = cli(["notify", "--state", "done"], pane: shPane, daemonSocket: nil)
            // No daemon there: the CLI must not start one (nor make its directory).
            let nowhere = dir + "/no-daemon-here"
            let none = cli(["notify", "--state", "done"], pane: shPane, daemonSocket: nowhere + "/daemon.sock")
            let away = try? attach(shPane).away
            return all(notify.status == 0 ? nil : "notify: exit \(notify.status) \(notify.err)",
                       session.status == 0 ? nil : "agent-session: exit \(session.status) \(session.err)",
                       job.status == 7 ? nil : "job-done passes the job's status on: exit \(job.status) \(job.err)",
                       pendingAfterKept == 3 ? nil : "the daemon should hold 3, says \(pendingAfterKept ?? -1)",
                       other.status == 3 && other.err.contains("dealer:") ? nil : "send-text should fail as today: exit \(other.status) \(other.err)",
                       printForm.status == 3 ? nil : "agent-session's print form has no fallback: exit \(printForm.status)",
                       targeted.status == 3 ? nil : "a -t target has no fallback: exit \(targeted.status)",
                       noVar.status == 3 ? nil : "outside a daemon pane there's no fallback: exit \(noVar.status)",
                       none.status == 3 ? nil : "with no daemon the CLI fails as today: exit \(none.status) \(none.err)",
                       FileManager.default.fileExists(atPath: nowhere) ? "the CLI created \(nowhere)" : nil,
                       away?.journal.map(\.command) == ["notify", "agent-session", "job-done"] ? nil
                           : "the daemon should have kept just the three: \(away?.journal.map(\.command) ?? [])",
                       away?.journal.first?.source == "claude:stop" && away?.journal.last?.status == 7 ? nil : "fields: \(away?.journal ?? [])",
                       away?.journal.dropFirst().first?.transcript == dir + "/t.jsonl" ? nil : "the transcript path should be kept")
        }) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        t.step("away: a stream freed right after detach() or kill() still reaches the daemon (#115's client bug)", nil, {
            guard let h, shPane != 0 else { return "no pane" }
            do {
                // Input, then detach, then the last reference goes: all of it must still go out.
                do {
                    let s = try attach(shPane).start(handler: DaemonPaneStreamHandler(output: { _ in }))
                    s.send(input: Data("echo freed-$((6*7))-sent\n".utf8))
                    s.detach()
                }
                if let e = SelfTest.waitUntil("the input sent before the stream was freed", timeout: 10, {
                    ((try? h.control.text(shPane)) ?? "").contains("freed-42-sent")
                }) { return e }
                guard SelfTest.waitUntil(timeout: 5, { info(shPane)?.attached == false }) else { return "still attached after detach" }
                do {
                    let s = try attach(shPane).start(handler: DaemonPaneStreamHandler(output: { _ in }))
                    s.kill()
                }
                return SelfTest.waitUntil("the daemon to kill the pane", timeout: 10) { info(shPane) == nil }
            } catch { return "\(error)" }
        }) {}

        t.step("away: the daemon half stops", nil, { h?.stop() }) {}

        // MARK: The app

        var win: TerminalWindowController?
        var noSurfaces = false
        var snap: WindowSnapshot?
        var hook: Pane?, bell: Pane?, good: Pane?, bad: Pane?
        let sessionID = "8c2d41f0-away-\(Int.random(in: 1000...9999))"
        func writeSettings(_ body: String) {
            let url = Settings.fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? body.write(to: url, atomically: true, encoding: .utf8)
            Settings.reload()
        }
        func type(_ p: Pane?, _ s: String) { p?.surface.perform("text:" + ControlHandler.escapeForBinding(s)) }
        func pinfo(_ p: Pane?) -> DaemonPaneInfo? { p.flatMap { p in (try? pp.daemonControl?.list())?.first { $0.id == UInt64(p.id) } } }
        func skipped() -> String? {
            print("      (skipped: ghostty couldn't create terminal surfaces here)")
            return nil
        }
        func job(_ command: String, from p: Pane) -> Pane? {
            let r = ControlHandler.handle(["cmd": "run", "caller": p.id,
                                           "args": ["command": command, "route": false, "placement": "tab", "cwd": dir]])
            return ((r["result"] as? [String: Any])?["pane"] as? Int).flatMap { ControlHandler.pane(id: $0) }
        }
        func inWindow(_ p: Pane?) -> Pane? { p.flatMap { old in win?.allPanes.first { $0.id == old.id } } }

        t.step("away: daemon panes with work in flight (a hook pane, a bell pane, two dealer run jobs)", nil, {
            guard let w = win, let a = hook, let b = bell else { return "no window" }
            guard a.surface.surface != nil else { noSurfaces = true; return skipped() }
            guard a.daemon != nil, b.daemon != nil else { return "the panes should be daemon panes (\(pp.problem ?? "no problem recorded"))" }
            for p in [a, b] where !p.surface.waitForShell(timeout: 20) { return "pane \(p.id)'s shell never answered" }
            // The jobs' own shells report through the CLI; their DEALER_SOCKET is pointed nowhere
            // first, as if Dealer had quit, so job-done takes the fallback.
            good = job("export DEALER_SOCKET='\(deadSocket)'; sleep 3; true", from: a)
            bad = job("export DEALER_SOCKET='\(deadSocket)'; sleep 3; false", from: a)
            // Typed through the surfaces' termio threads: wait until the daemons have the lines.
            let typed = SelfTest.waitUntil("the jobs' commands to reach their daemons", timeout: 10) {
                [good, bad].allSatisfy { p in ((try? pp.daemonControl?.text(UInt64(p?.id ?? 0))) ?? "").contains("job-done") }
            }
            return all(typed, good?.daemon != nil && bad?.daemon != nil ? nil : "the job panes should be daemon panes",
                       w.allPanes.count == 4 ? nil : "expected 4 panes, got \(w.allPanes.count)")
        }) {
            writeSettings("[sessions]\nkeep_panes_running = true\n[notifications]\nlog = true\n")
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: NotificationLog.path)
            let wc = TerminalWindowController(snapshot: nil)
            AppDelegate.shared.openWindow(wc)
            wc.layoutNow()
            win = wc
            hook = wc.allPanes.first
            if let a = hook {
                wc.split(a, side: .bottom)
                bell = wc.focusedPane
            }
        }

        t.step("away: detached, the jobs finish and the bell pane rings, reports progress and sends OSC 9", nil, {
            guard !noSurfaces else { return skipped() }
            return all(SelfTest.waitUntil("both jobs' job-done in their daemons' journals", timeout: 20) {
                           pinfo(good)?.pending == 1 && pinfo(bad)?.pending == 1 },
                       SelfTest.waitUntil("the bell pane's bell, notification and progress", timeout: 15) {
                           (pinfo(bell)?.pending ?? 0) >= 2 && pinfo(bell)?.progress?.percent == 42 }.map {
                           "\($0) (pending \(pinfo(bell)?.pending ?? -1), progress \(String(describing: pinfo(bell)?.progress)), screen: \(((try? pp.daemonControl?.text(UInt64(bell?.id ?? 0))) ?? "").suffix(300)))" },
                       [hook, bell, good, bad].allSatisfy { pinfo($0)?.attached == false } ? nil : "every pane should be detached")
        }) {
            guard !noSurfaces else { return }
            type(bell, " sleep 2; printf '\\a\\e]9;away-osc-text\\a\\e]9;4;1;42\\a'\r")
            // Typing reaches the daemon through the surface's termio thread: wait until it's there,
            // since the detach below drops whatever hasn't reached the stream yet.
            _ = SelfTest.waitUntil(timeout: 5) {
                ((try? pp.daemonControl?.text(UInt64(bell?.id ?? 0))) ?? "").contains("away-osc-text")
            }
            snap = win?.snapshot()
            // What a relaunch loses: this process's job records (session.json keeps them).
            [good, bad].compactMap { $0 }.forEach { ControlJobs.forgetForTest($0.id) }
            pp.detachAll()
            win?.window?.close()
            win = nil
        }

        t.step("away: hook calls through the CLI while detached go to the pane's daemon", nil, {
            guard !noSurfaces, let a = hook else { return skipped() }
            let id = UInt64(a.id)
            let sock = pp.paths.socket
            let s = cli(["agent-session", "claude", sessionID, "--transcript", dir + "/away.jsonl"], pane: id, daemonSocket: sock)
            let n = cli(["notify", "--state", "waiting", "--title", "Claude Code", "--body", "Permission: Bash",
                         "--internal-log-source", "claude:permission"], pane: id, daemonSocket: sock)
            let other = cli(["rename", "nope"], pane: id, daemonSocket: sock)
            return all(s.status == 0 ? nil : "agent-session: exit \(s.status) \(s.err)",
                       n.status == 0 ? nil : "notify: exit \(n.status) \(n.err)",
                       other.status == 3 ? nil : "rename has no fallback: exit \(other.status)",
                       pinfo(a)?.pending == 2 ? nil : "the hook pane's daemon should hold 2, says \(pinfo(a)?.pending ?? -1)")
        }) {}

        t.step("away: reattaching replays it: session, marks, OSC 9 text, progress; the good job closes, the failed one stays failed", nil, {
            guard !noSurfaces else { return skipped() }
            guard let a = inWindow(hook), let b = inWindow(bell), let d = inWindow(bad) else { return "the rebuilt window lacks a pane" }
            func logText() -> String { NotificationLog.flush(); return (try? String(contentsOfFile: NotificationLog.path, encoding: .utf8)) ?? "" }
            return all(SelfTest.waitUntil("the hook pane's session", timeout: 5) { a.agentSession?.id == sessionID },
                       a.agentSession?.transcript == dir + "/away.jsonl" ? nil : "the transcript should come with it",
                       SelfTest.waitUntil("the hook pane waiting", timeout: 5) { a.attention == .waiting },
                       SelfTest.waitUntil("the bell pane unread", timeout: 5) { b.attention == .unread },
                       b.isReportingProgress && b.progressPercent == 42 ? nil
                           : "the bell pane should show progress 42 (\(b.isReportingProgress), \(b.progressPercent.map(String.init) ?? "nil"))",
                       SelfTest.waitUntil("the succeeded job's pane to close", timeout: 5) { inWindow(good) == nil },
                       SelfTest.waitUntil("the failed job marked failed", timeout: 5) { d.attention == .failed },
                       d.customTitle?.hasPrefix("FAILED (1)") == true ? nil : "the failed job's title: \(d.customTitle ?? "nil")",
                       logText().contains("away-osc-text") ? nil : "the OSC 9 text should reach the notification log",
                       logText().contains("while Dealer was closed") ? nil : "no macOS notification for old events, and the log says so",
                       [a, b, d].allSatisfy { pinfo($0)?.pending == 0 } ? nil : "everything should have been handed over")
        }) {
            guard !noSurfaces, let snap else { return }
            pp.prepareRestore(SessionSnapshot(windows: [snap]))
            let wc = TerminalWindowController(snapshot: snap)
            AppDelegate.shared.openWindow(wc)
            wc.layoutNow()
            win = wc
        }

        t.step("away: cleanup", nil, {
            all(pp.hasDaemonPanes ? "no daemon panes should be left" : nil,
                Settings.keepPanesRunning ? "the setting should be off again" : nil)
        }) {
            win?.window?.close()
            win = nil
            _ = pp.stopForTest()
            writeSettings("")
            try? FileManager.default.removeItem(atPath: dir)
        }
    }
}
