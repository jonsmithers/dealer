import AppKit
import DealerDaemonProtocol
import GhosttyKit

// MARK: - Self-test section: persistent panes (#115)

/// `[sessions] keep_panes_running` against a real dealer-daemon on a temp socket
/// (`PersistentPanes.paths` is `DaemonPaths.temporary()` in self-test mode, `--exit-with-client`):
/// real login shells through the app's own launch plans, a "relaunch" inside one process (tear the
/// windows down without killing, rebuild from the session snapshot), close semantics, the Recovered
/// workspace, a resync after an overflow, and the fallback when the daemon can't be started. The
/// section stops its daemon (our child) and turns the setting off again at the end.
/// `DEALER_SELFTEST_ONLY=persist:` runs it alone.
extension TerminalWindowController {
    func persistSelfTestSteps(_ t: SelfTestKit) {
        let pp = PersistentPanes.shared
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("dealer-persist-\(getpid())")
        let marker = "persist-marker-\(Int.random(in: 10000...99999))"
        var win: TerminalWindowController?
        var pane: Pane?
        var loginPID: Int32 = 0
        var sleepPID: Int32 = 0
        var snap: WindowSnapshot?
        var noSurfaces = false

        func all(_ problems: String?...) -> String? {
            let p = problems.compactMap { $0 }
            return p.isEmpty ? nil : p.joined(separator: "; ")
        }
        func writeSettings(_ body: String) {
            let url = Settings.fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? body.write(to: url, atomically: true, encoding: .utf8)
            Settings.reload()
        }
        func type(_ p: Pane?, _ s: String) { p?.surface.perform("text:" + ControlHandler.escapeForBinding(s)) }
        func screen(_ p: Pane?) -> String { p?.surface.readText(scrollback: true) ?? "" }
        func info(_ id: Int) -> DaemonPaneInfo? { (try? pp.daemonControl?.list())?.first { $0.id == UInt64(id) } }
        func fg(_ p: Pane?) -> Int32 {
            p?.surface.surface.map { Int32(truncatingIfNeeded: ghostty_surface_foreground_pid($0)) } ?? 0
        }
        func alive(_ pid: Int32) -> Bool { pid > 0 && Darwin.kill(pid, 0) == 0 }
        func skipped() -> String? {
            print("      (skipped: ghostty couldn't create terminal surfaces here)")
            return nil
        }
        /// A new window, opened as the app opens one (so `Pane.all` and the sweep see it).
        func openWindow(_ snapshot: WindowSnapshot? = nil) -> TerminalWindowController {
            let wc = TerminalWindowController(snapshot: snapshot)
            AppDelegate.shared.openWindow(wc)
            wc.layoutNow()
            return wc
        }

        t.step("persist: with the setting off, new panes are local and no daemon starts", nil, {
            guard let p = self.focusedPane else { return "no focused pane" }
            return all(Settings.keepPanesRunning ? "keep_panes_running should default to false" : nil,
                       p.daemon == nil && p.surface.remote == nil ? nil : "the new pane shouldn't be a daemon pane",
                       pp.daemonControl == nil && pp.spawnedPID == nil ? nil : "no daemon should have been started",
                       pp.savesOnChange ? "nothing to save on change without daemon panes" : nil)
        }) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            self.newTab(nil)
        }

        t.step("persist: with the setting on, a new window's pane runs a login shell in dealer-daemon", nil, {
            guard let p = pane else { return "no pane" }
            guard p.surface.surface != nil else { noSurfaces = true; return skipped() }
            guard p.daemon != nil, p.surface.remote != nil else { return "the pane should be a daemon pane (\(pp.problem ?? "no problem recorded"))" }
            guard p.surface.waitForShell(timeout: 20) else { return "the shell never answered: \(screen(p).suffix(200))" }
            type(p, "echo PANEID=$DEALER_PANE_ID-$((1+1))\r")
            return all(SelfTest.waitUntil("DEALER_PANE_ID on the screen", timeout: 10) { screen(p).contains("PANEID=\(p.id)-2") },
                       info(p.id).map { $0.attached && $0.pid > 0 ? nil : "the daemon should list it attached with a pid: \($0.pid)" }
                           ?? "the daemon doesn't list pane \(p.id)",
                       pp.spawnedPID != nil ? nil : "the app should have started its own daemon",
                       pp.savesOnChange ? nil : "daemon panes should save the session on change")
        }) {
            writeSettings("[sessions]\nkeep_panes_running = true\n")
            win = openWindow()
            pane = win?.allPanes.first
        }

        t.step("persist: shell integration works through the daemon (prompt marks, cwd, busy while running)", nil, {
            guard !noSurfaces, let p = pane else { return skipped() }
            let idle = !SelfTest.waitUntil(timeout: 5) { !p.surface.needsConfirmQuit }
            type(p, "cd '\(dir)' && echo \(marker)-$((2+3))\r")
            let cwd = SelfTest.waitUntil("the cwd report", timeout: 10) { p.pwd == dir || p.pwd == "/private" + dir }
            let shown = SelfTest.waitUntil("the marker", timeout: 10) { screen(p).contains("\(marker)-5") }
            type(p, "sleep 999\r")
            let running = SelfTest.waitUntil("sleep in the foreground", timeout: 10) {
                fg(p) > 0 && ProcessTree.command(of: fg(p))?.argv.first.map { ($0 as NSString).lastPathComponent == "sleep" } == true
            }
            sleepPID = fg(p)
            loginPID = info(p.id)?.pid ?? 0
            return all(idle ? "at its prompt the pane shouldn't need a confirmation (OSC 133 through the daemon)" : nil,
                       cwd.map { "\($0) (pwd \(p.pwd ?? "nil"))" }, shown, running,
                       p.surface.needsConfirmQuit ? nil : "running sleep, the pane should need a confirmation",
                       loginPID > 0 ? nil : "no login pid from the daemon")
        }) {}

        t.step("persist: ⌘Q's question ignores daemon panes", nil, {
            guard !noSurfaces, let p = pane else { return skipped() }
            return all(p.surface.needsConfirmQuit ? nil : "the daemon pane should be busy here",
                       AppDelegate.quitAsks(for: [p]) ? "a busy daemon pane must not make ⌘Q ask" : nil)
        }) {}

        t.step("persist: tearing down the window detaches: the daemon keeps the pane and its process", nil, {
            guard !noSurfaces, let p = pane else { return skipped() }
            return all(snap?.daemonPanes.map(\.id) == [UInt64(p.id)] ? nil : "the snapshot should name daemon pane \(p.id): \(snap?.daemonPanes ?? [])",
                       SelfTest.waitUntil("the daemon to see the detach", timeout: 5) { info(p.id)?.attached == false },
                       info(p.id)?.pid == loginPID ? nil : "the login process should still run",
                       alive(sleepPID) ? nil : "sleep \(sleepPID) should still run")
        }) {
            snap = win?.snapshot()
            pp.detachAll()
            win?.window?.close()
            win = nil
        }

        t.step("persist: rebuilding from the session snapshot reattaches: same id, PID and screen", nil, {
            guard !noSurfaces, let old = pane else { return skipped() }
            guard let p = win?.allPanes.first else { return "the rebuilt window has no pane" }
            pane = p
            return all(p.id == old.id ? nil : "the pane id should stay \(old.id), got \(p.id)",
                       p.daemon != nil ? nil : "the rebuilt pane should be reattached, not a fresh shell",
                       SelfTest.waitUntil("the marker in the restored screen", timeout: 5) { screen(p).contains("\(marker)-5") },
                       SelfTest.waitUntil("sleep's pid pushed as the foreground", timeout: 5) { fg(p) == sleepPID },
                       info(p.id).map { $0.pid == loginPID && $0.attached ? nil : "daemon: pid \($0.pid), attached \($0.attached)" } ?? "pane gone",
                       p.surface.needsConfirmQuit ? nil : "the restored pane should still count as busy")
        }) {
            guard let snap else { return }
            pp.prepareRestore(SessionSnapshot(windows: [snap]))
            win = openWindow(snap)
            win?.adoptRecovered(pp.orphans())  // as at launch; nothing is orphaned here
        }

        var second: Pane?
        t.step("persist: an overflow recreates the surface from a fresh snapshot", nil, {
            guard !noSurfaces, let p = second, let s = p.daemon else { return skipped() }
            guard p.surface.waitForShell(timeout: 20) else { return "the shell never answered" }
            let before = p.surface.surfaceGeneration
            s.slot.current?.pauseReading()
            type(p, "yes persist-overflow | head -c 6000000; echo persist-$((3*3))-after\r")
            // The daemon's text is the whole scrollback (MBs here), so it's read every 0.3 s only.
            var lastRead = Date.distantPast
            let daemonSaw = SelfTest.waitUntil("the daemon to run the command", timeout: 20) {
                guard Date().timeIntervalSince(lastRead) > 0.3 else { return false }
                lastRead = Date()
                return (try? pp.daemonControl?.text(UInt64(p.id)))?.contains("persist-9-after") == true
            }
            s.slot.current?.resumeReading()
            let resynced = SelfTest.waitUntil("the resync", timeout: 10) { s.resyncs == 1 }
            let shows = SelfTest.waitUntil("the output's end on the new surface", timeout: 10) { screen(p).contains("persist-9-after") }
            type(p, "echo persist-$((4*4))-typed\r")
            return all(daemonSaw, resynced, shows,
                       p.surface.surfaceGeneration == before + 1 ? nil : "the surface should be a new one",
                       SelfTest.waitUntil("typing after the resync", timeout: 10) { screen(p).contains("persist-16-typed") },
                       s.state == .attached ? nil : "the session should be attached again, is \(s.state)")
        }) {
            guard let w = win, let p = pane else { return }
            w.focus(p)
            w.split(p, side: .bottom)
            second = w.focusedPane
        }

        t.step("persist: mouse reports and composed text reach the program through the daemon", nil, {
            guard !noSurfaces, let p = second, let w = p.surface.window else { return skipped() }
            let v = p.surface
            let probe = #"perl -e '$|=1; print "\e[?1000h\e[?1006h"; system "stty raw -echo"; print "READY\n"; while ($b !~ /m/) { sysread(STDIN,$c,64) or last; $b .= $c } system "stty sane"; print "\e[?1000l\e[?1006l"; $b =~ s/\e/ESC/g; print "GOT[$b]\n"'"#
            type(p, " clear; " + probe + "\r")
            guard SelfTest.waitUntil(timeout: 10, { screen(p).contains("READY") }) else { return "the probe never started" }
            let captured = SelfTest.waitUntil(timeout: 5) { v.surface.map(ghostty_surface_mouse_captured) == true }
            // Preedit (IME composition) is local: nothing goes to the program until it's committed.
            v.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            v.unmarkText()
            let at = v.convert(CGPoint(x: 30, y: 30), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    if type == .leftMouseDown { v.mouseDown(with: e) } else { v.mouseUp(with: e) }
                }
            }
            let mouse = SelfTest.waitUntil("the SGR mouse report", timeout: 10) { screen(p).contains("GOT[ESC[<0;") }
            // Text a key produces that isn't ASCII (a dead key's or an input method's result) goes
            // out as UTF-8 through the key path.
            type(p, "echo ok-$((5*5)) ")
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: w.windowNumber, context: nil, characters: "é",
                                               charactersIgnoringModifiers: "é", isARepeat: false, keyCode: 14) else { continue }
                if type == .keyDown { v.keyDown(with: e) } else { v.keyUp(with: e) }
            }
            type(p, "\r")
            return all(captured ? nil : "the surface never turned mouse reporting on",
                       mouse.map { "\($0): \(screen(p).suffix(120))" },
                       screen(p).contains("にほ") ? "uncommitted preedit must not reach the program" : nil,
                       SelfTest.waitUntil("non-ASCII text round-tripping", timeout: 10) { screen(p).contains("ok-25 é") })
        }) {}

        t.step("persist: closing a tab kills its daemon pane and its process", nil, {
            guard !noSurfaces, let p = pane else { return skipped() }
            return all(win?.isClosed == false ? nil : "the window should still be open",
                       SelfTest.waitUntil("sleep to end", timeout: 10) { !alive(sleepPID) },
                       SelfTest.waitUntil("the daemon to forget the pane", timeout: 5) { info(p.id) == nil },
                       p.daemon?.state == .finished ? nil : "the session should be finished")
        }) {
            guard let w = win, let p = pane, let tab = w.allDecks.flatMap(\.tabs).first(where: { $0.root.node(for: p) != nil }) else { return }
            // Its other pane goes first, so the tab is just the busy one: the close question
            // (auto-accepted in self-test mode) still applies to it.
            if let other = second { w.remove(other) }
            // Another tab keeps the window open (closing its last tab would close it).
            if let deck = w.deck(of: tab) { w.newTab(in: deck) }
            w.close(tab: tab)
        }

        var orphan: Int = 0
        t.step("persist: a daemon pane no window names lands in a Recovered workspace", nil, {
            guard !noSurfaces, let w = win else { return skipped() }
            guard let ws = w.workspaces.first(where: { $0.name == "Recovered" }) else { return "no Recovered workspace" }
            guard let p = ws.panes.first else { return "Recovered is empty" }
            return all(ws.panes.count == 1 ? nil : "only the orphan should be recovered, got \(ws.panes.map(\.id))",
                       p.id == orphan ? nil : "the recovered pane should be \(orphan), got \(p.id)",
                       // Out of view, it's a placeholder (#117) until something needs its terminal:
                       // reading the screen attaches it.
                       p.daemon?.state == .deferred && p.surface.surface == nil ? nil : "it should wait unattached until shown",
                       SelfTest.waitUntil("its output", timeout: 10) { screen(p).contains("orphan-42") },
                       p.daemon?.state == .attached ? nil : "reading it should have attached it",
                       w.activeWorkspace !== ws ? nil : "the view should stay where it was")
        }) {
            guard let w = win, let c = pp.daemonControl, let id = try? c.allocateIDs(1).first,
                  let plan = LaunchPlan.forPane(id: Int(id), workingDirectory: dir, command: nil, input: " echo orphan-$((7*6))\r") else { return }
            orphan = Int(id)
            _ = try? c.spawn(id: id, plan: plan.daemonPlan, terminal: PersistentPanes.terminalConfig(size: DaemonGridSize(cols: 80, rows: 24)))
            pp.prepareRestore(SessionSnapshot(windows: w.snapshot().map { [$0] } ?? []))
            w.adoptRecovered(pp.orphans())
        }

        t.step("persist: with the setting off again, new panes are local and daemon panes stay", nil, {
            guard !noSurfaces, let w = win else { return skipped() }
            let recovered = w.workspaces.first { $0.name == "Recovered" }?.panes.first
            return all(w.focusedPane?.daemon == nil ? nil : "a new pane should be local with the setting off",
                       recovered?.daemon?.state == .attached ? nil : "the existing daemon pane should stay one")
        }) {
            writeSettings("")
            if let w = win, let deck = w.focusedDeck { w.newTab(in: deck) }
        }

        t.step("persist: closing a window kills its daemon panes; the daemon stops with the section", nil, {
            guard !noSurfaces else { return skipped() }
            return all(SelfTest.waitUntil("the recovered pane to go", timeout: 5) { info(orphan) == nil },
                       pp.hasDaemonPanes ? "no daemon panes should be left" : nil,
                       pp.stopForTest())
        }) {
            win?.window?.close()
            win = nil
        }

        t.step("persist: an unreachable daemon falls back to local panes, with a dismissible banner", nil, {
            guard let w = win, let p = w.allPanes.first else { return "no window" }
            w.layoutNow()
            let banner = w.persistBanner
            let shown = banner.map { !$0.isHidden && $0.message.contains("keep running") } ?? false
            banner?.dismiss()
            w.layoutNow()
            return all(p.daemon == nil && p.surface.remote == nil ? nil : "the pane should be local",
                       pp.problem != nil ? nil : "the failure should be recorded",
                       shown ? nil : "the banner should show: \(banner?.message ?? "none")",
                       banner?.isHidden == true ? nil : "Dismiss should hide it")
        }) {
            writeSettings("[sessions]\nkeep_panes_running = true\n")
            pp.executableOverride = dir + "/no-such-dealer-daemon"
            pp.resetProblemForTest()
            win = openWindow()
        }

        t.step("persist: cleanup", nil, {
            all(pp.problem == nil ? nil : "the problem should be reset",
                Settings.keepPanesRunning ? "the setting should be off again" : nil)
        }) {
            win?.window?.close()
            win = nil
            writeSettings("")
            _ = pp.stopForTest()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }
}
