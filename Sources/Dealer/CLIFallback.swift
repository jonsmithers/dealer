import DealerDaemonProtocol
import Foundation

/// `dealer` while Dealer is closed (#116): the app's control socket isn't answering, but the
/// pane's program runs on in dealer-daemon (#115). A few calls must not be lost then: those
/// Claude Code's hooks make (`notify`, `agent-session`) and a `dealer run` job's `job-done`. The
/// CLI hands them to the pane's daemon, which keeps them in memory (its journal) until the app
/// attaches the pane again and replays them (`AwayReplay`).
///
/// - Only these three, only from a daemon pane (`DEALER_DAEMON_SOCKET`, set in daemon panes' plans
///   by `PersistentPanes.newPane`, scrubbed from the app's own environment), only for the caller's
///   own pane (no `-t`), and never `agent-session`'s print form. Everything else fails as before.
/// - **It never starts a daemon** (a plain `DaemonConnection`, not `DaemonLauncher`), and never
///   sends input, spawns or attaches: `journal` is its only request.
/// - The CLI is the app's own binary, so the daemon's peer check sees the app's identity.
enum CLIFallback {
    static let commands = DaemonJournalEntry.commands

    /// The entry the daemon would keep for this call, or nil when the call has no fallback.
    static func entry(_ cmd: String, _ args: [String: Any]) -> DaemonJournalEntry? {
        guard commands.contains(cmd) else { return nil }
        // Another pane's target needs the app to resolve it; hooks never pass one.
        if let t = args["target"] as? String, !t.isEmpty { return nil }
        var e = DaemonJournalEntry(command: cmd)
        switch cmd {
        case "notify":
            e.state = args["state"] as? String ?? "unread"
            e.title = args["title"] as? String
            e.body = args["body"] as? String
            e.hold = args["hold"] as? Bool
            e.source = args["source"] as? String
        case "agent-session":
            guard let agent = args["agent"] as? String, let id = args["id"] as? String else { return nil }  // print form
            e.agent = agent
            e.session = id
            e.transcript = args["transcript"] as? String
            e.end = args["end"] as? Bool
        case "job-done":
            guard let status = args["status"] as? Int else { return nil }
            e.status = status
        default:
            return nil
        }
        return e.refusal() == nil ? e : nil
    }

    /// Sends the call to the pane's daemon. Returns the CLI's exit status when the daemon kept it,
    /// nil when there's no fallback for it or the daemon isn't there either (the caller then
    /// reports the original error, as before).
    static func send(_ cmd: String, _ args: [String: Any], env: [String: String]) -> Int32? {
        guard let entry = entry(cmd, args),
              let socket = env["DEALER_DAEMON_SOCKET"], !socket.isEmpty,
              let pane = env["DEALER_PANE_ID"].flatMap(DaemonPaneID.init), pane > 0 else { return nil }
        do {
            // Short: hooks have a 5 s budget, and a daemon that's there answers at once.
            let c = try DaemonConnection(socket: socket, client: "dealer", timeout: 2)
            defer { c.close() }
            try c.journal(pane, entry)
        } catch {
            return nil
        }
        // As the live reply would: job-done passes the job's own status on (#50).
        return cmd == "job-done" ? Int32(truncatingIfNeeded: (entry.status ?? 1) & 0xff) : 0
    }
}
