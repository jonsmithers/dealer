import AppKit
import DealerDaemonProtocol
import GhosttyKit

/// What happened to a persistent pane while Dealer was closed (#116), shown when it attaches
/// again. The daemon hands it over in the attach reply (`DaemonAwayReport`, once), and
/// `DaemonPaneSession.bind` passes it here. Everything goes through the same controller methods
/// as the live path, in this order:
///
/// 1. The CLI's journal, in order (`CLIFallback`): Claude Code's `notify` and `agent-session`
///    calls and `dealer run`'s `job-done`, as `ControlHandler.handle` requests from the pane. A
///    succeeded job's pane closes at once (it's past `[jobs] linger`); a failed one stays failed.
/// 2. The bells (one *unread* mark) and OSC 9/777 notifications (each with its text), as
///    `GhosttyRuntime`'s RING_BELL and DESKTOP_NOTIFICATION do.
/// 3. For a new `Pane` only: the pane's current OSC 9;4 progress and OSC 7501 records, which a
///    surface made from a snapshot doesn't have.
///
/// **No macOS notification** for any of it (`active`): old events would arrive as a burst at
/// launch. The notification log still records each decision, with "away:" events.
enum AwayReplay {
    /// True while a replay runs (main thread): `AttentionNotifier.post` sends nothing.
    private(set) static var active = false

    /// Replays once the pane is in a window's model: restore builds the tree before the window,
    /// so it waits a little (up to 5 s) for that.
    static func replay(_ report: DaemonAwayReport, on pane: Pane, fresh: Bool, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.1)) { [weak pane] in
            guard let pane, pane.daemon?.state == .attached else { return }
            guard let wc = ControlHandler.locate(pane)?.wc else {
                if attempt < 50 { return replay(report, on: pane, fresh: fresh, attempt: attempt + 1) }
                return NotificationLog.decision(pane: pane, event: "away:replay", outcome: "ignored",
                                                reason: "the pane never reached a window; what happened while Dealer was closed is dropped")
            }
            run(report, on: pane, in: wc, fresh: fresh)
        }
    }

    private static func run(_ r: DaemonAwayReport, on pane: Pane, in wc: TerminalWindowController, fresh: Bool) {
        active = true
        defer { active = false }
        for e in r.journal {
            let req: [String: Any] = ["cmd": e.command, "args": arguments(e), "caller": pane.id]
            let resp = ControlHandler.handle(req)
            if resp["ok"] as? Bool != true {
                NSLog("Dealer: pane %d: a %@ from while Dealer was closed didn't apply: %@", pane.id, e.command,
                      resp["error"] as? String ?? "?")
            }
        }
        if r.bells > 0 {
            wc.setAttention(.unread, on: pane, raiseOnly: true, body: r.bells > 1 ? "\(r.bells) bells" : nil, event: "away:bell")
        }
        for n in r.notifications {
            wc.setAttention(.unread, on: pane, raiseOnly: true, title: n.title.isEmpty ? nil : n.title, body: n.body,
                            event: "away:osc-notification")
        }
        if fresh, let p = r.progress, !pane.programStatus.inUse {
            // As GHOSTTY_ACTION_PROGRESS_REPORT does (GhosttyRuntime).
            let on = p.state != "remove" && p.state != "error"
            let percent = p.state == "set" ? p.percent.map { min(max($0, 0), 100) } : nil
            let fg = pane.surface.surface.map { Int32(truncatingIfNeeded: ghostty_surface_foreground_pid($0)) } ?? 0
            if ProgressSource.note(pane, active: on, percent: percent, foreground: fg) { wc.refreshChrome() }
        }
        if fresh {
            for s in r.programStatus { ProgramStatus.receive(body(s), on: pane, source: "away:osc7501") }
        }
    }

    /// A journal entry as the request the CLI would have sent the app.
    static func arguments(_ e: DaemonJournalEntry) -> [String: Any] {
        var a: [String: Any] = [:]
        switch e.command {
        case "notify":
            a["state"] = e.state ?? "unread"
            if let v = e.title { a["title"] = v }
            if let v = e.body { a["body"] = v }
            if e.hold == true { a["hold"] = true }
            a["source"] = "away:" + (e.source.flatMap { $0.isEmpty ? nil : $0 } ?? "notify")
        case "agent-session":
            a["agent"] = e.agent ?? ""
            a["id"] = e.session ?? ""
            if let t = e.transcript { a["transcript"] = t }
            if e.end == true { a["end"] = true }
        case "job-done":
            a["status"] = e.status ?? 1
            a["late"] = true  // finished while Dealer was closed: past its linger
        default:
            break
        }
        return a
    }

    /// An OSC 7501 report body for a record the daemon decoded (`ProgramStatus.parse`'s format).
    static func body(_ s: DaemonProgramStatus) -> String {
        var pairs = ["state=\(s.state)"]
        if !s.id.isEmpty { pairs.append("id=\(s.id)") }
        if !s.kind.isEmpty { pairs.append("kind=\(s.kind)") }
        if let p = s.progress { pairs.append("progress=\(p)") }
        if !s.app.isEmpty { pairs.append("app=\(s.app)") }
        if !s.title.isEmpty { pairs.append("title=\(Data(s.title.utf8).base64EncodedString())") }
        if !s.message.isEmpty { pairs.append("msg=\(Data(s.message.utf8).base64EncodedString())") }
        return pairs.joined(separator: ":")
    }
}
