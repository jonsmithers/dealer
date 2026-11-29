import AppKit
import DealerDaemonProtocol
import GhosttyKit

// MARK: - Self-test section: lazy attach (#117)

/// Restored daemon panes attach only when first shown, against a real dealer-daemon on a temp
/// socket (as `persist:`): a window with a busy shell in a background tab and one in a hidden
/// workspace is torn down without killing and rebuilt from its snapshot. The shown pane attaches
/// in the first layout; the hidden ones stay placeholders with no ghostty surface, showing the
/// daemon's title, cwd and marks, until shown. Also: closing a placeholder kills its program
/// (with the close question), and a quit leaves placeholders running.
/// `DEALER_SELFTEST_ONLY='lazy attach:'` runs it alone (~15 s).
extension TerminalWindowController {
    func lazyAttachSelfTestSteps(_ t: SelfTestKit) {
        let pp = PersistentPanes.shared
        let dir = ((NSTemporaryDirectory() as NSString).appendingPathComponent("dealer-lazy-\(getpid())") as NSString).standardizingPath
        let marker = "lazy-marker-\(Int.random(in: 10000...99999))"
        var win: TerminalWindowController?
        var shown: Pane?, background: Pane?, hidden: Pane?
        var hiddenWS: Workspace?
        var sleepPID: Int32 = 0, bgSleepPID: Int32 = 0, loginPID: Int32 = 0
        var noSurfaces = false
        var snap: WindowSnapshot?
        var quitAsked = false
        var questionsBefore = 0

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
        /// The surface's own text, never waking a placeholder (`readText` would attach it).
        func screen(_ p: Pane?) -> String { p?.surface.surface == nil ? "" : p?.surface.readText(scrollback: true) ?? "" }
        func info(_ id: Int?) -> DaemonPaneInfo? {
            guard let id else { return nil }
            return (try? pp.daemonControl?.list())?.first { $0.id == UInt64(id) }
        }
        func alive(_ pid: Int32) -> Bool { pid > 0 && Darwin.kill(pid, 0) == 0 }
        func skipped() -> String? {
            print("      (skipped: ghostty couldn't create terminal surfaces here)")
            return nil
        }
        func isSleep(_ pid: Int32) -> Bool {
            pid > 0 && ProcessTree.command(of: pid)?.argv.first.map { ($0 as NSString).lastPathComponent == "sleep" } == true
        }
        func openWindow(_ snapshot: WindowSnapshot? = nil) -> TerminalWindowController {
            let wc = TerminalWindowController(snapshot: snapshot)
            AppDelegate.shared.openWindow(wc)
            wc.layoutNow()
            return wc
        }
        /// As a relaunch does: detach everything, close the window, rebuild it from its snapshot.
        func relaunch(detached: Bool = false) {
            if !detached {
                snap = win?.snapshot()
                pp.quitting = true
                pp.detachAll()
                win?.window?.close()
                win = nil
                pp.quitting = false
            }
            guard let snap else { return }
            pp.prepareRestore(SessionSnapshot(windows: [snap]))
            win = openWindow(snap)
            win?.adoptRecovered(pp.orphans())
            func find(_ old: Pane?) -> Pane? { win?.allPanes.first { $0.id == old?.id } }
            shown = find(shown)
            background = find(background)
            hidden = find(hidden)
            hiddenWS = win?.workspaces.first { $0.name == "lazy-hidden" }
        }

        t.step("lazy attach: three daemon panes: one shown, one in a background tab, one in a hidden workspace", nil, {
            guard let w = win, let a = shown, let b = background, let h = hidden else { return "setup failed" }
            guard a.surface.surface != nil, b.surface.surface != nil, h.surface.surface != nil else { noSurfaces = true; return skipped() }
            guard a.daemon != nil, b.daemon != nil, h.daemon != nil else { return "all three should be daemon panes (\(pp.problem ?? "no problem recorded"))" }
            for p in [a, b, h] where !p.surface.waitForShell(timeout: 20) { return "pane \(p.id)'s shell never answered" }
            // A blocked OSC 7501 record and a sleep on one command line, so the record outlives it.
            type(h, "cd '\(dir)' && echo \(marker)-$((2+3)) && printf '\\033]7501;state=blocked:kind=question:id=lazy\\033\\\\' && sleep 777\r")
            type(b, "sleep 778\r")
            let ok = SelfTest.waitUntil("both sleeps in the foreground", timeout: 10) {
                isSleep(h.surface.foregroundPID) && isSleep(b.surface.foregroundPID)
            }
            sleepPID = h.surface.foregroundPID
            bgSleepPID = b.surface.foregroundPID
            loginPID = info(h.id)?.pid ?? 0
            return all(ok, SelfTest.waitUntil("the daemon to see the cwd and record", timeout: 10) {
                           let i = info(h.id)
                           return i?.pwd.hasSuffix(dir) == true && i?.programStatus.contains { $0.state == "blocked" } == true
                       },
                       w.activeWorkspace !== hiddenWS ? nil : "the hidden workspace should not be shown",
                       loginPID > 0 ? nil : "no login pid")
        }) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            writeSettings("[sessions]\nkeep_panes_running = true\n")
            let w = openWindow()
            win = w
            shown = w.allPanes.first
            if let deck = w.focusedDeck {
                w.newTab(in: deck)
                background = w.focusedPane
                if let first = deck.tabs.first { w.select(tab: first, in: deck) }
            }
            hiddenWS = w.newWorkspace(name: "lazy-hidden", workingDirectory: dir, activate: false)
            hidden = hiddenWS?.panes.first
            w.layoutNow()
        }

        t.step("lazy attach: after a relaunch the shown pane attaches; hidden ones stay placeholders without a surface", nil, {
            guard !noSurfaces else { return skipped() }
            guard let a = shown, let b = background, let h = hidden else { return "a pane didn't come back" }
            func placeholder(_ p: Pane, _ what: String) -> String? {
                all(p.daemon?.state == .deferred ? nil : "\(what) should be deferred, is \(p.daemon.map { "\($0.state)" } ?? "local")",
                    p.surface.surface == nil && p.surface.isPlaceholder ? nil : "\(what) shouldn't have a ghostty surface",
                    info(p.id)?.attached == false ? nil : "the daemon shouldn't see \(what) attached")
            }
            return all(a.daemon?.state == .attached && a.surface.surface != nil ? nil : "the shown pane should be attached",
                       SelfTest.waitUntil("the daemon to see the shown pane attached", timeout: 5) { info(a.id)?.attached == true },
                       placeholder(b, "the background tab's pane"), placeholder(h, "the hidden workspace's pane"),
                       pp.deferredCount == 2 ? nil : "two sessions should be deferred, got \(pp.deferredCount)")
        }) { relaunch() }

        t.step("lazy attach: a placeholder shows the daemon's title, cwd and marks, and counts as busy", nil, {
            guard !noSurfaces, let h = hidden, let ws = hiddenWS, let i = info(h.id) else { return skipped() }
            let marked = SelfTest.waitUntil("the blocked record as the pane's mark", timeout: 5) {
                h.programStatus.summary?.state == .blocked && h.attention == .waiting
            }
            let row = Optional(ControlHandler.describe(h, ws: ws, byTTY: [:], focused: nil))
            return all(marked,
                       !i.title.isEmpty && h.shellTitle == Pane.terminalTitle(i.title) ? nil
                           : "the title should be the daemon's \"\(i.title)\", is \(h.shellTitle ?? "nil")",
                       h.pwd == i.pwd && h.pwd?.hasSuffix(dir) == true ? nil : "the cwd should be the daemon's \(i.pwd), is \(h.pwd ?? "nil")",
                       h.surface.needsConfirmQuit ? nil : "running sleep, the placeholder should be busy",
                       h.surface.foregroundPID == sleepPID ? nil : "its foreground should be sleep \(sleepPID), is \(h.surface.foregroundPID)",
                       row?["placeholder"] as? Bool == true && row?["tty"] as? String == i.process.tty ? nil
                           : "dealer list should describe it from the daemon: \(row?["placeholder"] ?? "-") \(row?["tty"] ?? "-")",
                       h.surface.surface == nil ? nil : "none of this should attach it")
        }) {}

        t.step("lazy attach: showing the hidden workspace attaches its pane: same PID, same screen", nil, {
            guard !noSurfaces, let h = hidden, let b = background else { return skipped() }
            return all(h.daemon?.state == .attached && h.surface.surface != nil && !h.surface.isPlaceholder ? nil
                           : "the pane should be attached now (\(h.daemon.map { "\($0.state)" } ?? "local"))",
                       SelfTest.waitUntil("the marker in the attached screen", timeout: 5) { screen(h).contains("\(marker)-5") },
                       SelfTest.waitUntil("sleep's pid pushed as the foreground", timeout: 5) { h.surface.foregroundPID == sleepPID },
                       info(h.id).map { $0.pid == loginPID && $0.attached ? nil : "daemon: pid \($0.pid), attached \($0.attached)" } ?? "pane gone",
                       h.surface.needsConfirmQuit ? nil : "it should still count as busy",
                       b.daemon?.state == .deferred ? nil : "the background tab should still be a placeholder")
        }) {
            if let w = win, let ws = hiddenWS { w.activate(ws) }
        }

        t.step("lazy attach: a quit with placeholders doesn't ask and leaves their programs running", nil, {
            guard !noSurfaces, let b = background else { return skipped() }
            return all(quitAsked ? "⌘Q shouldn't ask about daemon panes, placeholders included" : nil,
                       b.daemon?.state == .deferred ? nil : "the background tab should be a placeholder again",
                       alive(bgSleepPID) ? nil : "its sleep should still run",
                       info(b.id)?.attached == false ? nil : "the daemon should see it detached")
        }) {
            quitAsked = win.map { AppDelegate.quitAsks(for: $0.allPanes) } ?? true
            snap = win?.snapshot()
            pp.quitting = true
            pp.detachAll()
            win?.window?.close()
            win = nil
            pp.quitting = false
            // While "closed", a hook marks the first pane waiting (#116's journal). The view is on
            // the hidden workspace now, so that pane comes back out of view.
            var e = DaemonJournalEntry(command: "notify")
            e.state = "waiting"
            e.title = "lazy-journal"
            if let a = shown { try? pp.daemonControl?.journal(UInt64(a.id), e) }
            relaunch(detached: true)
        }

        t.step("lazy attach: a hidden pane with news from while Dealer was closed attaches at once (still hidden) for its mark", nil, {
            guard !noSurfaces, let a = shown, let b = background else { return skipped() }
            return all(SelfTest.waitUntil("the out-of-view pane to attach for its journal", timeout: 5) { a.daemon?.state == .attached },
                       SelfTest.waitUntil("its waiting mark", timeout: 5) { a.attention == .waiting },
                       a.view.isHiddenOrHasHiddenAncestor || a.view.window == nil ? nil : "it should still be out of view",
                       b.daemon?.state == .deferred ? nil : "a hidden pane without news stays a placeholder")
        }) {}

        t.step("lazy attach: closing a placeholder's tab asks (it's busy) and kills its program", nil, {
            guard !noSurfaces, let b = background else { return skipped() }
            return all(SelfTest.waitUntil("its sleep to end", timeout: 10) { !alive(bgSleepPID) },
                       SelfTest.waitUntil("the daemon to forget it", timeout: 5) { info(b.id) == nil },
                       b.daemon?.state == .finished ? nil : "the session should be finished",
                       b.surface.surface == nil ? nil : "closing shouldn't have attached it")
        }) {
            guard let w = win, let b = background,
                  let tab = w.allDecks.flatMap(\.tabs).first(where: { $0.root.node(for: b) != nil }) else { return }
            questionsBefore = Confirmation.autoAccepted.count
            w.close(tab: tab)
        }

        t.step("lazy attach: the close question was asked for the placeholder", nil, {
            guard !noSurfaces else { return skipped() }
            return Confirmation.autoAccepted.count == questionsBefore + 1 && Confirmation.autoAccepted.last == "Close this tab?" ? nil
                : "closing the busy placeholder's tab should have asked once: \(Confirmation.autoAccepted.suffix(2))"
        }) {}

        t.step("lazy attach: cleanup: closing the window kills the rest; the daemon stops", nil, {
            guard !noSurfaces else { return all(pp.stopForTest()) }
            return all(SelfTest.waitUntil("the hidden pane's sleep to end", timeout: 10) { !alive(sleepPID) },
                       pp.hasDaemonPanes ? "no daemon panes should be left" : nil,
                       pp.stopForTest())
        }) {
            win?.window?.close()
            win = nil
            writeSettings("")
            try? FileManager.default.removeItem(atPath: dir)
        }
    }
}
