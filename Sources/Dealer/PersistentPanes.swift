import AppKit
import DealerDaemonProtocol
import GhosttyKit

// Persistent panes (#115, tracking #107): with `[sessions] keep_panes_running`, each new pane's
// program runs in dealer-daemon (#114) and the pane is a remote surface (#113) attached to it.
// Quitting detaches (the programs keep running); closing a pane, tab, workspace or window kills
// its daemon panes. The next launch reattaches what session.json names, and puts the daemon's
// other panes in a "Recovered" workspace.
//
// One owner, `PersistentPanes.shared`: the daemon's control connection (main thread only; its
// calls are synchronous and short), and one `DaemonPaneSession` per daemon pane (its own socket,
// the pane's stream). Panes reach it through `TerminalWindowController.makePane` and the close
// paths; nothing else talks to the daemon.

/// A daemon pane as session.json records it (`PaneSnapshot.daemonPane`, optional).
struct DaemonPaneSnapshot: Codable, Equatable {
    /// The daemon's durable pane id, which is also the pane's `DEALER_PANE_ID`.
    var id: UInt64
    /// The plan's `waitAfterCommand` (a `--command` pane stays after its program exits). The
    /// daemon doesn't keep the plan, so the session does.
    var waitAfterCommand: Bool? = nil
    /// The generation of the daemon holding it (#118), its token (`p1-83fb95624b04-dealer.2`);
    /// nil in a session written before #118, meaning the app's own. Restore finds a pane by its
    /// id in every generation's daemon (ids are unique across them); this says where it was.
    var generation: String? = nil
}

/// Which daemon a pane lives in (#118): the app's own generation's, or an older build's that
/// still held panes after an update.
struct DaemonEndpoint: Equatable {
    var generation: DaemonGeneration
    /// How this app attaches there: GHOSTSNP snapshots when its Ghostty reads that generation's,
    /// else the screen as VT.
    var format: DaemonAttachFormat
}

/// Thread-safe buffer in front of a pane's stream: the surface may write (a focus report, the
/// first resize) before the stream starts, and a resync swaps the stream under the termio thread's
/// callbacks. Ops wait here, in order, until a stream is set.
final class DaemonStreamSlot: @unchecked Sendable {
    private enum Op { case input(Data), resize(DaemonGridSize), theme(DaemonTheme), view(DaemonViewState) }
    private let lock = NSLock()
    private var stream: DaemonPaneStream?
    private var pending: [Op] = []
    private var dropping = false

    func set(_ s: DaemonPaneStream?) {
        lock.lock()
        stream = s
        let ops = s == nil ? [] : pending
        if s != nil { pending = [] }
        lock.unlock()
        ops.forEach { apply($0, to: s!) }
    }

    /// From now on, ops are dropped (the pane is elsewhere, or gone). Returns the stream it held, for
    /// a last `kill()` or `detach()` (the stream outlives its own flush, #116).
    @discardableResult
    func drop() -> DaemonPaneStream? {
        lock.withLock {
            let s = stream
            dropping = true; stream = nil; pending = []
            return s
        }
    }

    var current: DaemonPaneStream? { lock.withLock { stream } }

    func send(input: Data) { perform(.input(input)) }
    func resize(_ s: DaemonGridSize) { perform(.resize(s)) }
    func setTheme(_ t: DaemonTheme) { perform(.theme(t)) }
    func setView(_ v: DaemonViewState) { perform(.view(v)) }

    private func perform(_ op: Op) {
        lock.lock()
        guard !dropping else { lock.unlock(); return }
        guard let s = stream else { pending.append(op); lock.unlock(); return }
        lock.unlock()
        apply(op, to: s)
    }

    private func apply(_ op: Op, to s: DaemonPaneStream) {
        switch op {
        case .input(let d): s.send(input: d)
        case .resize(let g): s.resize(g)
        case .theme(let t): s.setTheme(t)
        case .view(let v): s.setViewState(v)
        }
    }
}

/// One daemon pane, from attach until it's killed or detached. Main thread, except what its
/// stream handler does on `queue` (feeding the surface, pushing process info).
final class DaemonPaneSession {
    enum State: Equatable {
        /// Restored out of view (#117, lazy attach): no connection, no surface. The pane is a
        /// placeholder showing `info` until the layout first shows it (`wake`).
        case deferred
        /// Attached and streaming (or about to: `bind` starts the stream).
        case attached
        /// Another client attached to it (`replaced`): shown as elsewhere, never fought over.
        case elsewhere
        /// The daemon went away: its program is gone.
        case lost
        /// Killed or detached by us; the session is finished.
        case finished
    }

    let id: Int
    let waitAfterCommand: Bool
    /// The daemon it lives in (#118).
    let daemon: DaemonEndpoint
    private(set) var io: RemoteSurfaceIO
    private(set) weak var pane: Pane?
    private(set) var state: State = .attached
    /// The child exited (the daemon drew its exit screen); closing just forgets the record.
    private(set) var exited = false
    /// Bumped by every (re)attach: callbacks from an older stream are ignored.
    private var generation = 0
    private var attachment: DaemonAttachment?
    let slot = DaemonStreamSlot()
    private let queue: DispatchQueue
    /// Self-test: resyncs done (`overflow` → a new surface from a fresh snapshot).
    private(set) var resyncs = 0
    /// What happened while no app was attached (#116), from the attach reply; replayed once the
    /// pane exists (`bind`) and the stream starts.
    private var away: DaemonAwayReport?
    /// What the daemon's `list` said about a deferred pane (#117): the placeholder's title, cwd,
    /// marks, and its busy and process answers. Nil for a pane attached at once.
    private(set) var info: DaemonPaneInfo?

    init(id: Int, waitAfterCommand: Bool, attachment: DaemonAttachment, daemon: DaemonEndpoint) {
        self.id = id
        self.waitAfterCommand = waitAfterCommand
        self.daemon = daemon
        self.attachment = attachment
        away = attachment.away
        queue = DispatchQueue(label: "dealer.persist.pane.\(id)")
        io = RemoteSurfaceIO(initialSnapshot: Self.surfaceSnapshot(attachment))
        wire(io)
    }

    /// What a surface is created from: the GHOSTSNP snapshot, or nothing for a VT attach (#118),
    /// whose screen is fed as output when the stream starts.
    private static func surfaceSnapshot(_ a: DaemonAttachment) -> Data? { a.format == .snapshot ? a.snapshot : nil }

    /// A deferred session (#117): attaches only when its pane is first shown (`wake`). `io` is a
    /// stand-in until then; nothing creates a surface from it.
    init(id: Int, waitAfterCommand: Bool, deferred info: DaemonPaneInfo, daemon: DaemonEndpoint) {
        self.id = id
        self.waitAfterCommand = waitAfterCommand
        self.daemon = daemon
        self.info = info
        state = .deferred
        exited = info.exit != nil
        queue = DispatchQueue(label: "dealer.persist.pane.\(id)")
        io = RemoteSurfaceIO()
    }

    /// `info`, fresh from the daemon while the pane is a placeholder (a close question asks long
    /// after the restore): nil once the daemon no longer has the pane.
    var currentInfo: DaemonPaneInfo? {
        guard state == .deferred else { return info }
        if let all = PersistentPanes.shared.cachedList(daemon) { info = all[UInt64(id)] }
        return info
    }

    private func wire(_ io: RemoteSurfaceIO) {
        io.waitAfterCommand = waitAfterCommand
        let slot = self.slot
        io.onWrite = { slot.send(input: $0) }
        io.onResize = { [weak self] s in
            let g = DaemonGridSize(cols: s.columns, rows: s.rows, widthPx: s.widthPx, heightPx: s.heightPx)
            slot.resize(g)
            DispatchQueue.main.async { self?.surfaceResized(g) }
        }
        io.onViewState = { focused, visible in slot.setView(DaemonViewState(focused: focused, visible: visible)) }
    }

    /// The pane exists (its surface was made from `io`): start the stream, then replay what
    /// happened while it was detached. The one place a pane's stream first starts. A deferred
    /// session's pane (#117) is a placeholder: its first `bind` only links the two and shows the
    /// daemon's metadata, and `wake` binds again once attached, which starts and replays.
    func bind(_ pane: Pane) {
        self.pane = pane
        pane.daemon = self
        if state == .deferred {
            pane.surface.onFirstShow = { [weak self] in self?.wake() }
            showPlaceholder(pane)
            return
        }
        if attachment?.format == .vt {
            // VT (#118) must be parsed at the grid it was formatted at (its cursor positions count
            // from the screen's top), and a new surface's terminal takes its laid-out grid only
            // after a coalesced resize. So wait for that resize (`onResize` at the view's grid), or
            // half a second when none comes (the grid was right from the start).
            vtWaiting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.vtWaiting else { return }
                self.startVT(at: self.grid)
            }
        } else {
            start()
            replayAway(fresh: true)
        }
    }

    /// Set from `bind` until a VT attach starts its stream.
    private var vtWaiting = false

    /// The surface's terminal resized (main thread): a VT attach waiting for its grid can start.
    private func surfaceResized(_ g: DaemonGridSize) {
        guard vtWaiting, let now = grid, now.cols == g.cols, now.rows == g.rows else { return }
        startVT(at: g)
    }

    /// Starts a VT attach at the surface's grid: when it isn't the one the screen was formatted
    /// at, attaches again at it first (nothing was fed yet).
    private func startVT(at g: DaemonGridSize?) {
        vtWaiting = false
        guard state == .attached, let a = attachment else { return }
        if let g, g.cols != a.size.cols || g.rows != a.size.rows,
           let again = try? PersistentPanes.shared.attachConnection(id: id, size: g, daemon: daemon) {
            attachment = again
            if away == nil { away = again.away }  // anything that came in between
        }
        start()
        replayAway(fresh: true)
    }

    /// Hands the attach reply's away report to `AwayReplay` (#116): the CLI's journal in order,
    /// then the bells and notifications, then (for a new `Pane`, `fresh`) the current progress and
    /// program status. A resync's pane already has those.
    private func replayAway(fresh: Bool) {
        guard let report = away, let pane else { return }
        away = nil
        AwayReplay.replay(report, on: pane, fresh: fresh)
    }

    /// Lazy attach (#117): the placeholder was shown (or something needs its terminal). Attaches
    /// at the daemon's grid, makes the surface from the snapshot in the same view, and binds.
    func wake() {
        guard state == .deferred, let pane else { return }
        let size = info?.size ?? DaemonGridSize(cols: 80, rows: 24)
        do {
            let a = try PersistentPanes.shared.attachConnection(id: id, size: size, daemon: daemon)
            let next = RemoteSurfaceIO(initialSnapshot: Self.surfaceSnapshot(a))
            wire(next)
            io = next
            attachment = a
            away = a.away
            state = .attached
            pane.surface.attachDeferred(next)
            bind(pane)
        } catch {
            NSLog("Dealer: couldn't attach pane \(id) on first show: \(PersistentPanes.describe(error))")
            state = .lost
            exited = true
            PersistentPanes.shared.forget(self)
            if let e = error as? DaemonError, e.code == "exited" {
                // It ended while out of view, and the daemon kept only its exit record: forget that.
                PersistentPanes.shared.killDetached(id, daemon: daemon)
                let code = e.exit.map { " (exit code \($0.exitCode))" } ?? ""
                pane.surface.showPlaceholderMessage("This pane's program ended while it was out of view\(code).")
            } else {
                PersistentPanes.shared.noteDaemonLost()
                pane.surface.showPlaceholderMessage("Dealer couldn't reconnect to this pane's program: \(PersistentPanes.describe(error)).")
            }
        }
    }

    /// The placeholder shows what the daemon knows: its title and cwd at once, and its marks
    /// (OSC 9;4 progress and OSC 7501 records) once the pane is in a window.
    private func showPlaceholder(_ pane: Pane) {
        guard let info else { return }
        if !info.pwd.isEmpty { pane.surface.pwd = info.pwd }
        if !info.title.isEmpty {
            pane.shellTitle = Pane.terminalTitle(info.title)
            pane.titleSaysClaudeWorking = Pane.claudeWorkingPrefixes.contains { info.title.hasPrefix($0) }
        }
        DispatchQueue.main.async { [weak pane] in
            guard let pane else { return }
            Self.applyMarks(info, to: pane)
            // Journal entries, bells or notifications from while Dealer was closed (#116) come
            // with the attach, so a pane that has some attaches now, still hidden, for its marks.
            if (info.pending ?? 0) > 0, pane.surface.isPlaceholder { _ = pane.surface.liveSurface }
        }
    }

    /// The daemon's progress and program-status records as the pane's own (the same paths as the
    /// ghostty actions take), so its tab, sidebar row and attention show them while it's hidden.
    static func applyMarks(_ info: DaemonPaneInfo, to pane: Pane) {
        let records = info.programStatus.compactMap(Self.report)
        for r in records {
            _ = pane.programStatus.apply(r)
            if r.state == .working || r.state == .blocked { pane.programReporter = info.process.foregroundPID }
        }
        if !records.isEmpty { ProgramStatus.update(pane, event: "daemon:restore") }
        if let p = info.progress, !pane.programStatus.inUse {
            let active = p.state != "remove" && p.state != "error"
            let percent = p.state == "set" ? p.percent.map { min(max($0, 0), 100) } : nil
            if ProgressSource.note(pane, active: active, percent: percent, foreground: info.process.foregroundPID) {
                AppDelegate.shared.windowControllers.first { $0.locate(pane) != nil }?.refreshChrome()
            }
        }
    }

    /// One of the daemon's decoded OSC 7501 records as a report (the daemon's terminal parsed and
    /// validated it; its empty strings are absent fields).
    static func report(_ r: DaemonProgramStatus) -> ProgramStatus.Report? {
        guard let state = ProgramStatus.State(rawValue: r.state), state != .clear else { return nil }
        var rep = ProgramStatus.Report(state: state)
        rep.id = r.id.isEmpty ? nil : r.id
        rep.kind = state == .blocked ? ProgramStatus.Kind(rawValue: r.kind) : nil
        rep.progress = state == .working || state == .blocked ? r.progress : nil
        rep.app = r.app.isEmpty ? nil : r.app
        rep.title = r.title.isEmpty ? nil : r.title
        rep.msg = r.message.isEmpty ? nil : r.message
        return rep
    }

    private func start() {
        guard let a = attachment else { return }
        attachment = nil
        // VT goes in as the first output, ahead of the stream's (both feed `inbound` in order).
        if a.format == .vt { io.feed(a.snapshot) }
        generation += 1
        let gen = generation
        let io = self.io
        let handler = DaemonPaneStreamHandler(
            output: { io.feed($0) },
            event: { [weak self] e in
                switch e {
                case .process(let p):
                    io.setProcessInfo(pid: UInt64(max(p.foregroundPID, 0)), ttyName: p.tty)
                case .exited(let x):
                    io.exited(status: x.exitCode, runtimeMs: x.runtimeMs)
                    DispatchQueue.main.async { if self?.generation == gen { self?.exited = true } }
                case .overflow:
                    DispatchQueue.main.async { if self?.generation == gen { self?.resync() } }
                case .replaced:
                    DispatchQueue.main.async { if self?.generation == gen { self?.becomeElsewhere() } }
                case .resized, .title, .pwd, .progress, .programStatus:
                    // The surface parses the same bytes: title, pwd, 9;4 and 7501 reach it as
                    // ghostty actions. These events are for clients without a surface (#116, #117).
                    break
                }
            },
            closed: { [weak self] reason in
                DispatchQueue.main.async { self?.streamClosed(reason, generation: gen) }
            })
        slot.set(a.start(queue: queue, handler: handler))
    }

    /// The current terminal grid, for an attach that must snapshot at it (#109).
    var grid: DaemonGridSize? { pane?.surface.daemonGrid }

    /// `overflow`: the daemon cut us off for being too far behind. A fresh attach at the pane's
    /// grid gives a new snapshot; the surface is recreated from it (decided in #109: no hot-swap).
    func resync() {
        guard state == .attached, let pane else { return }
        slot.set(nil)
        do {
            let a = try PersistentPanes.shared.attachConnection(id: id, size: grid ?? DaemonGridSize(cols: 80, rows: 24), daemon: daemon)
            let next = RemoteSurfaceIO(initialSnapshot: Self.surfaceSnapshot(a))
            wire(next)
            io = next
            attachment = a
            away = a.away
            pane.surface.replaceRemote(with: next)
            start()
            replayAway(fresh: false)
            resyncs += 1
        } catch {
            NSLog("Dealer: couldn't reattach pane \(id) after an overflow: \(error)")
            lose()
        }
    }

    private func becomeElsewhere() {
        guard state == .attached else { return }
        state = .elsewhere
        slot.drop()
        // Shown locally only (fed to this surface, never to the program): the pane stays as it
        // was, minus input. Closing it here doesn't kill it.
        io.feed(Data("\r\n\u{1b}[0;2m[Dealer: this pane was opened somewhere else. Its program goes on there; close it here.]\u{1b}[0m\r\n".utf8))
        io.setProcessInfo(pid: 0, ttyName: "")
        PersistentPanes.shared.forget(self)
    }

    private func streamClosed(_ reason: DaemonStreamClose, generation gen: Int) {
        guard gen == generation, state == .attached else { return }
        switch reason {
        case .detached: return
        case .daemonClosed, .error:
            // Not a resync (`overflow` comes first) or a takeover (`replaced`): the daemon is gone,
            // and the program with it. A key closes the pane, like a failed launch.
            lose()
        }
    }

    private func lose() {
        guard state == .attached else { return }
        state = .lost
        slot.drop()
        if !exited {
            io.feed(Data("\r\n\u{1b}[0;2m[Dealer: lost the connection to dealer-daemon; this pane's program has ended.]\u{1b}[0m\r\n".utf8))
            io.exited(status: 1, runtimeMs: 0)
            exited = true
        }
        io.setProcessInfo(pid: 0, ttyName: "")
        PersistentPanes.shared.forget(self)
        if daemon.generation == PersistentPanes.shared.generation { PersistentPanes.shared.noteDaemonLost() }
    }

    /// The pane was closed: kill its program (SIGHUP to its process group) or forget its exit record.
    func kill() {
        if state == .deferred {
            state = .finished
            PersistentPanes.shared.killDetached(id, daemon: daemon)
            return
        }
        guard state == .attached else { return }
        state = .finished
        if let s = slot.drop() {
            s.kill()  // goes out even though the stream is dropped now (#116's client fix)
        } else {
            PersistentPanes.shared.killDetached(id, daemon: daemon)
        }
        attachment = nil
    }

    /// Quit, or the self-test's in-process relaunch: the program keeps running in the daemon.
    func detach() {
        if state == .deferred { state = .finished; return }  // never attached: nothing to tell the daemon
        guard state == .attached else { return }
        state = .finished
        slot.drop()?.detach()
        attachment = nil
    }

    var snapshot: DaemonPaneSnapshot? {
        state == .attached || state == .elsewhere || state == .deferred
            ? DaemonPaneSnapshot(id: UInt64(id), waitAfterCommand: waitAfterCommand ? true : nil,
                                 generation: daemon.generation.token) : nil
    }
}

final class PersistentPanes {
    static let shared = PersistentPanes()
    /// Posted when `problem` changes (the banner follows it).
    static let didChange = Notification.Name("DealerPersistentPanesDidChange")

    /// The daemon directory: the user's (`DaemonPaths.standard()`, or `DEALER_DAEMON_DIR`), or a
    /// fresh temp one in self-test and demo mode, which never touch the user's daemons. Every
    /// generation's daemon lives in it (#118); `paths` is the app's own generation's.
    lazy var directory: String = (SelfTest.enabled ? DaemonPaths.temporary(tag: "app", generation: generation)
                                                   : DaemonPaths.standard(generation: generation)).directory
    var paths: DaemonPaths { DaemonPaths(directory: directory, generation: generation) }

    /// The protocol versions this app speaks and the libghostty it links, which make its
    /// generation (#118). Self-test seams: a step poses as another build by setting them (its
    /// own daemon is then started posing as the same, `spawnArguments`).
    var versions: [UInt32] = DaemonWire.supportedVersions
    lazy var versionString: String = GhosttyVersion.linked
    var generation: DaemonGeneration {
        DaemonGeneration(protocolVersion: versions.max() ?? DaemonWire.protocolVersion, versionString: versionString)
    }
    var ownEndpoint: DaemonEndpoint { DaemonEndpoint(generation: generation, format: .snapshot) }
    /// A test pose reaches the app's own daemon too, so it names its socket as the app expects.
    private var spawnArguments: [String] {
        guard versions != DaemonWire.supportedVersions || versionString != GhosttyVersion.linked else { return [] }
        return ["--test-protocol-versions", versions.map(String.init).joined(separator: ","), "--test-version-string", versionString]
    }
    /// Self-test seam: another dealer-daemon (or none, for the fallback).
    var executableOverride: String?
    var executable: String {
        executableOverride ?? (Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("dealer-daemon").path ?? "")
    }

    private var control: DaemonConnection?
    /// A daemon this process started, nil when it found one running. In self-test mode it's our
    /// child (`--exit-with-client`), reaped by `stopForTest`.
    private(set) var spawnedPID: pid_t?
    /// Why persistent panes are off for this launch (the daemon couldn't be started or reached):
    /// new panes are local, and the banner says so. Nil when fine.
    private(set) var problem: String?
    var bannerDismissed = false
    /// Live sessions by pane id.
    private(set) var sessions: [Int: DaemonPaneSession] = [:]
    /// ⌘Q accepted: windows going away now detach, they don't kill.
    var quitting = false
    private var sweepQueued = false

    // Restore state, from `prepareRestore` until the launch's restore and recovery are done.
    private var known: [UInt64: (DaemonPaneInfo, DaemonEndpoint)] = [:]
    private var claimed: Set<UInt64> = []
    /// Older generations' daemons found by `prepareRestore` (#118), until `orphans()`.
    private var others: [DaemonGeneration: DaemonConnection] = [:]

    var hasDaemonPanes: Bool { !sessions.isEmpty }
    /// Whether session.json is saved on change (`SessionAutosave`): shells now outlive a crash.
    var savesOnChange: Bool { Settings.keepPanesRunning || hasDaemonPanes }

    // MARK: The daemon

    /// The control connection, connecting (and with `spawn`, starting the daemon) when there is
    /// none. Nil when that fails; with `spawn` the failure becomes `problem`.
    func connection(spawn: Bool) -> DaemonConnection? {
        if let control { return control }
        guard problem == nil else { return nil }
        do {
            let c: DaemonConnection
            if spawn {
                var pid: pid_t = 0
                c = try DaemonLauncher.connectOrSpawn(
                    executable: executable, paths: paths, client: "Dealer", exitWithClient: SelfTest.enabled,
                    extraArguments: spawnArguments,
                    logPath: SelfTest.enabled ? paths.directory + ".log" : nil, timeout: 5, versions: versions, spawned: &pid)
                if pid != 0 {
                    spawnedPID = pid
                    if !SelfTest.enabled { reapWhenDone(pid) }
                }
            } else {
                c = try DaemonConnection(socket: paths.socket, client: "Dealer", timeout: 5, versions: versions)
            }
            // #118: the socket is named after our generation, so the daemon there must be of it.
            // (Older generations' daemons are reached through `scanOtherGenerations`.)
            guard c.welcome.daemonGeneration == generation else {
                c.close()
                throw DaemonError("generation", "the daemon at \(paths.socket) is generation \(c.welcome.daemonGeneration), not \(generation)")
            }
            control = c
            return c
        } catch {
            if spawn { fail("dealer-daemon couldn't be started or reached (\(Self.describe(error)))") }
            return nil
        }
    }

    /// The daemon we started is our child: when it exits while we run (idle, `dealer daemon stop`)
    /// it's reaped, not left a zombie until we quit. (Self-test daemons: `stopForTest` reaps.)
    private var reaper: DispatchSourceProcess?
    private func reapWhenDone(_ pid: pid_t) {
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            var st: Int32 = 0
            waitpid(pid, &st, WNOHANG)
            self?.reaper?.cancel()
            self?.reaper = nil
        }
        reaper = src
        src.resume()
        // It may have exited before the source was armed.
        var st: Int32 = 0
        if waitpid(pid, &st, WNOHANG) == pid { src.cancel(); reaper = nil }
    }

    /// A new connection attached to `id` at `size` in `daemon` (the app's own by default): the
    /// snapshot (or VT, #118) is in hand, the stream not started.
    func attachConnection(id: Int, size: DaemonGridSize, daemon: DaemonEndpoint? = nil) throws -> DaemonAttachment {
        let d = daemon ?? ownEndpoint
        let c = try DaemonConnection(socket: paths.with(d.generation).socket, client: "Dealer", timeout: 5, versions: versions)
        return try c.attach(pane: UInt64(id), size: size, view: DaemonViewState(focused: false, visible: false),
                            theme: Self.theme(), format: d.format)
    }

    private func fail(_ why: String) {
        NSLog("Dealer: persistent panes are off for this launch: \(why)")
        control?.close()
        control = nil
        problem = why
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// A stream found the daemon gone. New panes then try to reach it again (and fall back).
    func noteDaemonLost() {
        control?.close()
        control = nil
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case DaemonProtocolError.system(let what, let code): return "\(what): \(String(cString: strerror(code)))"
        default: return "\(error)"
        }
    }

    /// A fresh daemon id, never one a local pane of this process has: when the daemon's counter
    /// is behind `Pane.nextID` it's advanced past it first. Local ids are then kept above it.
    private func allocateID(_ c: DaemonConnection) throws -> Int {
        guard var id = try c.allocateIDs(1).first.map(Int.init) else { throw DaemonProtocolError.malformed("no id") }
        while id < Pane.nextID {
            guard let last = try c.allocateIDs(min(Pane.nextID - id, 1024)).last else { throw DaemonProtocolError.malformed("no id") }
            id = Int(last)
        }
        Pane.reserveIDs(through: id)
        return id
    }

    // MARK: New panes

    /// A new daemon pane for `makePane`, or nil for a local one: the setting is off, the daemon is
    /// unavailable this launch (the banner says so), or this spawn failed.
    func newPane(workingDirectory: String?, command: String?, input: String?, retry: Bool = true) -> DaemonPaneSession? {
        guard Settings.keepPanesRunning, let c = connection(spawn: true) else { return nil }
        var spawned: Int?
        do {
            let id = try allocateID(c)
            // The same plan a local pane would run (Pane.childEnvironment, #32's cwd), with the
            // daemon's id as DEALER_PANE_ID.
            guard let plan = LaunchPlan.forPane(id: id, workingDirectory: workingDirectory, command: command, input: input) else {
                throw DaemonError("internal", "libghostty made no launch plan")
            }
            // The pane's own daemon, for the CLI's fallback while Dealer is closed (#116). Daemon
            // panes only: the app scrubs it from its own environment (`InheritedEnvironment`).
            var daemonPlan = plan.daemonPlan
            daemonPlan.env.removeAll { $0.hasPrefix("DEALER_DAEMON_SOCKET=") }
            daemonPlan.env.append("DEALER_DAEMON_SOCKET=\(paths.socket)")
            // A new surface starts at 800x600 and is sized by the first layout; the daemon's grid
            // follows from its first resize (coalesced, #109).
            let size = DaemonGridSize(cols: 80, rows: 24)
            try c.spawn(id: UInt64(id), plan: daemonPlan, terminal: Self.terminalConfig(size: size))
            spawned = id
            let a = try attachConnection(id: id, size: size)
            let s = DaemonPaneSession(id: id, waitAfterCommand: plan.waitAfterCommand, attachment: a, daemon: ownEndpoint)
            sessions[id] = s
            return s
        } catch {
            if let spawned { try? c.kill(UInt64(spawned)) }
            NSLog("Dealer: couldn't start a persistent pane: \(Self.describe(error))")
            guard error is DaemonProtocolError else { return nil }  // this spawn failed; the daemon is fine
            // The connection broke (the daemon exited or was killed): reconnect, starting it again,
            // once. A second failure turns persistent panes off for this launch.
            noteDaemonLost()
            if retry { return newPane(workingDirectory: workingDirectory, command: command, input: input, retry: false) }
            fail("dealer-daemon stopped answering (\(Self.describe(error)))")
            return nil
        }
    }

    // MARK: Restore

    /// Before windows are restored: connects when the setting is on (starting the daemon) or the
    /// session names daemon panes (connecting only: with the setting off nothing new is started),
    /// lists the daemon's panes, and keeps local ids above every daemon id. Then the same for
    /// every older generation's daemon still in the directory (#118), whose panes are restored
    /// and recovered like the app's own; nothing new ever goes there.
    func prepareRestore(_ session: SessionSnapshot?) {
        let named = session?.windows.flatMap(\.daemonPanes).map(\.id) ?? []
        known = [:]
        claimed = []
        named.forEach { Pane.reserveIDs(through: Int($0)) }
        guard Settings.keepPanesRunning || !named.isEmpty else { return }
        if let c = connection(spawn: Settings.keepPanesRunning) {
            do {
                for p in try c.list() { known[p.id] = (p, ownEndpoint) }
                Pane.reserveIDs(through: Int(try c.status().lastPaneID))
            } catch {
                NSLog("Dealer: couldn't list dealer-daemon's panes: \(Self.describe(error))")
            }
        }
        scanOtherGenerations()
    }

    /// Connects to every other generation's daemon in the directory and lists its panes into
    /// `known`. Kept until `orphans()`: an old daemon exits once it has no panes and no clients.
    private func scanOtherGenerations() {
        for socket in paths.generationSockets() where socket != paths.socket {
            let c: DaemonConnection
            do { c = try DaemonConnection(socket: socket, client: "Dealer", timeout: 3, versions: versions) } catch {
                // A stale socket (that daemon is gone), or one that shares no protocol version
                // with us: its panes stay where they are.
                if case DaemonProtocolError.rejected(let r) = error {
                    NSLog("Dealer: the daemon at \(socket) refused us (\(r.reason): \(r.message)); its panes stay there")
                }
                continue
            }
            let gen = c.welcome.daemonGeneration
            let format: DaemonAttachFormat
            if generation.readsSnapshots(of: gen) {
                format = .snapshot
            } else if c.welcome.has(DaemonCapability.attachVT) {
                format = .vt
            } else {
                NSLog("Dealer: the generation \(gen) daemon at \(socket) can't send VT; its panes stay there")
                c.close()
                continue
            }
            guard gen != generation, others[gen] == nil else { c.close(); continue }
            do {
                let endpoint = DaemonEndpoint(generation: gen, format: format)
                for p in try c.list() where known[p.id] == nil { known[p.id] = (p, endpoint) }
                Pane.reserveIDs(through: Int(try c.status().lastPaneID))
                others[gen] = c
                NSLog("Dealer: found a generation \(gen) daemon (pid \(c.welcome.daemonPID)); attaching its panes with \(format == .vt ? "VT" : "snapshots")")
            } catch {
                c.close()
            }
        }
    }

    /// The connection a restore step uses for `daemon`: the control connection, or the scan's.
    private func restoreConnection(_ daemon: DaemonEndpoint) -> DaemonConnection? {
        daemon.generation == generation ? connection(spawn: false) : others[daemon.generation]
    }

    /// A session pane to reattach, or nil to start a fresh shell instead (gone, exited, or open
    /// somewhere else). An exit record is forgotten here: the fresh shell replaces it.
    /// The session is deferred (#117, lazy attach): nothing is attached or decoded until the pane
    /// is first shown, so the panes the restored windows show attach in their first layout, and
    /// hidden ones (other workspaces, background tabs, Recovered) stay placeholders.
    func restore(_ record: DaemonPaneSnapshot) -> DaemonPaneSession? {
        claimed.insert(record.id)
        guard let (info, daemon) = known[record.id], let c = restoreConnection(daemon) else { return nil }
        if info.attached { return nil }  // another Dealer has it: don't fight over it
        let wait = record.waitAfterCommand ?? false
        // Without wait-after-command the daemon keeps only an exit record (attach would refuse).
        if let exit = info.exit, !wait {
            // Its program ended while Dealer was closed (#116): a fresh shell takes its place.
            NotificationLog.decision(pane: nil, event: "away:exited", outcome: "ignored",
                                     reason: "pane \(record.id)'s program exited with status \(exit.exitCode) while Dealer was closed; it restarts as a fresh shell")
            try? c.kill(record.id)
            return nil
        }
        let s = DaemonPaneSession(id: Int(record.id), waitAfterCommand: wait, deferred: info, daemon: daemon)
        Pane.reserveIDs(through: s.id)
        sessions[s.id] = s
        return s
    }

    /// A daemon's panes by id, at most 0.5 s old (placeholders' busy checks run in loops), or nil
    /// when it can't be reached. An older generation's daemon (#118) gets a short connection.
    func cachedList(_ daemon: DaemonEndpoint) -> [UInt64: DaemonPaneInfo]? {
        let key = daemon.generation.token
        if let c = listCache[key], Date().timeIntervalSince(c.at) < 0.5 { return c.panes }
        let all: [DaemonPaneInfo]?
        if daemon.generation == generation {
            all = try? connection(spawn: false)?.list()
        } else if let c = others[daemon.generation] {
            all = try? c.list()
        } else {
            let c = try? DaemonConnection(socket: paths.with(daemon.generation).socket, client: "Dealer", timeout: 3, versions: versions)
            defer { c?.close() }
            all = try? c?.list()
        }
        guard let all else { return nil }
        let panes = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        listCache[key] = (Date(), panes)
        return panes
    }
    private var listCache: [String: (at: Date, panes: [UInt64: DaemonPaneInfo])] = [:]

    /// Self-test and diagnostics: sessions still waiting to be shown.
    var deferredCount: Int { sessions.values.filter { $0.state == .deferred }.count }

    /// After the windows are restored: the daemons' panes that no window named, attached (not
    /// open elsewhere), and still showing something. #116 may want the bare exit records too.
    /// Closes the older generations' connections: from here on their daemons only serve the
    /// panes' own streams, and exit after the last one closes.
    func orphans() -> [DaemonPaneSession] {
        defer {
            known = [:]
            claimed = []
            others.values.forEach { $0.close() }
            others = [:]
        }
        let ids = known.values.map(\.0).filter { !claimed.contains($0.id) && !$0.attached && !($0.exit != nil && $0.pid == 0) }
            .map(\.id).sorted()
        return ids.compactMap { id in restore(DaemonPaneSnapshot(id: id)) }
    }

    // MARK: Closing, quitting

    /// The user closed these panes (or their tab, workspace or window): kill their programs.
    func closing(_ panes: [Pane]) {
        guard !quitting else { return }
        for p in panes { if let s = p.daemon { s.kill(); forget(s) } }
    }

    func forget(_ s: DaemonPaneSession) {
        if sessions[s.id] === s { sessions[s.id] = nil }
    }

    /// Kills a pane without a stream (the stream was cut, between attaches). In an older
    /// generation's daemon over a connection of its own (#118), so none is kept open there.
    func killDetached(_ id: Int, daemon: DaemonEndpoint? = nil) {
        guard let d = daemon, d.generation != generation else {
            try? connection(spawn: false)?.kill(UInt64(id))
            return
        }
        if let c = others[d.generation] { try? c.kill(UInt64(id)); return }
        try? DaemonConnection(socket: paths.with(d.generation).socket, client: "Dealer", timeout: 3, versions: versions).kill(UInt64(id))
    }

    /// The safety net after structural changes: a session whose pane is in no open window was
    /// closed by a path that didn't say so. Deferred, so a move between windows is never caught
    /// half done; never while quitting.
    func sweepSoon() {
        guard !sessions.isEmpty, !sweepQueued else { return }
        sweepQueued = true
        DispatchQueue.main.async { [self] in
            sweepQueued = false
            guard !quitting else { return }
            let open = Set(Pane.all.map { ObjectIdentifier($0.1) })
            for s in Array(sessions.values) where s.pane.map({ !open.contains(ObjectIdentifier($0)) }) ?? true {
                s.kill()
                forget(s)
            }
        }
    }

    /// ⌘Q (and the self-test's in-process relaunch): every daemon pane keeps running.
    func detachAll() {
        for s in sessions.values { s.detach() }
        sessions = [:]
    }

    /// Self-test teardown: kills our daemon panes and stops the daemon we started (our child,
    /// `--exit-with-client`), and resets for the next section.
    func stopForTest() -> String? {
        for s in Array(sessions.values) { s.kill(); forget(s) }
        control?.close()
        control = nil
        others.values.forEach { $0.close() }
        others = [:]
        problem = nil
        bannerDismissed = false
        executableOverride = nil
        versions = DaemonWire.supportedVersions
        versionString = GhosttyVersion.linked
        var trouble: String?
        if let pid = spawnedPID {
            var st: Int32 = 0
            if !SelfTest.waitUntil(timeout: 8, { waitpid(pid, &st, WNOHANG) == pid }) {
                trouble = "dealer-daemon \(pid) didn't exit with its client; killed it"
                Darwin.kill(pid, SIGKILL)
                _ = SelfTest.waitUntil(timeout: 3) { waitpid(pid, &st, WNOHANG) == pid }
            }
            spawnedPID = nil
        }
        try? FileManager.default.removeItem(atPath: directory)
        if SelfTest.env("SELFTEST_DAEMON_DEBUG") == nil { try? FileManager.default.removeItem(atPath: directory + ".log") }
        directory = DaemonPaths.temporary(tag: "app", generation: generation).directory
        NotificationCenter.default.post(name: Self.didChange, object: nil)
        return trouble
    }

    /// The daemon's control connection, if connected (main thread; its calls are synchronous):
    /// for self-test steps and control-socket commands about the daemon (#117).
    var daemonControl: DaemonConnection? { control }

    /// Self-test: pretend the daemon can't be started (`executableOverride` already points nowhere).
    func resetProblemForTest() { problem = nil; bannerDismissed = false; control?.close(); control = nil }

    // MARK: What the daemon's terminal must match (#108, #109, #114)

    /// The app's colors for the daemon's query answers (OSC 4/10/11, DSR ?996). Pushed live on
    /// every theme change (`Theme.didChange`).
    static func theme() -> DaemonTheme {
        func rgb(_ c: NSColor) -> DaemonRGB? {
            guard let s = c.usingColorSpace(.sRGB) else { return nil }
            func b(_ v: CGFloat) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }
            return DaemonRGB(b(s.redComponent), b(s.greenComponent), b(s.blueComponent))
        }
        var palette: [DaemonRGB]?
        if let cfg = GhosttyRuntime.shared.config {
            var p = ghostty_config_palette_s()
            let key = "palette"
            if ghostty_config_get(cfg, &p, key, UInt(key.utf8.count)) {
                palette = withUnsafeBytes(of: &p.colors) { raw in
                    raw.bindMemory(to: ghostty_config_color_s.self).prefix(256).map { DaemonRGB($0.r, $0.g, $0.b) }
                }
            }
        }
        return DaemonTheme(foreground: rgb(Theme.foreground), background: rgb(Theme.background), cursor: nil,
                           palette: palette?.count == 256 ? palette : nil,
                           scheme: GhosttyRuntime.shared.colorScheme == GHOSTTY_COLOR_SCHEME_DARK ? .dark : .light)
    }

    /// How the daemon sets up the pane's headless terminal, from the ghostty config.
    /// `scrollback-limit` can't be read through the C API (a usize key), so the daemon keeps
    /// libghostty-vt's default; a restored surface applies the app's own limit to the snapshot (#109).
    static func terminalConfig(size: DaemonGridSize) -> DaemonTerminalConfig {
        let cfg = GhosttyRuntime.shared.config
        func string(_ key: String) -> String? {
            guard let cfg else { return nil }
            var v: UnsafePointer<CChar>?
            guard ghostty_config_get(cfg, &v, key, UInt(key.utf8.count)), let v else { return nil }
            return String(cString: v)
        }
        func bool(_ key: String) -> Bool? {
            guard let cfg else { return nil }
            var v = false
            return ghostty_config_get(cfg, &v, key, UInt(key.utf8.count)) ? v : nil
        }
        let grapheme = (string("grapheme-width-method") ?? "unicode") == "unicode"
        return DaemonTerminalConfig(
            size: size, scrollbackBytes: nil,
            modeDefaults: [DaemonModeDefault(mode: 2027, value: grapheme)],
            cursorStyle: string("cursor-style"), cursorBlink: bool("cursor-style-blink"),
            theme: theme(), view: DaemonViewState(focused: false, visible: false),
            xtversion: "ghostty \(GhosttyVersion.linked)",
            enquiryResponse: string("enquiry-response") ?? "",
            titleReport: bool("title-report") ?? false,
            clipboardWriteAllowed: string("clipboard-write") != "deny",
            terminfoName: string("term") ?? "xterm-ghostty")
    }

    private var themeObserver: NSObjectProtocol?

    /// Pushes theme changes to every attached pane. Called once at launch.
    func start() {
        themeObserver = NotificationCenter.default.addObserver(forName: Theme.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.sessions.isEmpty else { return }
                let t = Self.theme()
                // A deferred pane gets the theme with its attach.
                self.sessions.values.filter { $0.state != .deferred }.forEach { $0.slot.setTheme(t) }
            }
        }
    }
}

extension LaunchPlan {
    /// The protocol's copy, field for field (`surfaceID` stays behind: nothing reads it, #114).
    var daemonPlan: DaemonLaunchPlan {
        DaemonLaunchPlan(argv: argv, env: env, cwd: cwd, initialInput: input, waitAfterCommand: waitAfterCommand,
                         abnormalExitMs: abnormalExitMs, nofile: nofile.map { DaemonNofile(cur: $0.cur, max: $0.max) })
    }
}

extension SurfaceView {
    /// The terminal's grid now, as the daemon takes it (cells, and pixels).
    var daemonGrid: DaemonGridSize? {
        guard let surface else { return nil }
        let s = ghostty_surface_size(surface)
        guard s.columns > 0, s.rows > 0 else { return nil }
        return DaemonGridSize(cols: s.columns, rows: s.rows, widthPx: s.width_px, heightPx: s.height_px)
    }
}

extension WindowSnapshot {
    /// Every daemon pane this window's session names.
    var daemonPanes: [DaemonPaneSnapshot] {
        func panes(_ t: TreeSnapshot<PaneSnapshot>) -> [DaemonPaneSnapshot] {
            switch t {
            case .leaf(let p): return p.daemonPane.map { [$0] } ?? []
            case let .split(_, _, a, b): return panes(a) + panes(b)
            }
        }
        func decks(_ t: TreeSnapshot<DeckSnapshot>) -> [DaemonPaneSnapshot] {
            switch t {
            case .leaf(let d): return d.tabs.flatMap { panes($0.root) }
            case let .split(_, _, a, b): return decks(a) + decks(b)
            }
        }
        return allWorkspaces.flatMap { decks($0.root) }
    }
}

// MARK: - Save on change

/// With daemon panes, shells outlive a crash, so session.json is written (debounced) after
/// structural changes, not only on quit. Never in self-test mode, which neither reads nor writes it.
enum SessionAutosave {
    static let delay: TimeInterval = 2
    private static var timer: Timer?

    static func noteChange() {
        guard !SelfTest.enabled, PersistentPanes.shared.savesOnChange, !PersistentPanes.shared.quitting else { return }
        timer?.invalidate()
        let t = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                timer = nil
                guard !PersistentPanes.shared.quitting else { return }
                AppDelegate.shared.saveSession()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

// MARK: - The fallback banner

/// "Persistent panes are off for this launch": the daemon couldn't be started or reached, so new
/// panes are ordinary ones. Dismissible, like `GhosttyVersionBannerView`.
final class PersistentPanesBannerView: FlippedView, ThemeApplying {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let closeButton = NSButton(title: "Dismiss", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer?.cornerRadius = Theme.Metrics.overlayRadius
        layer?.borderWidth = 2
        label.font = Theme.Fonts.paneBar
        label.maximumNumberOfLines = 3
        applyTheme()
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.target = self
        closeButton.action = #selector(dismiss)
        [label, closeButton].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    func applyTheme() {
        layer?.backgroundColor = Theme.surface.cgColor
        layer?.borderColor = Theme.attentionWaiting.cgColor
        label.textColor = Theme.text
    }

    static var text: String? {
        PersistentPanes.shared.problem.map {
            "Panes won't keep running after you quit: \($0). New panes are ordinary panes for now; "
                + "relaunch Dealer to try again."
        }
    }

    var message: String { label.stringValue }

    func update() {
        label.stringValue = Self.text ?? ""
        isHidden = Self.text == nil || PersistentPanes.shared.bannerDismissed
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 10
        closeButton.frame = CGRect(x: bounds.width - pad - 70, y: pad, width: 70, height: 22)
        label.frame = CGRect(x: pad, y: pad, width: max(closeButton.frame.minX - 2 * pad, 0), height: bounds.height - 2 * pad)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    @objc func dismiss() {
        PersistentPanes.shared.bannerDismissed = true
        isHidden = true
    }
}

extension TerminalWindowController {
    var persistBanner: PersistentPanesBannerView? {
        contentView.subviews.lazy.compactMap { $0 as? PersistentPanesBannerView }.first
    }

    /// Called from `layoutSettingsBanner` (every layout pass), after the Ghostty banner, below it
    /// when both show. Creates the banner only when needed.
    func layoutPersistBanner() {
        guard PersistentPanesBannerView.text != nil || persistBanner != nil else { return }
        let banner = persistBanner ?? PersistentPanesBannerView()
        banner.update()
        guard !banner.isHidden else { return }
        let area = deckArea
        let w = min(area.width - 24, 640)
        let top = ghosttyBanner.flatMap { $0.isHidden ? nil : $0.frame.maxY } ?? area.minY
        banner.frame = CGRect(x: area.midX - w / 2, y: top + 12, width: w, height: 64)
        let above = contentView.subviews.drop { $0 !== banner }.dropFirst()
        if banner.superview !== contentView || above.contains(where: { !($0 is SettingsBannerView) }) {
            contentView.addSubview(banner, positioned: .above, relativeTo: nil)
        }
    }

    /// The daemon's panes no restored window named (after a crash, say), as tabs of one deck in a
    /// new "Recovered" workspace. The view stays where it is.
    func adoptRecovered(_ sessions: [DaemonPaneSession]) {
        guard !sessions.isEmpty else { return }
        let deck = Deck(colorIndex: 0)
        deck.tabs = sessions.map { s in Tab(root: Node(makePane(workingDirectory: nil, daemon: s))) }
        let ws = Workspace(root: Node(deck), name: "Recovered")
        insert(workspace: ws, at: workspaces.count)
        layoutNow()
        SessionAutosave.noteChange()
    }
}
