import AppKit
import GhosttyKit

/// The app's end of a remote surface (#113): a libghostty surface in GHOSTTY_SURFACE_IO_REMOTE
/// mode, whose program runs elsewhere (dealer-daemon, #114). The surface has no pty. What it
/// would write to one (keys, text, IME, mouse, paste, focus reports, clipboard replies) comes out
/// through `onWrite`, pty resizes through `onResize`; the program's output goes in through `feed`.
/// #115 connects one of these to each pane's daemon connection.
///
/// Rules from #108, which this class keeps so its callers don't have to:
/// - **`write_cb` never blocks.** It runs on the surface's termio thread while the feeder can be
///   inside `io_feed` waiting on a full termio mailbox; a write that waited on the daemon, while
///   the daemon waited on us to read its output, would deadlock all three. So writes and resizes
///   are buffered here and handed to `onWrite`/`onResize` on `outbound`, in the order the
///   terminal produced them (the socket must keep that order).
/// - **`io_feed` never runs on main** (libghostty may wait for main to drain its mailbox). Every
///   feed and the exit run on `inbound`, one at a time, in call order.
/// - **The feeder stops before `ghostty_surface_free`.** `SurfaceView` calls `detach()` first,
///   which waits out a running feed and drops later ones.
///
/// The surface gets no `command`, `env`, `working_directory` or `initial_input` (the daemon
/// spawns the program from a `LaunchPlan` and types its input once); `waitAfterCommand`, from the
/// same plan, decides whether the pane stays after `exited`.
final class RemoteSurfaceIO {
    struct Size: Equatable, CustomStringConvertible {
        var columns: UInt16, rows: UInt16, widthPx: UInt32, heightPx: UInt32
        var description: String { "\(columns)x\(rows) \(widthPx)x\(heightPx)px" }
    }

    /// Bytes for the program, as a pty write. Called on `outbound`, never main, never the termio
    /// thread; it may block (that only holds up later deliveries, not the terminal).
    var onWrite: ((Data) -> Void)?
    /// A pty resize (TIOCSWINSZ's values). Called on `outbound`, in order with `onWrite`.
    var onResize: ((Size) -> Void)?

    /// The surface's focus and visibility changed (focused, visible), as libghostty was told. Main
    /// thread. The daemon answers DSR ?998 and the 1004/2033 enables from them (#114).
    var onViewState: ((Bool, Bool) -> Void)?

    /// The plan's `waitAfterCommand`: whether the pane stays after `exited` (an abnormally short
    /// run always stays). Read when the surface is created.
    var waitAfterCommand = false

    /// GHOSTSNP bytes (libghostty-vt's snapshot, #109) the surface starts from, in place of an
    /// empty terminal; nil for none. Read once, when the surface is created, then released. Encode
    /// it at the pane's current grid: the first resize is then a no-op (see #109).
    private(set) var initialSnapshot: Data?

    let inbound = DispatchQueue(label: "dealer.remote-surface.in")
    let outbound = DispatchQueue(label: "dealer.remote-surface.out")

    /// Only touched on `inbound` (and by `configure`, before any feed can run).
    private var surface: ghostty_surface_t?
    private let lock = NSLock()
    private var pending: [Event] = []
    private var flushScheduled = false
    private var closed = false

    private enum Event { case write(Data), resize(Size) }

    init(initialSnapshot: Data? = nil) {
        self.initialSnapshot = initialSnapshot
    }

    // MARK: Inbound: daemon → surface

    /// The program's output. Any thread; parsed on `inbound`, in call order.
    func feed(_ bytes: Data) {
        inbound.async { [self] in feedNow(bytes) }
    }

    /// `feed`, then waits until the bytes are parsed (not drawn). For tests: on main it has
    /// `detach`'s caveat.
    func feedAndWait(_ bytes: Data) {
        inbound.sync { feedNow(bytes) }
    }

    /// The program exited: the surface marks itself exited (`ghostty_surface_process_exited`, the
    /// "any key closes" state) and closes unless `wait_after_command` or an abnormally short run
    /// keeps it. It writes nothing: the daemon draws the exit message as output. Ordered after
    /// every earlier `feed`.
    func exited(status: UInt32, runtimeMs: UInt64) {
        inbound.async { [self] in
            if let surface { ghostty_surface_io_exited(surface, status, runtimeMs) }
        }
    }

    /// The program's foreground process group and tty name, as the daemon sees them
    /// (`tcgetpgrp`/`ptsname` of its master), so `ghostty_surface_foreground_pid`/`tty_name`, and
    /// with them every busy check, `dealer list`, cwd and title fallback, work unchanged. Any
    /// thread; applied on main, where those getters run.
    func setProcessInfo(pid: UInt64, ttyName: String) {
        let apply = { [self] in
            guard let surface = mainSurface else { return }
            ttyName.withCString { ghostty_surface_io_set_process_info(surface, pid, $0) }
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func feedNow(_ bytes: Data) {
        guard let surface, !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { buf in
            ghostty_surface_io_feed(surface, buf.bindMemory(to: UInt8.self).baseAddress, buf.count)
        }
    }

    // MARK: Surface lifetime (SurfaceView)

    /// Main-thread copy of the surface, for `setProcessInfo`.
    private var mainSurface: ghostty_surface_t?

    /// Fills the remote fields of a surface config and runs `body` (ghostty_surface_new) while the
    /// snapshot bytes are valid. `self` must outlive the surface: `SurfaceView` holds it.
    func withConfig<T>(_ cfg: inout ghostty_surface_config_s,
                       _ body: (inout ghostty_surface_config_s) -> T) -> T {
        cfg.io_mode = GHOSTTY_SURFACE_IO_REMOTE
        cfg.io_userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.io_write_cb = { ud, ptr, len in
            guard let ud, let ptr, len > 0 else { return }
            Unmanaged<RemoteSurfaceIO>.fromOpaque(ud).takeUnretainedValue().enqueue(.write(Data(bytes: ptr, count: len)))
        }
        cfg.io_resize_cb = { ud, cols, rows, w, h in
            guard let ud else { return }
            Unmanaged<RemoteSurfaceIO>.fromOpaque(ud).takeUnretainedValue()
                .enqueue(.resize(Size(columns: cols, rows: rows, widthPx: w, heightPx: h)))
        }
        // The program is the daemon's: no command, env, directory or input here (the daemon
        // types the plan's input once).
        cfg.command = nil
        cfg.env_vars = nil
        cfg.env_var_count = 0
        cfg.working_directory = nil
        cfg.initial_input = nil
        cfg.wait_after_command = waitAfterCommand
        defer { initialSnapshot = nil }
        guard let snap = initialSnapshot, !snap.isEmpty else { return body(&cfg) }
        return snap.withUnsafeBytes { buf in
            cfg.initial_snapshot = buf.bindMemory(to: UInt8.self).baseAddress
            cfg.initial_snapshot_len = buf.count
            defer { cfg.initial_snapshot = nil; cfg.initial_snapshot_len = 0 }
            return body(&cfg)
        }
    }

    /// The surface exists: feeds reach it from now on.
    func attach(_ s: ghostty_surface_t?) {
        mainSurface = s
        inbound.sync { surface = s }
    }

    /// Before `ghostty_surface_free`: waits out a running feed, and later feeds, exits and
    /// deliveries do nothing. Like stock Ghostty joining a pty's read thread in
    /// `ghostty_surface_free`, this waits on main for a feed that could itself be waiting for main
    /// (libghostty's app mailbox holds 64 messages, and a full one blocks the parser until
    /// `ghostty_app_tick`), so the same rare stall applies.
    func detach() {
        mainSurface = nil
        inbound.sync { surface = nil }
        lock.withLock {
            closed = true
            pending.removeAll()
        }
    }

    // MARK: Outbound: surface → daemon (termio thread in, `outbound` out)

    private func enqueue(_ e: Event) {
        let schedule: Bool = lock.withLock {
            guard !closed else { return false }
            if case .write(let d) = e, case .write(var last)? = pending.last {
                last.append(d)
                pending[pending.count - 1] = .write(last)
            } else {
                pending.append(e)
            }
            guard !flushScheduled else { return false }
            flushScheduled = true
            return true
        }
        if schedule { outbound.async { [self] in flush() } }
    }

    private func flush() {
        let events: [Event] = lock.withLock {
            flushScheduled = false
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }
        for e in events {
            switch e {
            case .write(let d): onWrite?(d)
            case .resize(let s): onResize?(s)
            }
        }
    }
}
