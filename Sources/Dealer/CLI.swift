import Foundation

/// `dealer <command>`: a client for the control socket. It runs instead of the app when the binary
/// is invoked as `dealer` (the bundle's bin/dealer symlink) or with a known subcommand
/// (`Dealer list`). See docs/cli.md.
enum CLI {
    static let commands: Set<String> = [
        "identify", "list", "ls", "find", "create", "new", "send-text", "send", "read", "focus", "resize",
        "move", "rename", "color", "notify", "status", "close", "run", "job-done", "agent-session", "diagnose", "events", "daemon", "help", "--help", "-h",
    ]

    /// True when this process should act as the CLI rather than launch the app.
    static func shouldRun(_ argv: [String]) -> Bool {
        let invokedAs = (argv.first.map { ($0 as NSString).lastPathComponent } ?? "")
        if invokedAs == "dealer" { return true }
        return argv.count > 1 && commands.contains(argv[1])
    }

    static let usage = """
    usage: dealer <command> [options]

    Targets (-t/--target): pane:N (or just N), tab:N, deck:N, workspace:N, window:N, focused,
    or left/right/up/down (the pane beside the default target, as ⌘⌥-arrow would pick it).
    Default target: $DEALER_PANE_ID (the pane you're running in), else the focused pane.

      identify [--caller | --focused] [--json]   the calling and the focused pane
      list [--json]                              window > workspace > deck > tab > pane tree
      find [--process RE] [--title RE] [--cwd DIR] [--after ID | --next]
                                                 matching pane IDs in tree order
      create [pane|tab|deck|workspace] [-t T] [--side left|right|up|down] [--size 12|30%|0.3]
             [--cwd DIR] [--command CMD] [--title T] [--name WS] [--no-focus] [--json]
                                                 prints the new pane's ID
      send-text [-t T] [--key K]... [--enter] [--paste] [--stdin] [--if-idle] [TEXT...]
                                                 type text/keys (enter, tab, esc, ctrl+c, up, f5, ...);
                                                 --if-idle: fail unless the pane is at its shell prompt
      read [TARGET] [--scrollback] [--lines N] [--wait RE] [--timeout S]
                                                 print a pane's screen (--scrollback: and its history);
                                                 --wait: until RE matches it (exit 1 after S s, def. 10)
      focus [TARGET]                             focus a pane/tab/deck/workspace/window
      resize [-t T] [--axis width|height] (--to 0.3|30% | --by +5|-3|+10%)
      move [-t T] --edge left|right|up|down      make the pane a full-length strip along that edge
                                                 of its tab
      rename [-t T] [--tab | --workspace] [TITLE]  empty title follows the terminal again
      color [-t T] [--tab | --workspace] COLOR|none  swatch name or number, or #rrggbb
      notify [-t T] [--state unread|done|waiting|failed|none] [--hold] [--title T] [--body B]
                                                 --hold: mark it even while you look at it, until
                                                 you leave the pane and come back
      status [-t T] idle|working|done|blocked|error|clear [--id ID] [--kind permission|question|auth]
             [--progress N] [--app NAME] [--title T] [--msg M]
                                                 set a program status record, as OSC 7501 would
      close [-t T]
      run [-t T | --here] [--split | --tab] [--size 12|30%] [--keep] [--quiet] [--focus] [--title T] [--cwd DIR] CMD...
                                                 run CMD in a job pane (focus stays) in the workspace
                                                 that best fits $PWD (one arg: a shell string; several:
                                                 each word quoted);
                                                 success closes it and marks you done, failure keeps
                                                 it open, marked failed. Prints the job's pane ID.
                                                 --keep: stay open on success too (titled DONE,
                                                 the job pane marked done)
                                                 --quiet: no done mark or notification on success
                                                 --here: run next to this pane instead of routing
      agent-session [-t T] [AGENT ID [--transcript PATH] | --end AGENT ID]
                                                 the coding-agent session a pane runs, resumed when
                                                 Dealer restores it (set by the Claude Code plugin);
                                                 no arguments prints it
      events [--no-snapshot]                     stream changes as JSON lines until Dealer quits (exit 3):
                                                 a snapshot (the list tree) first, then pane-created,
                                                 pane-changed, pane-closed, pane-moved, workspace-*,
                                                 focus-changed and attention events
      diagnose [--leaks]                         write a memory diagnostics report (safe to attach to
                                                 an issue) and print its path; --leaks also runs
                                                 `leaks` (slow, pauses Dealer)
      daemon status|list [--json]                dealer-daemon (persistent panes), asked directly, so
                                                 it works while Dealer is closed
      daemon stop [--yes]                        stop it, killing every persistent pane's program;
                                                 asks first when panes run (--yes: don't)

    Environment: DEALER_SOCKET (socket path), DEALER_PANE_ID (default target).
    While Dealer is closed, notify, agent-session and job-done from a pane that keeps running
    ([sessions] keep_panes_running) are kept by dealer-daemon and shown when Dealer reopens.
    """

    struct Usage: Error { let message: String }

    static func run(_ argv: [String]) -> Int32 {
        var args = Array(argv.dropFirst())
        guard let first = args.first else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            return 2
        }
        args.removeFirst()
        if ["help", "--help", "-h"].contains(first) {
            print(usage)
            return 0
        }
        // Straight to dealer-daemon, never the app's socket (#117).
        if first == "daemon" { return CLIDaemon.run(args) }
        do {
            let (cmd, reqArgs, output) = try parse(first, args)
            let env = ProcessInfo.processInfo.environment
            let path = output.socket ?? env["DEALER_SOCKET"] ?? ControlServer.defaultPath
            var req: [String: Any] = ["cmd": cmd, "args": reqArgs]
            if let id = env["DEALER_PANE_ID"].flatMap(Int.init) { req["caller"] = id }
            if cmd == "events" { return stream(req, to: path) }
            var resp: [String: Any]
            do {
                resp = try ControlClient.send(req, to: path)
                // `read --wait`: ask again until the text matches. Each request is a quick read on
                // main; the waiting happens here.
                if let re = output.wait {
                    let deadline = Date().addingTimeInterval(output.timeout)
                    func matches() -> Bool {
                        guard let t = (resp["result"] as? [String: Any])?["text"] as? String else { return true }
                        return re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
                    }
                    while resp["ok"] as? Bool == true, !matches(), Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.2)
                        resp = try ControlClient.send(req, to: path)
                    }
                    if resp["ok"] as? Bool == true, !matches() {
                        print(format(cmd, resp["result"] as? [String: Any] ?? [:], output), terminator: "")
                        FileHandle.standardError.write(Data("dealer: timed out after \(String(format: "%g", output.timeout)) s waiting for '\(re.pattern)'\n".utf8))
                        return 1
                    }
                }
            } catch {
                // Dealer isn't answering: the hook and job calls go to the pane's daemon, which
                // keeps them for the app's next attach (#116). Everything else fails here.
                if output.socket == nil, let status = CLIFallback.send(cmd, reqArgs, env: env) { return status }
                FileHandle.standardError.write(Data("dealer: \(error)\n".utf8))
                return 3
            }
            guard resp["ok"] as? Bool == true else {
                FileHandle.standardError.write(Data("dealer: \(resp["error"] as? String ?? "failed")\n".utf8))
                return 1
            }
            let result = resp["result"] as? [String: Any] ?? [:]
            // The job's shell runs `<cmd>; job-done $?`: pass the job's status on, so shell
            // integration reports the job's own outcome (#50).
            if cmd == "job-done" { return Int32(truncatingIfNeeded: (reqArgs["status"] as? Int ?? 1) & 0xff) }
            if cmd == "run", let route = result["route"] as? [String: Any] { logRoute(route) }
            print(format(cmd, result, output), terminator: "")
            return 0
        } catch let u as Usage {
            FileHandle.standardError.write(Data("dealer: \(u.message)\n".utf8))
            return 2
        } catch {
            FileHandle.standardError.write(Data("dealer: \(error)\n".utf8))
            return 1
        }
    }

    /// `events`: prints each line the server sends until it closes the connection. Exits 3 then (or
    /// when it can't connect), so a caller knows to reconnect and re-list; a client that goes away
    /// first is just killed by SIGPIPE on its next write.
    static func stream(_ req: [String: Any], to path: String) -> Int32 {
        func fail(_ msg: String, _ code: Int32) -> Int32 {
            FileHandle.standardError.write(Data("dealer: \(msg)\n".utf8))
            return code
        }
        guard let fd = try? ControlClient.connect(path) else { return fail("cannot reach Dealer at \(path)", 3) }
        defer { close(fd) }
        guard let body = try? JSONSerialization.data(withJSONObject: req),
              ControlClient.writeAll(fd, body + Data([0x0A])) else { return fail("write failed", 3) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var first = true
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return fail("Dealer closed the event stream", 3) }
            buffer.append(contentsOf: chunk[0..<n])
            var out = Data()
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                if first {  // the usual reply line: an error, or the stream's go-ahead
                    first = false
                    let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                    if obj?["ok"] as? Bool != true { return fail(obj?["error"] as? String ?? "failed", 1) }
                    continue
                }
                out.append(line)
                out.append(0x0A)
            }
            if !out.isEmpty, !ControlClient.writeAll(1, out) { return 1 }
        }
    }

    /// The options each command takes, aliases included; anything else is a usage error rather
    /// than silently ignored. `--json`, `--socket` and `--` go with every command.
    static let options: [String: Set<String>] = {
        let target: Set = ["-t", "--target", "--match", "-m"]
        let focus: Set = ["--focus", "--no-focus", "--keep-focus"]
        return [
            "identify": ["--caller", "--focused"],
            "list": [],
            "find": ["--process", "--title", "--cwd", "--after", "--next"],
            "create": target.union(focus).union(["--side", "--location", "--size", "--bias", "--cwd", "--command", "-e",
                                                 "--title", "--name"]),
            "send-text": target.union(["--key", "-k", "--enter", "--paste", "--stdin", "--if-idle"]),
            "read": target.union(["--scrollback", "--lines", "--wait", "--timeout"]),
            "focus": target,
            "resize": target.union(["--axis", "--to", "--by", "--increment"]),
            "move": target.union(["--edge"]),
            "rename": target.union(["--tab", "--workspace", "--pane"]),
            "color": target.union(["--tab", "--workspace", "--pane"]),
            "notify": target.union(["--state", "--hold", "--title", "--body", "--internal-log-source"]),
            "status": target.union(["--id", "--kind", "--progress", "--app", "--title", "--msg"]),
            "close": target,
            "run": target.union(focus).union(["--here", "--split", "--tab", "--size", "--bias", "--keep", "--quiet",
                                              "--title", "--cwd"]),
            "job-done": [],
            "agent-session": target.union(["--transcript", "--end"]),
            "diagnose": ["--leaks"],
            "events": ["--no-snapshot"],
        ]
    }()

    struct Output {
        var json = false
        var only: String?
        var socket: String?
        /// `read --wait`: poll until this matches the text (the loop runs here, not on main).
        var wait: NSRegularExpression?
        var timeout: TimeInterval = 10
    }

    // MARK: - Parsing

    static func parse(_ command: String, _ argv: [String]) throws -> (String, [String: Any], Output) {
        var out = Output()
        var a: [String: Any] = [:]
        var positional: [String] = []
        var items: [[String: Any]] = []
        var i = 0
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < argv.count else { throw Usage(message: "\(flag) needs a value") }
            return argv[i]
        }
        var cmd = command
        if cmd == "ls" { cmd = "list" }
        if cmd == "new" { cmd = "create" }
        if cmd == "send" { cmd = "send-text" }
        var textEnded = false
        while i < argv.count {
            let arg = argv[i]
            // Split --flag=value.
            var flag = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                flag = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            func val() throws -> String { try inline ?? value(flag) }
            if textEnded || !arg.hasPrefix("-") || arg == "-" {
                positional.append(arg)
                // Everything after `run`'s first word is the command, flags included.
                if cmd == "run" { textEnded = true }
                if cmd == "send-text" { items.append(["text": arg, "word": true]) }
                i += 1
                continue
            }
            if let allowed = options[cmd], !allowed.contains(flag), !["--", "--json", "--socket"].contains(flag) {
                throw Usage(message: "unknown option \(flag) for '\(cmd)' (see dealer help)")
            }
            switch flag {
            case "--": textEnded = true
            case "--json": out.json = true
            case "--socket": out.socket = try val()
            case "-t", "--target", "--match", "-m": a["target"] = try val()
            case "--caller": out.only = "caller"
            case "--focused": out.only = "focused"
            case "--side", "--location": a["side"] = try val()
            case "--size", "--bias": a["size"] = try val()
            case "--cwd": a["cwd"] = try val()
            case "--command", "-e": a["command"] = try val()
            case "--title": a["title"] = try val()
            case "--name": a["name"] = try val()
            case "--no-focus", "--keep-focus": a["focus"] = false
            case "--focus": a["focus"] = true
            case "--key", "-k": items.append(["key": try val()])
            case "--enter": a["enter"] = true
            case "--paste": a["paste"] = true
            case "--if-idle": a["if_idle"] = true
            case "--stdin":
                let data = FileHandle.standardInput.readDataToEndOfFile()
                items.append(["text": String(decoding: data, as: UTF8.self)])
            case "--process": a["process"] = try val()
            case "--after": a["after"] = try val()
            case "--next": a["after"] = "focused"
            case "--axis": a["axis"] = try val()
            case "--to": a["to"] = try val()
            case "--by", "--increment": a["by"] = try val()
            case "--edge": a["edge"] = try val()
            case "--tab": a["level"] = "tab"; a["placement"] = "tab"
            case "--split": a["placement"] = "split"
            case "--keep": a["close"] = false
            case "--here": a["route"] = false
            case "--quiet": a["notify"] = false
            case "--workspace": a["level"] = "workspace"
            case "--pane": a["level"] = "pane"
            case "--state": a["state"] = try val()
            case "--hold": a["hold"] = true
            case "--body": a["body"] = try val()
            case "--id": a["id"] = try val()
            case "--kind": a["kind"] = try val()
            case "--progress": a["progress"] = try val()
            case "--app": a["app"] = try val()
            case "--msg": a["msg"] = try val()
            // Internal, undocumented: only Dealer's Claude Code hook script passes it, to label its
            // calls in the notification log (#56). Not part of the CLI users should learn.
            case "--internal-log-source": a["source"] = try val()
            case "--leaks": a["leaks"] = true
            case "--no-snapshot": a["snapshot"] = false
            case "--transcript": a["transcript"] = try val()
            case "--end": a["end"] = true
            case "--scrollback": a["scrollback"] = true
            case "--lines": a["lines"] = try val()
            case "--wait":
                let re = try val()
                do { out.wait = try NSRegularExpression(pattern: re, options: [.anchorsMatchLines]) }
                catch { throw Usage(message: "--wait needs a regular expression, got '\(re)'") }
            case "--timeout":
                let v = try val()
                guard let t = TimeInterval(v), t >= 0 else { throw Usage(message: "--timeout takes seconds, got '\(v)'") }
                out.timeout = t
            default:
                // Negative numbers are values (`resize --by -3` is written `--by=-3` or `--by -3`).
                throw Usage(message: "unknown option \(arg) for '\(cmd)' (see dealer help)")
            }
            i += 1
        }

        switch cmd {
        case "create":
            if let t = positional.first { a["type"] = t }
            if positional.count > 1 { throw Usage(message: "create takes one type: pane, tab, deck or workspace") }
        case "send-text":
            // Consecutive words join with spaces, like echo.
            var merged: [[String: Any]] = []
            for item in items {
                if item["word"] != nil, let prev = merged.last, prev["word"] != nil, let p = prev["text"] as? String {
                    merged[merged.count - 1]["text"] = p + " " + (item["text"] as! String)
                } else {
                    merged.append(item)
                }
            }
            a["items"] = merged
        case "focus", "close", "read":
            if let t = positional.first { a["target"] = t }
        case "run":
            guard !positional.isEmpty else { throw Usage(message: "run needs a command, e.g. dealer run make test") }
            // The quoting rule (#21): ONE argument is a shell string, used as is, so pipelines and
            // `&&` work (`dealer run 'make && make test'`). SEVERAL arguments are an argv: each word
            // is shell-quoted, so `b() { dealer run -- "$@"; }` keeps paths with spaces intact.
            a["command"] = positional.count == 1 ? positional[0] : positional.map(shellQuote).joined(separator: " ")
            a.removeValue(forKey: "level")
            if a["cwd"] == nil {
                // $PWD keeps the logical (symlinked) spelling, but only if it's really where we are:
                // a program that chdir'd (nvim's :cd) leaves $PWD stale.
                let actual = FileManager.default.currentDirectoryPath
                let pwd = ProcessInfo.processInfo.environment["PWD"]
                a["cwd"] = pwd.flatMap { ControlJobs.canonical($0) == ControlJobs.canonical(actual) ? $0 : nil } ?? actual
            }
        case "job-done":
            guard positional.count == 1, Int(positional[0]) != nil else { throw Usage(message: "job-done takes the exit status") }
            a["status"] = Int(positional[0])
        case "agent-session":
            // AGENT ID records (or, with --end, forgets) a session; no arguments prints it (#93).
            switch positional.count {
            case 0: if a["end"] != nil { throw Usage(message: "agent-session --end takes the AGENT and session ID that ended") }
            case 2: a["agent"] = positional[0]; a["id"] = positional[1]
            default: throw Usage(message: "agent-session takes AGENT ID (e.g. claude 3f2a…), or nothing to print the pane's")
            }
        case "rename":
            a["title"] = positional.joined(separator: " ")
        case "color":
            guard positional.count == 1 else { throw Usage(message: "color takes one COLOR: a swatch name or number, #rrggbb, or none") }
            a["color"] = positional[0]
        case "notify":
            if let p = positional.first { throw Usage(message: "unexpected argument '\(p)' (the text goes in --body)") }
        case "status":
            guard positional.count == 1 else { throw Usage(message: "status takes one state: idle, working, done, blocked, error or clear") }
            a["state"] = positional[0]
        case "identify", "list", "find", "resize", "move", "diagnose", "events":
            if !positional.isEmpty { throw Usage(message: "unexpected argument '\(positional[0])'") }
        default:
            throw Usage(message: "unknown command '\(cmd)' (see dealer help)")
        }
        return (cmd, a, out)
    }

    /// Says where `run` put the job, since landing in the wrong workspace is otherwise invisible.
    static func logRoute(_ r: [String: Any]) {
        let ws = "workspace \(r["workspace"] ?? "?") \"\(r["name"] as? String ?? "")\""
        let cwd = r["cwd"] as? String ?? "$PWD"
        let line: String
        switch r["outcome"] as? String {
        case "caller": line = "re-using this workspace (\(ws)), which owns \(cwd)"
        case "other":
            let than = (r["caller_matched"] as? Bool) == true ? " more deeply than this one" : ""
            line = "re-using \(ws), whose pane in \(r["owner"] as? String ?? "?") owns \(cwd)\(than)"
        default: line = "no workspace owned \(cwd); created \(ws) there"
        }
        FileHandle.standardError.write(Data("dealer run: \(line)\n".utf8))
    }

    /// POSIX single-quoting, only where needed.
    static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%_+=:,./-")
        if !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Output

    static func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "{}\n" }
        return String(decoding: d, as: UTF8.self) + "\n"
    }

    static func format(_ cmd: String, _ r: [String: Any], _ out: Output) -> String {
        if out.json { return json(r) }
        switch cmd {
        case "identify":
            func line(_ v: Any?) -> String {
                guard let d = v as? [String: Any], let p = d["pane"] else { return "none" }
                return ["pane", "tab", "deck", "workspace", "window"].compactMap { k in d[k].map { "\(k):\($0)" } }
                    .joined(separator: " ") + ((d["gone"] as? Bool) == true ? " (gone)" : "") + (p is NSNull ? "" : "")
            }
            if let only = out.only {
                return ((r[only] as? [String: Any])?["pane"]).map { "\($0)\n" } ?? ""
            }
            return "caller  \(line(r["caller"]))\nfocused \(line(r["focused"]))\n"
        case "create", "run":
            return "\(r["pane"] ?? "")\n"
        case "read":
            let text = r["text"] as? String ?? ""
            return text.isEmpty ? "" : text + "\n"
        case "diagnose":
            if let log = r["notification_log"] as? String {
                FileHandle.standardError.write(Data("notification log: \(log)\n".utf8))
            }
            return "\(r["path"] ?? "")\n"
        case "find":
            return (r["panes"] as? [Int] ?? []).map { "\($0)\n" }.joined()
        case "list":
            return tree(r)
        case "resize", "move":
            return ""
        case "agent-session":
            guard let s = r["session"] as? [String: Any], let agent = s["agent"], let id = s["id"] else { return "" }
            return "\(agent) \(id)\n"
        default:
            return ""
        }
    }

    /// One OSC 7501 record for `list` (#89): `blocked id=deploy kind=auth app=terraform "Plan": Apply?`.
    static func statusLine(_ rec: [String: Any]) -> String {
        var s = rec["state"] as? String ?? "?"
        if let id = rec["id"] as? String, !id.isEmpty { s += " id=\(id)" }
        for k in ["kind", "progress", "app"] { if let v = rec[k], !(v is NSNull) { s += " \(k)=\(v)" } }
        if let t = rec["title"] as? String { s += " \"\(t)\"" }
        if let m = rec["msg"] as? String { s += ": \(m)" }
        return s
    }

    static func tree(_ r: [String: Any]) -> String {
        var s = ""
        func short(_ p: String) -> String { WorkingDirectory.tilde(p) }
        for w in r["windows"] as? [[String: Any]] ?? [] {
            s += "window:\(w["id"]!)\((w["front"] as? Bool) == true ? " (front)" : "")\n"
            for ws in w["workspaces"] as? [[String: Any]] ?? [] {
                let group = (ws["group"] as? [String: Any]).map { " [group \"\($0["name"] as? String ?? "")\"]" } ?? ""
                s += "  workspace:\(ws["id"]!) \"\(ws["name"] as? String ?? "")\"\(group)\((ws["active"] as? Bool) == true ? " (active)" : "")\n"
                for d in ws["decks"] as? [[String: Any]] ?? [] {
                    s += "    deck:\(d["id"]!)\n"
                    for t in d["tabs"] as? [[String: Any]] ?? [] {
                        s += "      tab:\(t["id"]!) \"\(t["title"] as? String ?? "")\"\((t["active"] as? Bool) == true ? " (active)" : "")\n"
                        for p in t["panes"] as? [[String: Any]] ?? [] {
                            let mark = (p["focused"] as? Bool) == true ? " *focused*" : ""
                            let cwd = (p["cwd"] as? String).map(short) ?? "?"
                            s += "        pane:\(p["id"]!)\(mark) \"\(p["title"] as? String ?? "")\" cwd=\(cwd)\n"
                            if let fg = p["foreground"] as? [String: Any] {
                                s += "          fg [\(fg["pid"] ?? "?")] \(fg["command"] as? String ?? "")\n"
                            }
                            for rec in p["program_status"] as? [[String: Any]] ?? [] {
                                s += "          status \(statusLine(rec))\n"
                            }
                        }
                    }
                }
            }
        }
        return s
    }
}
