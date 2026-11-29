// Where the daemon lives and how the app starts it (#114; #115 calls these). The daemon starts on
// demand, in its own session, so it outlives the app (#107: not a LaunchAgent).

import Darwin
import Foundation

/// One generation's daemon in the daemon directory (#118). The directory is shared by every
/// generation and always mode 0700: each generation has its own socket and lock, named by
/// `DaemonGeneration.fileStem`, and all of them share the `pane-ids` counter.
public struct DaemonPaths: Sendable, Equatable {
    public var directory: String
    public var generation: DaemonGeneration
    /// `daemon-<10 hex>.sock`, this generation's socket.
    public var socket: String { directory + "/" + generation.fileStem + ".sock" }
    /// `daemon-<10 hex>.lock`: `flock`ed by this generation's running daemon, which writes its
    /// generation token and pid into it.
    public var lock: String { directory + "/" + generation.fileStem + ".lock" }
    /// The pane-id counter every generation shares, and the lock taken around each allocation.
    public var paneIDs: String { directory + "/pane-ids" }
    public var paneIDsLock: String { directory + "/pane-ids.lock" }

    public init(directory: String, generation: DaemonGeneration) {
        self.directory = directory
        self.generation = generation
    }

    /// The same directory, another generation's daemon.
    public func with(_ generation: DaemonGeneration) -> DaemonPaths {
        DaemonPaths(directory: directory, generation: generation)
    }

    /// The sockets of every generation in the directory, own included (they may be stale: a
    /// connection tells). For finding older generations' daemons after an update.
    public func generationSockets() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasPrefix("daemon-") && $0.hasSuffix(".sock") }.sorted().map { directory + "/" + $0 }
    }

    /// `~/Library/Application Support/Dealer/daemon`, the user's real daemons. Self-test and demo
    /// runs must use `temporary()` instead. `DEALER_DAEMON_DIR` replaces it (#115): a test hook for
    /// a normal launch, like `DEALER_SESSION_FILE`, not a user setting; read here only.
    public static func standard(generation: DaemonGeneration) -> DaemonPaths {
        if let d = ProcessInfo.processInfo.environment["DEALER_DAEMON_DIR"], !d.isEmpty {
            return DaemonPaths(directory: ((d as NSString).expandingTildeInPath as NSString).standardizingPath, generation: generation)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.path
        return DaemonPaths(directory: base + "/Dealer/daemon", generation: generation)
    }

    /// A fresh directory under `$TMPDIR` for a daemon of one's own (self-test, demo). Kept short:
    /// a socket path has at most 103 bytes, and `$TMPDIR` alone takes about 50.
    public static func temporary(tag: String = "selftest", generation: DaemonGeneration) -> DaemonPaths {
        let base = NSTemporaryDirectory().hasSuffix("/") ? NSTemporaryDirectory() : NSTemporaryDirectory() + "/"
        let dir = "\(base)dealerd-\(tag)-\(getpid())-\(String(format: "%06x", UInt32.random(in: 0...0xffffff)))"
        return DaemonPaths(directory: (dir as NSString).standardizingPath, generation: generation)
    }
}

public enum DaemonLauncher {
    /// Starts `executable serve` in a new session (`POSIX_SPAWN_SETSID`, so it outlives the
    /// caller and its terminal) with only stdio inherited (`POSIX_SPAWN_CLOEXEC_DEFAULT`), stdin
    /// from /dev/null and stdout/stderr to `logPath` (appended) or /dev/null. Returns its pid.
    /// It may exit at once if another daemon already holds the directory's lock; connect to find
    /// out. `exitWithClient`: it exits (killing its panes) once its last client disconnects.
    /// The daemon names its own socket from its own generation; `paths.generation` must be that
    /// generation (the app's, for its bundled daemon) for `connectOrSpawn` to find it.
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
                                      versions: [UInt32] = DaemonWire.supportedVersions,
                                      spawned: UnsafeMutablePointer<pid_t>? = nil) throws -> DaemonConnection {
        if let c = try? DaemonConnection(socket: paths.socket, client: client, versions: versions) { return c }
        let pid = try spawn(executable: executable, paths: paths, exitWithClient: exitWithClient,
                            extraArguments: extraArguments, logPath: logPath)
        spawned?.pointee = pid
        let deadline = Date().addingTimeInterval(timeout)
        var last: Error = DaemonProtocolError.timedOut("starting the daemon")
        while Date() < deadline {
            do { return try DaemonConnection(socket: paths.socket, client: client, versions: versions) } catch {
                last = error
                if case DaemonProtocolError.rejected = error { throw error }
            }
            usleep(20_000)
        }
        throw last
    }
}
