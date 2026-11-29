// The daemon (#114): the listening socket, the panes, requests, and its own lifetime. All state
// lives on the main queue. No network listener, ever; terminal contents and launch-plan
// environments never reach disk or the log.

import Darwin
import DealerDaemonProtocol
import Foundation
import GhosttyVt

struct DaemonOptions {
    var paths: DaemonPaths
    /// Exit, killing every pane, once the last client disconnects (and if none connects within
    /// `idleExit` of starting). Self-test runs use it so a run can't leave shells behind.
    var exitWithClient = false
    /// A client this many bytes behind is cut off.
    var maxBehind = 4 << 20
    /// The uid a peer must have; the daemon's own unless a test stubs another (`--require-peer-uid`).
    var expectUID = geteuid()
    /// `--peer-requirement`: a code requirement to enforce instead of the built-in one (tests).
    var peerRequirement: String?
    /// With no panes and no clients, exit after this long.
    var idleExit: TimeInterval = 10
    /// The protocol versions it speaks, native first (#118). Tests fake another build's with
    /// `--test-protocol-versions`; the wire behavior stays this build's.
    var versions: [UInt32] = DaemonWire.supportedVersions
    /// libghostty-vt's version string, as WELCOME and `status` report it and the generation is
    /// derived from. Tests fake an older build's with `--test-version-string`.
    var vtVersion = vtBuildInfo(GHOSTTY_BUILD_INFO_VERSION_STRING)

    var nativeVersion: UInt32 { versions.first ?? DaemonWire.protocolVersion }
    /// This daemon's generation (#118): its socket and lock names in the shared directory.
    var generation: DaemonGeneration { DaemonGeneration(protocolVersion: nativeVersion, versionString: vtVersion) }
}

func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    FileHandle.standardError.write(Data("\(f.string(from: Date())) dealer-daemon[\(getpid())]: \(s)\n".utf8))
}

func fatal(_ s: String) -> Never {
    log(s)
    exit(1)
}

final class Daemon {
    let options: DaemonOptions
    let signature: SignaturePolicy
    private var listenFD: Int32 = -1
    private var lockFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var signalSources: [DispatchSourceSignal] = []
    private var timers: [DispatchSourceTimer] = []
    private(set) var panes: [DaemonPaneID: Pane] = [:]
    /// Exit records of panes whose child exited with nothing to show; they don't keep the
    /// daemon alive. Dropped by `kill`.
    private var tombstones: [DaemonPaneID: DaemonExit] = [:]
    private var clients: [ObjectIdentifier: ClientConnection] = [:]
    /// Refused connections, kept until their REJECT is out.
    private var refused: [ObjectIdentifier: ClientConnection] = [:]
    private var everHadClient = false
    private let ids: PaneIDStore
    /// When the next scheduled idle check runs. A sooner one is still scheduled (#118: the start's
    /// `--idle-exit` check used to swallow the 1 s check after a last pane closed).
    private var idleCheckAt: DispatchTime?
    private var shuttingDown = false
    /// Killed children not reaped yet: SIGKILLed if they outlive the hangup.
    private var stragglers: Set<pid_t> = []

    init(options: DaemonOptions) {
        self.options = options
        signature = SignaturePolicy.make(override: options.peerRequirement)
        ids = PaneIDStore(path: options.paths.paneIDs, lockPath: options.paths.paneIDsLock)
    }

    func start() -> Never {
        prepareDirectory()
        takeLock()
        listen()
        log("listening (generation \(options.generation), protocol \(options.versions.map(String.init).joined(separator: ",")), libghostty-vt \(options.vtVersion))\(options.exitWithClient ? ", exits with its client" : "")")
        if !signature.isEnforced { log("peer signature check is \(signature.description); only the uid check applies") }
        handleSignals()
        repeating(every: 0.5) { [weak self] in self?.panes.values.forEach { if $0.attached != nil { $0.refreshProcess() } } }
        repeating(every: 2) { [weak self] in self?.panes.values.forEach { $0.compressIfIdle() } }
        scheduleIdleCheck(after: options.idleExit)
        dispatchMain()
    }

    // MARK: - Setup

    /// The directory is 0700 and ours; the socket inside it 0600.
    private func prepareDirectory() {
        let dir = options.paths.directory
        let parent = (dir as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { fatal("mkdir \(dir): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { fatal("\(dir) isn't a directory") }
        guard st.st_uid == geteuid() else { fatal("\(dir) belongs to uid \(st.st_uid), not us") }
        if st.st_mode & 0o077 != 0 { chmod(dir, 0o700) }
    }

    /// One daemon per generation and directory (#118): a second one exits quietly, and clients
    /// reach the first. The lock file then says who holds it (generation token, pid), for
    /// `dealer daemon list`; nothing else is in it.
    private func takeLock() {
        let path = options.paths.lock
        lockFD = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { fatal("open \(path): \(String(cString: strerror(errno)))") }
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            log("another dealer-daemon of generation \(options.generation) holds \(options.paths.directory); exiting")
            exit(0)
        }
        let line = "generation \(options.generation.token)\npid \(getpid())\n"
        _ = ftruncate(lockFD, 0)
        _ = line.withCString { pwrite(lockFD, $0, strlen($0), 0) }
    }

    private func listen() {
        let path = options.paths.socket
        var addr: sockaddr_un
        do { addr = try DaemonSocket.address(path) } catch { fatal("\(error)") }
        unlink(path)  // a stale socket from a daemon that died; we hold the lock
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { fatal("socket: \(String(cString: strerror(errno)))") }
        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        let old = umask(0o177)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard rc == 0 else { fatal("bind \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o600)
        guard Darwin.listen(listenFD, 64) == 0 else { fatal("listen: \(String(cString: strerror(errno)))") }
        DaemonSocket.setNonBlocking(listenFD, true)
        let s = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: .main)
        s.setEventHandler { [weak self] in self?.acceptAll() }
        acceptSource = s
        s.resume()
    }

    private func handleSignals() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { [weak self] in
                log("signal \(sig): shutting down")
                self?.shutdown()
            }
            s.resume()
            signalSources.append(s)
        }
        // SIGCHLD keeps its default disposition (a signal source still sees it); reap here.
        let c = DispatchSource.makeSignalSource(signal: SIGCHLD, queue: .main)
        c.setEventHandler { [weak self] in self?.reap() }
        c.resume()
        signalSources.append(c)
    }

    private func repeating(every seconds: TimeInterval, _ body: @escaping () -> Void) {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(100))
        t.setEventHandler(handler: body)
        t.resume()
        timers.append(t)
    }

    // MARK: - Connections

    private func acceptAll() {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            guard var peer = PeerCheck.read(fd) else {
                close(fd)
                continue
            }
            let c = ClientConnection(fd: fd, peer: peer, daemon: self)
            if let why = PeerCheck.refusal(&peer, expectUID: options.expectUID, policy: signature) {
                log("refused a connection from pid \(peer.pid): \(why)")
                refused[ObjectIdentifier(c)] = c
                c.reject(DaemonReject(reason: "peer", message: why))
                continue
            }
            c.peerIdentifier = peer.identifier
            clients[ObjectIdentifier(c)] = c
            everHadClient = true
        }
    }

    func connectionClosed(_ c: ClientConnection) {
        if refused.removeValue(forKey: ObjectIdentifier(c)) != nil { return }
        detach(c)
        clients[ObjectIdentifier(c)] = nil
        if options.exitWithClient && everHadClient && clients.isEmpty {
            log("last client gone (--exit-with-client): shutting down")
            shutdown()
            return
        }
        scheduleIdleCheck(after: 1)
    }

    /// Unhooks a client from its pane; the pane keeps running.
    func detach(_ c: ClientConnection) {
        guard let p = c.pane else { return }
        c.pane = nil
        guard p.attached === c else { return }
        p.attached = nil
        // Nobody sees it now: queries get "unfocused, not visible".
        p.setView(DaemonViewState(focused: false, visible: false))
        if !p.isAlive && !p.keepsScreenAfterExit { tombstone(p) }
    }

    // MARK: - Requests

    func handle(_ r: DaemonRequest, from c: ClientConnection) {
        var reply = DaemonReply(id: r.id)
        func fail(_ code: String, _ msg: String, exit: DaemonExit? = nil) {
            if r.id == 0 { log("request \(r.op.rawValue) failed: \(code): \(msg)") }
            reply.error = DaemonError(code, msg, exit: exit)
            c.reply(reply)
        }
        let attachedOnly: Set<DaemonOp> = [.detach]
        if c.pane != nil && ![.resize, .theme, .view, .detach, .kill, .status, .list].contains(r.op) {
            return fail("attached", "\(r.op.rawValue) isn't allowed on an attached connection")
        }
        if attachedOnly.contains(r.op) && c.pane == nil { return fail("not_attached", "\(r.op.rawValue) needs an attached connection") }

        switch r.op {
        case .allocateIDs:
            let n = max(1, min(r.count ?? 1, 1024))
            guard let got = ids.allocate(n) else { return fail("internal", "can't persist the pane-id counter") }
            reply.ids = got

        case .spawn:
            guard let plan = r.plan, let terminal = r.terminal else { return fail("bad_request", "spawn needs a plan and a terminal") }
            let id: DaemonPaneID
            if let want = r.pane {
                guard want > 0, want <= ids.current() else { return fail("bad_request", "pane id \(want) wasn't allocated by this daemon") }
                guard panes[want] == nil, tombstones[want] == nil else { return fail("bad_request", "pane id \(want) is in use") }
                id = want
            } else {
                guard let got = ids.allocate(1)?.first else { return fail("internal", "can't persist the pane-id counter") }
                id = got
            }
            do {
                let p = try Pane(id: id, plan: plan, config: terminal, daemon: self)
                panes[id] = p
                log("pane \(id): spawned pid \(p.pid) on \(p.tty) for \(c.client)")
                reply.pane = id
            } catch {
                return fail("spawn_failed", "\(error)")
            }

        case .list:
            var all = panes.values.map { $0.info() }
            for (id, e) in tombstones {
                all.append(DaemonPaneInfo(id: id, pid: 0, size: DaemonGridSize(cols: 0, rows: 0), title: "", pwd: "",
                                          process: DaemonProcessInfo(foregroundPID: 0, foregroundName: nil, tty: ""),
                                          progress: nil, programStatus: [], atPrompt: false, attached: false, exit: e, startedAtMs: 0))
            }
            reply.panes = all.sorted { $0.id < $1.id }

        case .kill:
            guard let id = r.pane ?? c.pane?.id else { return fail("bad_request", "kill needs a pane") }
            if tombstones.removeValue(forKey: id) != nil { break }
            guard let p = panes[id] else { return fail("no_such_pane", "no pane \(id)") }
            remove(p)
            log("pane \(id): killed by \(c.client)")
            c.reply(reply)  // dropped when the kill closed this very connection
            scheduleIdleCheck(after: 1)
            return

        case .status:
            reply.status = DaemonStatus(daemonPID: getpid(), protocolVersion: options.nativeVersion,
                                        vtVersion: options.vtVersion,
                                        panes: panes.count, clients: clients.count, exitWithClient: options.exitWithClient,
                                        signatureCheck: signature.description, lastPaneID: ids.current(),
                                        peerPID: c.peer.pid, peerIdentifier: c.peerIdentifier,
                                        generation: options.generation.token)

        case .text:
            guard let id = r.pane, let p = panes[id] else { return fail("no_such_pane", "no pane \(r.pane ?? 0)") }
            reply.text = p.text()

        case .journal:
            // The CLI's fallback while the app isn't answering (#116). Kept in memory for the
            // pane's next attach; never logged (it may hold a notification's text).
            guard let entry = r.entry else { return fail("bad_request", "journal needs an entry") }
            if let why = entry.refusal() { return fail("bad_request", why) }
            guard let id = r.pane, let p = panes[id] else { return fail("no_such_pane", "no pane \(r.pane ?? 0)") }
            p.keep(entry)

        case .attach:
            guard let id = r.pane, let size = r.size else { return fail("bad_request", "attach needs a pane and a size") }
            if let e = tombstones[id] { return fail("exited", "pane \(id) exited", exit: e) }
            guard let p = panes[id] else { return fail("no_such_pane", "no pane \(id)") }
            if let t = r.theme { p.setTheme(t) }
            attach(c, to: p, size: size, view: r.view, format: r.format ?? .snapshot, reply: &reply)
            return

        case .resize:
            guard let p = r.pane.flatMap({ panes[$0] }) ?? c.pane, let s = r.size else { return fail("bad_request", "resize needs a size") }
            p.resize(s)

        case .theme:
            guard let p = r.pane.flatMap({ panes[$0] }) ?? c.pane, let t = r.theme else { return fail("bad_request", "theme needs a theme") }
            p.setTheme(t)

        case .view:
            guard let p = r.pane.flatMap({ panes[$0] }) ?? c.pane, let v = r.view else { return fail("bad_request", "view needs a view state") }
            p.setView(v)

        case .detach:
            c.reply(reply)
            c.closeAfterFlush()
            return
        }
        c.reply(reply)
    }

    private func attach(_ c: ClientConnection, to p: Pane, size: DaemonGridSize, view: DaemonViewState?,
                        format: DaemonAttachFormat, reply: inout DaemonReply) {
        if let old = p.attached, old !== c {
            old.sendEvent(DaemonEventMessage(nonce: 0, type: .replaced))
            detach(old)
            old.closeAfterFlush()
        }
        if let view { p.setView(view) }
        // Snapshot at the pane's current grid (#109): resize first, then encode. Or, for a
        // client of another generation, the screen as VT (#118).
        p.resize(size)
        guard let snap = format == .vt ? p.vtScreen() : p.snapshot() else {
            reply.error = DaemonError("internal", "the terminal can't be \(format == .vt ? "formatted" : "snapshotted") right now")
            c.reply(reply)
            return
        }
        if format == .vt { reply.format = .vt }
        p.attached = c
        c.pane = p
        reply.pane = p.id
        reply.snapshotBytes = snap.count
        reply.size = p.config.size
        reply.away = p.takeAway()
        c.reply(reply)
        var off = 0
        while off < snap.count {
            let n = min(DaemonWire.snapshotChunk, snap.count - off)
            c.send(DaemonFrame(.snapshot, snap.subdata(in: off..<(off + n))))
            off += n
        }
        p.stateEvents().forEach { c.sendEvent($0) }
        log("pane \(p.id): attached by \(c.client) (pid \(c.peer.pid)) at \(p.config.size), \(format == .vt ? "VT" : "snapshot") \(snap.count) bytes")
    }

    /// Kills a pane and forgets it.
    private func remove(_ p: Pane) {
        if let c = p.attached {
            p.attached = nil
            c.pane = nil
            c.closeAfterFlush()
        }
        p.kill()
        panes[p.id] = nil
    }

    private func tombstone(_ p: Pane) {
        guard let e = p.exit else { return }
        p.releaseTerminal()
        panes[p.id] = nil
        tombstones[p.id] = e
        log("pane \(p.id): exited \(e.exitCode) after \(e.runtimeMs) ms; kept its exit record only")
        scheduleIdleCheck(after: 1)
    }

    // MARK: - Children

    private func reap() {
        while true {
            var status: Int32 = 0
            let pid = waitpid(-1, &status, WNOHANG)
            if pid <= 0 { break }
            stragglers.remove(pid)
            if shuttingDown { continue }
            guard let p = panes.values.first(where: { $0.pid == pid && $0.isAlive }) else { continue }
            p.childExited(status: status)
            log("pane \(p.id): child exited (\(p.exit.map { "\($0.exitCode)" } ?? "?") after \(p.exit?.runtimeMs ?? 0) ms)\(p.attached == nil ? " while detached" : "")")
            if p.attached == nil && !p.keepsScreenAfterExit { tombstone(p) }
        }
        if shuttingDown && stragglers.isEmpty { exit(0) }
    }

    func watchForStragglers(_ pid: pid_t) {
        stragglers.insert(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.stragglers.contains(pid) else { return }
            log("pid \(pid) ignored SIGHUP: SIGKILL")
            killpg(pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Lifetime

    /// With no panes and no clients the daemon has nothing to do: it exits (#114).
    private func scheduleIdleCheck(after seconds: TimeInterval) {
        let at = DispatchTime.now() + seconds
        if let pending = idleCheckAt, pending <= at { return }
        idleCheckAt = at
        DispatchQueue.main.asyncAfter(deadline: at) { [weak self] in
            guard let self else { return }
            if self.idleCheckAt == at { self.idleCheckAt = nil }
            guard self.clients.isEmpty else { return }
            if self.options.exitWithClient && !self.everHadClient {
                log("no client connected within \(Int(self.options.idleExit)) s (--exit-with-client): shutting down")
                self.shutdown()
            } else if self.panes.isEmpty {
                log("no panes and no clients: exiting")
                exit(0)
            }
        }
    }

    /// Kills every pane and exits once their children are reaped (SIGKILL after 3 s).
    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        acceptSource?.cancel()
        close(listenFD)
        unlink(options.paths.socket)
        for c in clients.values { c.closeAfterFlush() }
        for p in panes.values { p.kill() }  // each live child joins `stragglers`
        panes.removeAll()
        if stragglers.isEmpty { exit(0) }
        // reap() exits once every child is reaped; stragglers get SIGKILL at 3 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { exit(0) }
    }
}

/// The pane-id counter (#114): ids are durable, so a shell that survives app relaunches keeps
/// its `DEALER_PANE_ID` and a new pane never reuses it. Only the counter is stored. Every
/// generation's daemon in the directory shares it (#118), so an allocation takes `pane-ids.lock`
/// and reads the file afresh: ids never collide between an old daemon and a new one.
struct PaneIDStore {
    let path: String
    let lockPath: String
    init(path: String, lockPath: String) {
        self.path = path
        self.lockPath = lockPath
    }

    /// The highest id handed out by any daemon in the directory.
    func current() -> DaemonPaneID {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return 0 }
        return DaemonPaneID(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Hands out `n` ids, persisting the counter first. nil when it can't be written.
    func allocate(_ n: Int) -> [DaemonPaneID]? {
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return nil }
        defer { close(lock) }  // also releases the flock
        while flock(lock, LOCK_EX) != 0 { guard errno == EINTR else { return nil } }
        let last = current()
        let next = last + DaemonPaneID(n)
        let tmp = path + ".tmp"
        let fd = open(tmp, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let line = "\(next)\n"
        let ok = line.withCString { write(fd, $0, strlen($0)) } == line.utf8.count && fsync(fd) == 0
        close(fd)
        guard ok, rename(tmp, path) == 0 else { unlink(tmp); return nil }
        return Array((last + 1)...next)
    }
}
