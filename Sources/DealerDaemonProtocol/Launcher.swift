// Where the daemon lives and how the app starts it (#114; #115 calls these). The daemon starts on
// demand, in its own session, so it outlives the app (#107: not a LaunchAgent).

import Darwin
import Foundation

/// The daemon's directory: its socket, lock file and pane-id counter. Always mode 0700.
public struct DaemonPaths: Sendable, Equatable {
    public var directory: String
    public var socket: String { directory + "/daemon.sock" }
    public init(directory: String) { self.directory = directory }

    /// `~/Library/Application Support/Dealer/daemon`, the user's real daemon. Self-test and demo
    /// runs must use `temporary()` instead. `DEALER_DAEMON_DIR` replaces it (#115): a test hook for
    /// a normal launch, like `DEALER_SESSION_FILE`, not a user setting; read here only.
    public static func standard() -> DaemonPaths {
        if let d = ProcessInfo.processInfo.environment["DEALER_DAEMON_DIR"], !d.isEmpty {
            return DaemonPaths(directory: ((d as NSString).expandingTildeInPath as NSString).standardizingPath)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.path
        return DaemonPaths(directory: base + "/Dealer/daemon")
    }

    /// A fresh directory under `$TMPDIR` for a daemon of one's own (self-test, demo). Kept short:
    /// a socket path has at most 103 bytes, and `$TMPDIR` alone takes about 50.
    public static func temporary(tag: String = "selftest") -> DaemonPaths {
        let base = NSTemporaryDirectory().hasSuffix("/") ? NSTemporaryDirectory() : NSTemporaryDirectory() + "/"
        let dir = "\(base)dealerd-\(tag)-\(getpid())-\(String(format: "%06x", UInt32.random(in: 0...0xffffff)))"
        return DaemonPaths(directory: (dir as NSString).standardizingPath)
    }
}

public enum DaemonLauncher {
    /// Starts `executable serve` in a new session (`POSIX_SPAWN_SETSID`, so it outlives the
    /// caller and its terminal) with only stdio inherited (`POSIX_SPAWN_CLOEXEC_DEFAULT`), stdin
    /// from /dev/null and stdout/stderr to `logPath` (appended) or /dev/null. Returns its pid.
    /// It may exit at once if another daemon already holds the directory's lock; connect to find
    /// out. `exitWithClient`: it exits (killing its panes) once its last client disconnects.
    public static func spawn(executable: String, paths: DaemonPaths, exitWithClient: Bool = false,
                             extraArguments: [String] = [], logPath: String? = nil) throws -> pid_t {
        var args = [executable, "serve", "--dir", paths.directory]
        if exitWithClient { args.append("--exit-with-client") }
        args += extraArguments
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, logPath ?? "/dev/null", O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_adddup2(&fa, 1, 2)
        posix_spawn_file_actions_addchdir_np(&fa, "/")
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t()
        sigfillset(&all)
        sigdelset(&all, SIGKILL)
        sigdelset(&all, SIGSTOP)
        posix_spawnattr_setsigdefault(&attr, &all)
        // The daemon's own environment: the app's, minus nothing. It never hands it to panes
        // (each spawn carries its plan's), and it reads only HOME and PATH from it.
        let cargs = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fa, &attr, cargs, environ)
        guard rc == 0 else { throw DaemonProtocolError.system("posix_spawn \(executable)", rc) }
        return pid
    }

    /// Connects to the daemon at `paths`, starting it first when none answers, and waits up to
    /// `timeout` for it to listen. `spawned` is set to the new daemon's pid when one was started.
    public static func connectOrSpawn(executable: String, paths: DaemonPaths, client: String,
                                      exitWithClient: Bool = false, extraArguments: [String] = [],
                                      logPath: String? = nil, timeout: TimeInterval = 10,
                                      spawned: UnsafeMutablePointer<pid_t>? = nil) throws -> DaemonConnection {
        if let c = try? DaemonConnection(socket: paths.socket, client: client) { return c }
        let pid = try spawn(executable: executable, paths: paths, exitWithClient: exitWithClient,
                            extraArguments: extraArguments, logPath: logPath)
        spawned?.pointee = pid
        let deadline = Date().addingTimeInterval(timeout)
        var last: Error = DaemonProtocolError.timedOut("starting the daemon")
        while Date() < deadline {
            do { return try DaemonConnection(socket: paths.socket, client: client) } catch {
                last = error
                if case DaemonProtocolError.rejected = error { throw error }
            }
            usleep(20_000)
        }
        throw last
    }
}
