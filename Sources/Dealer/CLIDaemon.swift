import Darwin
import DealerDaemonProtocol
import Foundation

/// `dealer daemon status|list|stop` (#117): talks to dealer-daemon directly, not to the app, so it
/// works while Dealer is closed. Read-only except `stop`, which ends the daemon and with it every
/// persistent pane's program. The daemon is the user's (`DaemonPaths.standard()`, which honors
/// `DEALER_DAEMON_DIR`). See docs/cli.md.
enum CLIDaemon {
    static let usage = """
    usage: dealer daemon status [--json]
           dealer daemon list [--json]
           dealer daemon stop [--yes]
    """

    struct Failure: Error { let message: String; var code: Int32 = 1 }

    static func run(_ args: [String]) -> Int32 {
        var rest = args
        let sub = rest.isEmpty ? "status" : rest.removeFirst()
        var json = false, yes = false
        for a in rest {
            switch a {
            case "--json" where sub != "stop": json = true
            case "--yes", "-y": yes = true
            case "-h", "--help": print(usage); return 0
            default:
                FileHandle.standardError.write(Data("dealer: daemon \(sub): unknown option '\(a)'\n\(usage)\n".utf8))
                return 2
            }
        }
        let paths = DaemonPaths.standard(generation: PersistentPanes.shared.generation)
        do {
            switch sub {
            case "status": return try status(paths, json: json)
            case "list", "ls": return try list(paths, json: json)
            case "stop": return try stop(paths, yes: yes)
            case "help", "-h", "--help": print(usage); return 0
            default:
                FileHandle.standardError.write(Data("dealer: unknown daemon command '\(sub)'\n\(usage)\n".utf8))
                return 2
            }
        } catch let f as Failure {
            FileHandle.standardError.write(Data("dealer: \(f.message)\n".utf8))
            return f.code
        } catch {
            FileHandle.standardError.write(Data("dealer: \(error)\n".utf8))
            return 1
        }
    }

    /// One running daemon: since #118 each generation (protocol, Ghostty commit, runtime patch) has
    /// its own, so after an update an older build's may still serve its panes.
    struct Daemon {
        var socket: String
        var status: DaemonStatus
        var panes: [DaemonPaneInfo]
        var generation: String
        var mine: Bool
    }

    /// Every daemon that answers in the directory, this build's generation first. Sockets nothing
    /// listens on (left by a crash) are skipped; one that refuses us is reported on stderr.
    static func daemons(_ paths: DaemonPaths) -> [Daemon] {
        let own = paths.socket
        var sockets = paths.generationSockets()
        if let i = sockets.firstIndex(of: own) { sockets.remove(at: i); sockets.insert(own, at: 0) }
        return sockets.compactMap { socket in
            do {
                let c = try DaemonConnection(socket: socket, client: "dealer-cli", timeout: 3)
                defer { c.close() }
                let st = try c.status()
                let gen = st.generation ?? c.welcome.generation ?? c.welcome.daemonGeneration.token
                return Daemon(socket: socket, status: st, panes: try c.list().sorted { $0.id < $1.id }, generation: gen,
                              mine: socket == own)
            } catch DaemonProtocolError.system(_, let code) where code == ENOENT || code == ECONNREFUSED {
                if code == ECONNREFUSED, removeIfStale(socket) {
                    FileHandle.standardError.write(Data("dealer: removed the socket of a daemon that's gone: \(socket)\n".utf8))
                }
                return nil
            } catch {
                FileHandle.standardError.write(Data("dealer: the daemon at \(socket) didn't answer: \(error)\n".utf8))
                return nil
            }
        }
    }

    /// A socket nothing listens on, left by a daemon that died (#118 keeps one per generation),
    /// is removed when it's safely stale: its generation's lock file exists, nobody holds its flock
    /// (we take it, so no daemon of that generation can start meanwhile: a daemon takes the lock
    /// before it binds), and the pid written in it is dead. The lock file stays (removing it could
    /// let two daemons lock different inodes). True when removed.
    static func removeIfStale(_ socket: String) -> Bool {
        guard socket.hasSuffix(".sock") else { return false }
        let lock = String(socket.dropLast(5)) + ".lock"
        let fd = open(lock, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }  // also releases the flock
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }  // a daemon holds it
        let text = (try? String(contentsOfFile: lock, encoding: .utf8)) ?? ""
        let pid = text.split(separator: "\n").first { $0.hasPrefix("pid ") }.flatMap { Int32($0.dropFirst(4)) } ?? 0
        guard pid <= 0 || !isRunning(pid) else { return false }
        return unlink(socket) == 0
    }

    // MARK: status

    static func status(_ paths: DaemonPaths, json: Bool) throws -> Int32 {
        let all = daemons(paths)
        if json {
            print(encode(["running": !all.isEmpty, "directory": paths.directory, "daemons": all.map { d -> [String: Any] in
                let s = d.status
                return [
                    "pid": Int(s.daemonPID), "socket": d.socket, "generation": d.generation, "this_build": d.mine,
                    "protocol": Int(s.protocolVersion), "vt_version": s.vtVersion, "panes": s.panes,
                    "running_panes": d.panes.filter { $0.exit == nil }.count, "attached_panes": d.panes.filter(\.attached).count,
                    "clients": s.clients - 1, "exit_with_client": s.exitWithClient, "signature_check": s.signatureCheck,
                ]
            }]))
            return all.isEmpty ? 1 : 0
        }
        guard !all.isEmpty else { print("dealer-daemon: not running"); return 1 }
        var lines: [String] = []
        for d in all {
            let s = d.status
            let running = d.panes.filter { $0.exit == nil }.count
            lines += [
                "dealer-daemon: running" + (d.mine ? "" : " (an older or other build's generation)"),
                "  pid: \(s.daemonPID)",
                "  socket: \(d.socket)",
                "  generation: \(d.generation)" + (d.mine ? " (this build's)" : ""),
                "  protocol: \(s.protocolVersion)",
                "  libghostty-vt: \(s.vtVersion)",
                "  panes: \(s.panes) (\(running) running, \(d.panes.count - running) exited; \(d.panes.filter(\.attached).count) attached)",
                "  connections: \(max(s.clients - 1, 0)) besides this one (Dealer's: one per attached pane, plus one)",
                "  signature check: \(s.signatureCheck)",
            ]
            if s.exitWithClient { lines.append("  exits with its last client (a test daemon)") }
        }
        print(lines.joined(separator: "\n"))
        return 0
    }

    // MARK: list

    static func list(_ paths: DaemonPaths, json: Bool) throws -> Int32 {
        let all = daemons(paths)
        guard !all.isEmpty else { throw Failure(message: "dealer-daemon isn't running") }
        let panes = all.flatMap { d in d.panes.map { (d, $0) } }
        if json {
            print(encode(["panes": panes.map { d, p -> [String: Any] in
                [
                    "id": Int(p.id), "pid": Int(p.pid), "columns": Int(p.size.cols), "rows": Int(p.size.rows),
                    "attached": p.attached, "title": p.title, "cwd": p.pwd, "tty": p.process.tty,
                    "foreground": ["pid": Int(p.process.foregroundPID), "name": p.process.foregroundName ?? NSNull()] as [String: Any],
                    "at_prompt": p.atPrompt, "started_at": Double(p.startedAtMs) / 1000,
                    "exit": p.exit.map { ["code": Int($0.exitCode), "signal": $0.signal.map { Int($0) as Any } ?? NSNull()] as [String: Any] } ?? NSNull(),
                    "daemon_pid": Int(d.status.daemonPID), "generation": d.generation,
                ]
            }]))
            return 0
        }
        if panes.isEmpty { print("no panes"); return 0 }
        let several = all.count > 1
        let rows = panes.map { d, p -> [String] in
            let state = p.exit.map { "exited \($0.exitCode)" } ?? (p.attached ? "attached" : "detached")
            let fg = p.exit != nil ? "-" : (p.process.foregroundName ?? (p.process.foregroundPID > 0 ? "\(p.process.foregroundPID)" : "-"))
            return ["\(p.id)"] + (several ? ["\(d.status.daemonPID)"] : []) + [p.pid > 0 ? "\(p.pid)" : "-", "\(p.size.cols)x\(p.size.rows)", state, fg,
                    p.pwd.isEmpty ? "-" : (p.pwd as NSString).abbreviatingWithTildeInPath, p.title]
        }
        print(table(["ID"] + (several ? ["DAEMON"] : []) + ["PID", "SIZE", "STATE", "RUNNING", "CWD", "TITLE"], rows))
        return 0
    }

    // MARK: stop

    /// Ends every daemon (SIGTERM, which takes each pane's program with it). Asks first when panes
    /// still run, unless `--yes`; without a terminal to ask on, refuses instead.
    static func stop(_ paths: DaemonPaths, yes: Bool) throws -> Int32 {
        let all = daemons(paths)
        guard !all.isEmpty else { print("dealer-daemon isn't running"); return 0 }
        let running = all.reduce(0) { $0 + $1.panes.filter { $0.exit == nil }.count }
        let pids = all.map(\.status.daemonPID)
        guard pids.allSatisfy({ $0 > 1 }) else { throw Failure(message: "dealer-daemon reported no pid") }
        let names = pids.map(String.init).joined(separator: ", ")
        if running > 0, !yes {
            let what = running == 1 ? "1 pane is" : "\(running) panes are"
            guard isatty(STDIN_FILENO) != 0 else {
                throw Failure(message: "\(what) still running in dealer-daemon; stopping it kills their programs. Pass --yes to stop it anyway.")
            }
            FileHandle.standardError.write(Data("\(what) still running in dealer-daemon (pid \(names)). Stopping it kills their programs, and Dealer's windows lose them. Stop it? [y/N] ".utf8))
            let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            guard answer == "y" || answer == "yes" else {
                FileHandle.standardError.write(Data("not stopped\n".utf8))
                return 1
            }
        }
        for pid in pids where Darwin.kill(pid, SIGTERM) != 0 {
            throw Failure(message: "couldn't signal dealer-daemon \(pid): \(String(cString: strerror(errno)))")
        }
        let deadline = Date().addingTimeInterval(5)
        while pids.contains(where: isRunning), Date() < deadline { usleep(50_000) }
        if let stuck = pids.first(where: isRunning) { throw Failure(message: "dealer-daemon \(stuck) didn't exit within 5 s") }
        print(running > 0 ? "stopped dealer-daemon \(names) and the programs of \(running) pane\(running == 1 ? "" : "s")" : "stopped dealer-daemon \(names)")
        return 0
    }

    /// Alive and not a zombie: the daemon is its starter's child (the app's), which reaps it later.
    static func isRunning(_ pid: pid_t) -> Bool {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0 else { return false }
        return kp.kp_proc.p_stat != SZOMB
    }

    // MARK: Output

    static func encode(_ obj: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static func table(_ header: [String], _ rows: [[String]]) -> String {
        let all = [header] + rows
        let widths = header.indices.map { i in all.map { $0[i].count }.max() ?? 0 }
        return all.map { row in
            row.enumerated().map { i, cell in i == row.count - 1 ? cell : cell.padding(toLength: widths[i], withPad: " ", startingAt: 0) }
                .joined(separator: "  ")
        }.joined(separator: "\n")
    }
}
