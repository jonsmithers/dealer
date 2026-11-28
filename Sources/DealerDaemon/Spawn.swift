// Starting a pane's program the way Ghostty's exec backend does (termio/Exec.zig
// Subprocess.start, pty.zig PosixPty.open/childPreExec, Command.zig startPosix; #111's
// plan-spawn.c is the reference). When the pin moves, diff those three: they are the parts this
// copies rather than calls.
//
// Swift can't fork safely, and `posix_spawn` with POSIX_SPAWN_SETSID leaves the child without a
// controlling tty (Darwin runs the file actions before setsid, #110). So the daemon spawns
// itself as a trampoline, `dealer-daemon pty-exec`, which takes the pty as its controlling
// terminal, restores RLIMIT_NOFILE and execs the plan's argv.

import Darwin
import DealerDaemonProtocol
import Foundation

struct SpawnedChild {
    var pid: pid_t
    var master: Int32
    var tty: String
}

enum SpawnError: Error, CustomStringConvertible {
    case system(String, Int32)
    case bad(String)
    var description: String {
        switch self {
        case .system(let call, let e): return "\(call): \(String(cString: strerror(e)))"
        case .bad(let s): return s
        }
    }
}

/// The signals Ghostty resets to SIG_DFL in the child (pty.zig childPreExec). The daemon ignores
/// SIGPIPE and SIGHUP, and an ignored signal would stay ignored across exec.
private let resetSignals: [Int32] = [SIGABRT, SIGALRM, SIGBUS, SIGCHLD, SIGFPE, SIGHUP, SIGILL, SIGINT,
                                     SIGPIPE, SIGSEGV, SIGTRAP, SIGTERM, SIGQUIT]

func selfExecutablePath() -> String {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    if proc_pidpath(getpid(), &buf, UInt32(buf.count)) > 0 { return String(cString: buf) }
    return CommandLine.arguments[0]
}

/// argv[0] with a slash is used as is; without one it's searched in the daemon's own PATH, as
/// Ghostty's Command.zig searches the parent's (not the child's) PATH.
func resolveExecutable(_ name: String) -> String? {
    if name.contains("/") { return name }
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for dir in path.split(separator: ":") {
        let candidate = "\(dir)/\(name)"
        if access(candidate, X_OK) == 0 { return candidate }
    }
    return nil
}

func spawnInPty(plan: DaemonLaunchPlan, size: DaemonGridSize) throws -> SpawnedChild {
    guard let first = plan.argv.first else { throw SpawnError.bad("the plan has an empty argv") }
    guard let exe = resolveExecutable(first) else { throw SpawnError.bad("\(first): not found in PATH") }

    // PosixPty.open: openpty at the grid size, CLOEXEC on both ends, IUTF8 on.
    var master: Int32 = -1, slave: Int32 = -1
    var ws = winsize(ws_row: size.rows, ws_col: size.cols,
                     ws_xpixel: UInt16(clamping: size.widthPx), ws_ypixel: UInt16(clamping: size.heightPx))
    guard openpty(&master, &slave, nil, nil, &ws) == 0 else { throw SpawnError.system("openpty", errno) }
    _ = fcntl(master, F_SETFD, FD_CLOEXEC)
    _ = fcntl(slave, F_SETFD, FD_CLOEXEC)
    var t = termios()
    if tcgetattr(master, &t) == 0 {
        t.c_iflag |= tcflag_t(IUTF8)
        tcsetattr(master, TCSANOW, &t)
    }
    let tty = ptsname(master).map { String(cString: $0) } ?? ""

    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    defer { posix_spawn_file_actions_destroy(&fa) }
    // Command.startPosix: stdio on the slave, then the cwd. A cwd we can't access (or none) is
    // dropped (Subprocess.start) and the child would inherit the daemon's, `/`; HOME is what the
    // plan's own default (`working-directory = home`) would have been.
    posix_spawn_file_actions_adddup2(&fa, slave, 0)
    posix_spawn_file_actions_adddup2(&fa, slave, 1)
    posix_spawn_file_actions_adddup2(&fa, slave, 2)
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    if let cwd = plan.cwd, !cwd.isEmpty, access(cwd, F_OK) == 0 {
        posix_spawn_file_actions_addchdir_np(&fa, cwd)
    } else {
        posix_spawn_file_actions_addchdir_np(&fa, home)
    }

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    // SETSID: the child leads a new session (the trampoline then takes the pty as its ctty).
    // CLOEXEC_DEFAULT: it inherits only 0-2, never another pane's master or a client socket.
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var none = sigset_t()
    sigemptyset(&none)
    posix_spawnattr_setsigmask(&attr, &none)
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for s in resetSignals { sigaddset(&defaults, s) }
    posix_spawnattr_setsigdefault(&attr, &defaults)

    var argv = [selfExecutablePath(), "pty-exec", "--exec", exe]
    if let n = plan.nofile { argv += ["--nofile", "\(n.cur):\(n.max)"] }
    argv.append("--")
    argv += plan.argv
    let cargv = argv.map { strdup($0) } + [nil]
    let cenv = plan.env.map { strdup($0) } + [nil]
    defer {
        cargv.forEach { free($0) }
        // The environment holds the user's secrets: zero it before freeing.
        for p in cenv { if let p { memset(p, 0, strlen(p)); free(p) } }
    }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, argv[0], &fa, &attr, cargv, cenv)
    close(slave)
    guard rc == 0 else {
        close(master)
        throw SpawnError.system("posix_spawn", rc)
    }
    DaemonSocket.setNonBlocking(master, true)
    return SpawnedChild(pid: pid, master: master, tty: tty)
}

/// `dealer-daemon pty-exec --exec PATH [--nofile CUR:MAX] -- ARGV…`: runs in the spawned child,
/// already a session leader with the pty slave on 0-2 and the plan's environment. Never returns.
func ptyExecMain(_ args: [String]) -> Never {
    var exe: String?
    var nofile: (UInt64, UInt64)?
    var i = 0
    while i < args.count, args[i] != "--" {
        switch args[i] {
        case "--exec" where i + 1 < args.count:
            exe = args[i + 1]; i += 2
        case "--nofile" where i + 1 < args.count:
            let parts = args[i + 1].split(separator: ":").compactMap { UInt64($0) }
            if parts.count == 2 { nofile = (parts[0], parts[1]) }
            i += 2
        default:
            i = args.count
        }
    }
    let argv = i < args.count ? Array(args[(i + 1)...]) : []
    func die(_ msg: String) -> Never {
        let line = "dealer-daemon: \(msg)\r\n"
        _ = line.withCString { write(2, $0, strlen($0)) }
        exit(1)
    }
    guard let exe, !argv.isEmpty else { die("pty-exec: usage: --exec PATH [--nofile CUR:MAX] -- ARGV…") }
    // PosixPty.childPreExec: setsid happened in posix_spawn; take fd 0 as the controlling tty.
    if ioctl(0, TIOCSCTTY, 0) != 0 { die("TIOCSCTTY: \(String(cString: strerror(errno)))") }
    if let (cur, max) = nofile {
        var rl = rlimit(rlim_cur: rlim_t(cur), rlim_max: rlim_t(max))
        setrlimit(RLIMIT_NOFILE, &rl)
    }
    let cargv = argv.map { strdup($0) } + [nil]
    execve(exe, cargv, environ)
    die("exec \(exe): \(String(cString: strerror(errno)))")
}
