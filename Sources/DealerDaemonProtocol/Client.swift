// The Swift client for dealer-daemon (#114). The app (#115) and tests use it; the daemon side is
// Sources/DealerDaemon. One connection per pane: open a connection, optionally `spawn`, then
// `attach` it, which turns it into that pane's stream. docs/daemon-protocol.md has the wire format.

import Darwin
import Foundation

/// A handshaken connection to the daemon. Its control calls are synchronous (with a timeout)
/// and must not be made concurrently; call them off the main thread if a stall matters.
/// `attach` hands the socket over to a `DaemonPaneStream`; the connection is spent after it.
public final class DaemonConnection {
    public let welcome: DaemonWelcome
    public var nonce: UInt64 { welcome.nonce }
    private var fd: Int32
    private var decoder = DaemonFrameDecoder()
    private var nextID: UInt32 = 1
    private let timeout: TimeInterval

    /// Connects and handshakes. Throws `DaemonProtocolError.system` (ENOENT, ECONNREFUSED) when
    /// no daemon listens there, and `.rejected` when it refuses this client (`protocol`: no
    /// version in common, #118). `versions`: what this client speaks (tests fake other builds).
    public init(socket path: String, client: String, timeout: TimeInterval = 10,
                versions: [UInt32] = DaemonWire.supportedVersions) throws {
        self.timeout = timeout
        fd = try DaemonSocket.connect(path: path)
        DaemonSocket.setTimeouts(fd, timeout)
        do {
            try DaemonSocket.writeAll(fd, DaemonFrame.json(.hello, DaemonHello(client: client, versions: versions)).encoded())
            var d = DaemonFrameDecoder()
            let frame = try DaemonConnection.readFrame(fd, &d)
            switch frame.kind {
            case .welcome:
                let w = try frame.decode(DaemonWelcome.self)
                guard versions.contains(w.protocolVersion) else {
                    throw DaemonProtocolError.malformed("the daemon chose protocol \(w.protocolVersion), not one of \(versions)")
                }
                welcome = w
            case .reject: throw DaemonProtocolError.rejected(try frame.decode(DaemonReject.self))
            default: throw DaemonProtocolError.malformed("expected WELCOME, got \(frame.kind)")
            }
            decoder = d
        } catch {
            Darwin.close(fd)
            fd = -1
            throw error
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// Closes the connection without attaching.
    public func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    // MARK: Control calls

    /// Fresh pane ids from the daemon's persisted counter. Build the launch plan with one (its
    /// `DEALER_PANE_ID`), then `spawn(id:)` it, so the shell's id survives app relaunches.
    public func allocateIDs(_ count: Int = 1) throws -> [DaemonPaneID] {
        try call(DaemonRequest(id: 0, op: .allocateIDs, count: count)).ids ?? []
    }

    /// Starts a pane. `id` nil: the daemon allocates one. Returns the pane's id.
    @discardableResult
    public func spawn(id: DaemonPaneID? = nil, plan: DaemonLaunchPlan, terminal: DaemonTerminalConfig) throws -> DaemonPaneID {
        guard let pane = try call(DaemonRequest(id: 0, op: .spawn, pane: id, plan: plan, terminal: terminal)).pane else {
            throw DaemonProtocolError.malformed("spawn reply without a pane")
        }
        return pane
    }

    public func list() throws -> [DaemonPaneInfo] {
        try call(DaemonRequest(id: 0, op: .list)).panes ?? []
    }

    /// SIGHUPs the pane's process group and forgets the pane (or its exit record).
    public func kill(_ pane: DaemonPaneID) throws {
        _ = try call(DaemonRequest(id: 0, op: .kill, pane: pane))
    }

    /// Resizes a pane that isn't attached (an attached one is resized on its own stream). The
    /// pty gets the new size at once (SIGWINCH), like a hidden pane's would.
    public func resize(_ pane: DaemonPaneID, to size: DaemonGridSize) throws {
        _ = try call(DaemonRequest(id: 0, op: .resize, pane: pane, size: size))
    }

    public func status() throws -> DaemonStatus {
        guard let s = try call(DaemonRequest(id: 0, op: .status)).status else {
            throw DaemonProtocolError.malformed("status reply without a status")
        }
        return s
    }

    /// The pane's screen and scrollback as plain text (for tests and the CLI; #117).
    public func text(_ pane: DaemonPaneID) throws -> String {
        try call(DaemonRequest(id: 0, op: .text, pane: pane)).text ?? ""
    }

    /// Keeps one CLI call for the pane's next attach (#116; the CLI's fallback while the app isn't
    /// answering). Throws `DaemonError` "bad_request" for anything `DaemonJournalEntry.refusal`
    /// names, and "no_such_pane" when the daemon has no live pane `pane`.
    public func journal(_ pane: DaemonPaneID, _ entry: DaemonJournalEntry) throws {
        _ = try call(DaemonRequest(id: 0, op: .journal, pane: pane, entry: entry))
    }

    /// Attaches this connection to `pane` at `size` (the daemon resizes the pty and its terminal
    /// first, so the snapshot is at the pane's grid, #109). Returns the whole snapshot; call
    /// `start` on the result to receive the output and events that follow it. Throws
    /// `DaemonError` "exited" (with `exit`) for a pane whose child is gone and that kept no screen.
    /// `view` and `theme`, when given, apply before the snapshot (a detached pane counts as
    /// unfocused and hidden, and keeps the theme it last had).
    /// `format` `.vt` (#118) asks for the screen as VT sequences instead of a GHOSTSNP snapshot,
    /// for a client whose Ghostty can't read this daemon's snapshots; `DaemonAttachment.format`
    /// says what came. It throws when the daemon doesn't offer VT (`DaemonCapability.attachVT`).
    public func attach(pane: DaemonPaneID, size: DaemonGridSize, view: DaemonViewState? = nil,
                       theme: DaemonTheme? = nil, format: DaemonAttachFormat = .snapshot) throws -> DaemonAttachment {
        if format == .vt && !welcome.has(DaemonCapability.attachVT) {
            throw DaemonError("unsupported", "this daemon can't attach as VT")
        }
        let reply = try call(DaemonRequest(id: 0, op: .attach, pane: pane, size: size, theme: theme, view: view,
                                           format: format == .snapshot ? nil : format))
        let got = reply.format ?? .snapshot
        guard got == format else { throw DaemonProtocolError.malformed("asked to attach as \(format), got \(got)") }
        let total = reply.snapshotBytes ?? 0
        var snapshot = Data(capacity: total)
        while snapshot.count < total {
            let f = try readFrame()
            guard f.kind == .snapshot else { throw DaemonProtocolError.malformed("expected SNAPSHOT, got \(f.kind)") }
            snapshot.append(f.payload)
        }
        guard snapshot.count == total else { throw DaemonProtocolError.malformed("snapshot is \(snapshot.count) bytes, expected \(total)") }
        let a = DaemonAttachment(fd: fd, decoder: decoder, nonce: nonce, pane: pane,
                                 snapshot: snapshot, size: reply.size ?? size, format: got, away: reply.away)
        fd = -1
        return a
    }

    private func call(_ req: DaemonRequest) throws -> DaemonReply {
        guard fd >= 0 else { throw DaemonProtocolError.closed }
        var r = req
        r.id = nextID
        nextID = nextID == UInt32.max ? 1 : nextID + 1
        try DaemonSocket.writeAll(fd, DaemonFrame.json(.request, r).encoded())
        while true {
            let f = try readFrame()
            guard f.kind == .reply else {
                if f.kind == .reject { throw DaemonProtocolError.rejected(try f.decode(DaemonReject.self)) }
                continue
            }
            let reply = try f.decode(DaemonReply.self)
            guard reply.id == r.id else { continue }
            if let e = reply.error { throw e }
            return reply
        }
    }

    private func readFrame() throws -> DaemonFrame { try DaemonConnection.readFrame(fd, &decoder) }

    static func readFrame(_ fd: Int32, _ decoder: inout DaemonFrameDecoder) throws -> DaemonFrame {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            if let f = try decoder.next() { return f }
            let n = read(fd, &buf, buf.count)
            if n > 0 { buf.withUnsafeBytes { decoder.append(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }; continue }
            if n == 0 { throw DaemonProtocolError.closed }
            if errno == EINTR { continue }
            if errno == EAGAIN { throw DaemonProtocolError.timedOut("waiting for the daemon") }
            throw DaemonProtocolError.system("read", errno)
        }
    }
}

/// An attached connection before its stream starts: the snapshot is here, the output that
/// follows waits in the socket until `start`.
public final class DaemonAttachment {
    public let pane: DaemonPaneID
    /// GHOSTSNP bytes, or with `format` `.vt` the screen as VT sequences to feed a fresh surface
    /// before the stream's output.
    public let snapshot: Data
    /// The grid the snapshot was taken at.
    public let size: DaemonGridSize
    public let format: DaemonAttachFormat
    /// What happened while no app was attached (#116). The daemon hands it over once.
    public let away: DaemonAwayReport?
    let fd: Int32
    let decoder: DaemonFrameDecoder
    let nonce: UInt64
    private var started = false

    init(fd: Int32, decoder: DaemonFrameDecoder, nonce: UInt64, pane: DaemonPaneID, snapshot: Data, size: DaemonGridSize,
         format: DaemonAttachFormat = .snapshot, away: DaemonAwayReport? = nil) {
        self.format = format
        self.away = away
        self.fd = fd
        self.decoder = decoder
        self.nonce = nonce
        self.pane = pane
        self.snapshot = snapshot
        self.size = size
    }

    deinit { if !started { close(fd) } }

    /// Starts reading. Callbacks run on `queue` (a new serial queue by default, never main
    /// unless you pass it), in stream order.
    public func start(queue: DispatchQueue? = nil, handler: DaemonPaneStreamHandler) -> DaemonPaneStream {
        precondition(!started, "a DaemonAttachment starts once")
        started = true
        return DaemonPaneStream(fd: fd, decoder: decoder, nonce: nonce, pane: pane,
                                queue: queue ?? DispatchQueue(label: "dealer.daemon.pane.\(pane)"), handler: handler)
    }
}

/// The two fields every EVENT has, read before the rest (#118).
struct DaemonEventProbe: Decodable {
    var nonce: UInt64
    var type: String
}

public enum DaemonPaneEvent: Sendable, Equatable {
    case resized(DaemonGridSize)
    case title(String)
    case pwd(String)
    case progress(DaemonProgress)
    case programStatus(DaemonProgramStatus)
    case process(DaemonProcessInfo)
    case exited(DaemonExit)
    /// Cut off for being too far behind; the stream closes. Attach again for a fresh snapshot.
    case overflow
    /// Another connection attached to the pane; the stream closes.
    case replaced
}

public enum DaemonStreamClose: Sendable, Equatable {
    /// `detach()` or `kill()` from this side.
    case detached
    /// The daemon closed the connection (after `overflow`, `replaced`, or when it exited).
    case daemonClosed
    case error(String)
}

public struct DaemonPaneStreamHandler {
    public var output: (Data) -> Void
    public var event: (DaemonPaneEvent) -> Void
    public var closed: (DaemonStreamClose) -> Void
    public init(output: @escaping (Data) -> Void, event: @escaping (DaemonPaneEvent) -> Void = { _ in },
                closed: @escaping (DaemonStreamClose) -> Void = { _ in }) {
        self.output = output
        self.event = event
        self.closed = closed
    }
}

/// A pane's live stream. Every method is non-blocking and safe from any thread (#108's
/// `write_cb`/`resize_cb` run on Ghostty's termio thread and must never block): writes are
/// buffered and go out in call order, so input and resizes stay ordered.
///
/// A queued write keeps the stream alive until it's out (#116): the pending flush holds it
/// strongly, so `kill()` or `detach()` (or input) followed by dropping the last reference still
/// reaches the daemon before the socket closes. (It used to hold it weakly: the socket closed
/// unsent, and the daemon took the close for a detach, so a closed pane lived on, #115.)
public final class DaemonPaneStream: @unchecked Sendable {
    public let pane: DaemonPaneID
    private let fd: Int32
    private var decoder: DaemonFrameDecoder
    private let nonce: UInt64
    private let io: DispatchQueue
    private let queue: DispatchQueue
    private let handler: DaemonPaneStreamHandler
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    // Guarded by `lock`:
    private let lock = NSLock()
    private var out = Data()
    private var writeArmed = false
    private var closing = false
    private var finished = false
    private var readPaused = false
    private var userPaused = false
    private var undelivered = 0
    /// Stop reading while this much output waits for the handler, so a slow handler shows up
    /// at the daemon as a slow reader (and gets cut off there) instead of growing memory here.
    static let maxUndelivered = 16 << 20

    init(fd: Int32, decoder: DaemonFrameDecoder, nonce: UInt64, pane: DaemonPaneID, queue: DispatchQueue, handler: DaemonPaneStreamHandler) {
        self.fd = fd
        self.decoder = decoder
        self.nonce = nonce
        self.pane = pane
        self.queue = queue
        self.handler = handler
        io = DispatchQueue(label: "dealer.daemon.pane.\(pane).io")
        DaemonSocket.setNonBlocking(fd, true)
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        r.setEventHandler { [weak self] in self?.readAvailable() }
        r.setCancelHandler { [fd] in Darwin.close(fd) }
        readSource = r
        io.async { [weak self] in
            // Frames that arrived with the snapshot.
            self?.drainDecoder()
            r.resume()
        }
    }

    deinit {
        lock.lock(); let paused = (readPaused || userPaused) && !finished; lock.unlock()
        if paused { readSource?.resume() }  // a suspended source never runs its cancel handler
        readSource?.cancel()
        writeSource?.cancel()
    }

    public func send(input: Data) {
        guard !input.isEmpty else { return }
        var off = 0
        while off < input.count {
            let n = min(DaemonWire.maxPayload, input.count - off)
            enqueue(DaemonFrame(.input, input.subdata(in: (input.startIndex + off)..<(input.startIndex + off + n))))
            off += n
        }
    }
    public func resize(_ size: DaemonGridSize) { enqueue(.json(.request, DaemonRequest(id: 0, op: .resize, size: size))) }
    public func setTheme(_ theme: DaemonTheme) { enqueue(.json(.request, DaemonRequest(id: 0, op: .theme, theme: theme))) }
    public func setViewState(_ view: DaemonViewState) { enqueue(.json(.request, DaemonRequest(id: 0, op: .view, view: view))) }

    /// Kills the pane (SIGHUP to its process group) and closes the stream.
    public func kill() {
        enqueue(.json(.request, DaemonRequest(id: 0, op: .kill, pane: pane)))
        finishAfterFlush()
    }

    /// Detaches: the pane keeps running in the daemon. Pending input is sent first.
    public func detach() {
        enqueue(.json(.request, DaemonRequest(id: 0, op: .detach)))
        finishAfterFlush()
    }

    /// Stops reading the socket (the daemon's queue for this connection then grows, and past its
    /// limit it cuts the connection off with `overflow`). For flow control and tests.
    public func pauseReading() {
        io.async { [self] in
            lock.lock(); let was = userPaused || readPaused; userPaused = true; lock.unlock()
            if !was { readSource?.suspend() }
        }
    }
    public func resumeReading() {
        io.async { [self] in
            lock.lock(); let wasPaused = userPaused || readPaused; userPaused = false; let still = readPaused; lock.unlock()
            if wasPaused && !still { readSource?.resume() }
        }
    }

    // MARK: Writing

    private func enqueue(_ frame: DaemonFrame) {
        let bytes = frame.encoded()
        lock.lock()
        guard !closing, !finished else { lock.unlock(); return }
        out.append(bytes)
        let arm = !writeArmed
        writeArmed = true
        lock.unlock()
        if arm { io.async { self.flush() } }  // strong: see the type's comment
    }

    private func finishAfterFlush() {
        lock.lock()
        closing = true
        let arm = !writeArmed
        writeArmed = true
        lock.unlock()
        if arm { io.async { self.flush() } }  // strong: see the type's comment
    }

    /// On `io`. Writes what it can; waits for writability for the rest.
    private func flush() {
        lock.lock()
        // After `finish` the socket is closed (or closing): its fd number may already be reused.
        if finished { out.removeAll(); writeArmed = false; lock.unlock(); return }
        while !out.isEmpty {
            let n = out.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            if n > 0 { out.removeSubrange(out.startIndex..<(out.startIndex + n)); continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                lock.unlock()
                if writeSource == nil {
                    let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: io)
                    // Strong too, until it fires or `finish` cancels it (which releases the handler).
                    w.setEventHandler { [self] in
                        writeSource?.cancel()
                        writeSource = nil
                        flush()
                    }
                    writeSource = w
                    w.resume()
                }
                return
            }
            out.removeAll()
            lock.unlock()
            finish(.error("write: \(String(cString: strerror(errno)))"))
            return
        }
        writeArmed = false
        let done = closing
        lock.unlock()
        if done { finish(.detached) }
    }

    // MARK: Reading

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(fd, &buf, buf.count)
        if n > 0 {
            buf.withUnsafeBytes { decoder.append(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            drainDecoder()
        } else if n == 0 {
            finish(.daemonClosed)
        } else if errno != EAGAIN && errno != EINTR {
            finish(.error("read: \(String(cString: strerror(errno)))"))
        }
    }

    private func drainDecoder() {
        do {
            while let f = try decoder.next() {
                switch f.kind {
                case .output:
                    deliverOutput(f.payload)
                case .event:
                    // An event type from a newer daemon is skipped (#118, frozen), after the
                    // nonce check: only the type may be unknown.
                    let probe = try f.decode(DaemonEventProbe.self)
                    guard probe.nonce == nonce else { throw DaemonProtocolError.malformed("event with a foreign nonce") }
                    guard DaemonEventMessage.Kind(rawValue: probe.type) != nil else { continue }
                    let m = try f.decode(DaemonEventMessage.self)
                    if let e = DaemonPaneStream.event(m) { queue.async { [handler] in handler.event(e) } }
                case .reply:
                    continue  // only id-0 requests go out on a stream; a reply here is an error report
                default:
                    throw DaemonProtocolError.malformed("unexpected \(f.kind) on an attached connection")
                }
            }
        } catch {
            finish(.error("\(error)"))
        }
    }

    private func deliverOutput(_ data: Data) {
        lock.lock()
        undelivered += data.count
        let pause = undelivered > DaemonPaneStream.maxUndelivered && !readPaused
        let wasPaused = readPaused || userPaused
        if pause { readPaused = true }
        lock.unlock()
        if pause && !wasPaused { readSource?.suspend() }
        queue.async { [self] in
            handler.output(data)
            lock.lock()
            undelivered -= data.count
            let resume = readPaused && undelivered < DaemonPaneStream.maxUndelivered / 4
            if resume { readPaused = false }
            let still = userPaused
            lock.unlock()
            if resume && !still { io.async { self.readSource?.resume() } }
        }
    }

    static func event(_ m: DaemonEventMessage) -> DaemonPaneEvent? {
        switch m.type {
        case .resized: return m.size.map { .resized($0) }
        case .title: return .title(m.title ?? "")
        case .pwd: return .pwd(m.pwd ?? "")
        case .progress: return m.progress.map { .progress($0) }
        case .programStatus: return m.programStatus.map { .programStatus($0) }
        case .process: return m.process.map { .process($0) }
        case .exited: return m.exit.map { .exited($0) }
        case .overflow: return .overflow
        case .replaced: return .replaced
        }
    }

    /// On `io`.
    private func finish(_ reason: DaemonStreamClose) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let paused = readPaused || userPaused
        lock.unlock()
        writeSource?.cancel()
        writeSource = nil
        if let r = readSource {
            if paused { r.resume() }  // a suspended source can't be cancelled
            r.cancel()
        }
        readSource = nil
        queue.async { [handler] in handler.closed(reason) }
    }
}
