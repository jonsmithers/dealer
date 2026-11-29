// One client connection on the daemon side (#114): framing, the handshake, and an outbound queue
// with the flow-control rule: the daemon always drains the pty, so a client that falls more than
// `maxBehind` bytes behind is cut off (`overflow`) and must reattach for a fresh snapshot.

import Darwin
import DealerDaemonProtocol
import Foundation
import GhosttyVt

final class ClientConnection {
    let fd: Int32
    let nonce = daemonRandomNonce()
    let peer: PeerInfo
    unowned let daemon: Daemon
    private(set) var client = "?"
    private(set) var helloDone = false
    var pane: Pane?
    var peerIdentifier: String?
    private var decoder = DaemonFrameDecoder()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    /// Encoded frames waiting for the socket; the first may be partly written (`headOffset`).
    private var queue: [Data] = []
    private var headOffset = 0
    private(set) var queuedBytes = 0
    /// Stop taking frames and close once the queue is out (overflow, reject, replaced, kill).
    private var closingAfterFlush = false
    private(set) var closed = false

    init(fd: Int32, peer: PeerInfo, daemon: Daemon) {
        self.fd = fd
        self.peer = peer
        self.daemon = daemon
        DaemonSocket.setNonBlocking(fd, true)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        r.setEventHandler { [weak self] in self?.readAvailable() }
        readSource = r
        r.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + DaemonWire.helloTimeout) { [weak self] in
            guard let self, !self.helloDone, !self.closed else { return }
            log("connection from pid \(self.peer.pid): no HELLO within \(Int(DaemonWire.helloTimeout)) s, closing")
            self.close()
        }
    }

    // MARK: Sending

    func send(_ frame: DaemonFrame) {
        guard !closed, !closingAfterFlush else { return }
        enqueue(frame.encoded())
    }

    func reply(_ r: DaemonReply) { if r.id != 0 { send(.json(.reply, r)) } }

    func sendEvent(_ m: DaemonEventMessage) {
        var e = m
        e.nonce = nonce
        send(.json(.event, e))
    }

    /// Program output. Past `maxBehind` queued bytes the client is cut off.
    func sendOutput(_ data: Data) {
        guard !closed, !closingAfterFlush else { return }
        var off = 0
        while off < data.count {
            let n = min(DaemonWire.maxPayload, data.count - off)
            enqueue(DaemonFrame(.output, data.subdata(in: (data.startIndex + off)..<(data.startIndex + off + n))).encoded())
            off += n
        }
        if queuedBytes > daemon.options.maxBehind { overflow() }
    }

    private func overflow() {
        log("pane \(pane.map { String($0.id) } ?? "?"): client pid \(peer.pid) is \(queuedBytes) bytes behind, cutting it off")
        // Keep only the frame already partly on the wire, so the framing stays intact.
        if headOffset > 0, let head = queue.first {
            queue = [head]
            queuedBytes = head.count - headOffset
        } else {
            queue.removeAll()
            queuedBytes = 0
            headOffset = 0
        }
        daemon.detach(self)
        var m = DaemonEventMessage(nonce: nonce, type: .overflow)
        m.nonce = nonce
        enqueue(DaemonFrame.json(.event, m).encoded())
        closeAfterFlush()
    }

    /// Sends what's queued, then closes. A client that never reads is closed after 5 s anyway.
    func closeAfterFlush() {
        guard !closed, !closingAfterFlush else { return }
        closingAfterFlush = true
        readSource?.cancel()
        readSource = nil
        if queue.isEmpty { close(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.close() }
    }

    private func enqueue(_ bytes: Data) {
        queue.append(bytes)
        queuedBytes += bytes.count
        flush()
    }

    private func flush() {
        while let head = queue.first {
            let n = head.withUnsafeBytes { p in write(fd, p.baseAddress! + headOffset, p.count - headOffset) }
            if n > 0 {
                headOffset += n
                queuedBytes -= n
                if headOffset == head.count { queue.removeFirst(); headOffset = 0 }
                continue
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                if writeSource == nil {
                    let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
                    w.setEventHandler { [weak self] in
                        self?.writeSource?.cancel()
                        self?.writeSource = nil
                        self?.flush()
                    }
                    writeSource = w
                    w.resume()
                }
                return
            }
            close()  // EPIPE and friends: the client is gone
            return
        }
        if closingAfterFlush { close() }
    }

    // MARK: Receiving

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<16 {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                buf.withUnsafeBytes { decoder.append(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                do {
                    while !closed, !closingAfterFlush, let f = try decoder.next() { try handle(f) }
                } catch {
                    log("connection from pid \(peer.pid): \(error), closing")
                    close()
                    return
                }
                if closed || closingAfterFlush { return }
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            close()  // EOF: the client went away (a detach, if it was attached)
            return
        }
    }

    private func handle(_ f: DaemonFrame) throws {
        if !helloDone {
            guard f.kind == .hello else { throw DaemonProtocolError.malformed("expected HELLO, got \(f.kind)") }
            let h = try f.decode(DaemonHello.self)
            guard h.magic == DaemonWire.magic else {
                reject(DaemonReject(reason: "magic", message: "not a dealer-daemon client"))
                return
            }
            // The highest version both speak (#118). None: a clean REJECT, never a guess.
            let mine = daemon.options.versions
            guard let chosen = h.offered.filter(mine.contains).max() else {
                reject(DaemonReject(reason: "protocol",
                                    message: "this daemon speaks protocol \(mine.map(String.init).joined(separator: ", ")), not \(h.offered.map(String.init).joined(separator: ", "))",
                                    supportedVersions: mine))
                return
            }
            client = String(h.client.prefix(64))
            helloDone = true
            send(.json(.welcome, DaemonWelcome(protocolVersion: chosen, nonce: nonce, daemonPID: getpid(),
                                               vtVersion: daemon.options.vtVersion,
                                               signatureCheck: daemon.signature.description,
                                               generation: daemon.options.generation.token,
                                               nativeProtocolVersion: daemon.options.nativeVersion,
                                               capabilities: [DaemonCapability.attachVT])))
            return
        }
        switch f.kind {
        case .request:
            // An op from a newer client gets `unknown_op` and the connection stays (#118, frozen);
            // a request that doesn't decode gets `bad_request`.
            guard let probe = try? f.decode(RequestProbe.self) else { throw DaemonProtocolError.malformed("a REQUEST without an id and op") }
            guard DaemonOp(rawValue: probe.op) != nil else {
                var r = DaemonReply(id: probe.id)
                r.error = DaemonError("unknown_op", "this daemon has no op \"\(probe.op.prefix(64))\"")
                reply(r)
                return
            }
            guard let req = try? f.decode(DaemonRequest.self) else {
                var r = DaemonReply(id: probe.id)
                r.error = DaemonError("bad_request", "\(probe.op) request doesn't decode")
                reply(r)
                return
            }
            daemon.handle(req, from: self)
        case .input:
            guard let pane else { throw DaemonProtocolError.malformed("INPUT on a connection that isn't attached") }
            pane.writeToPty(f.payload)
        default:
            throw DaemonProtocolError.malformed("unexpected \(f.kind) from a client")
        }
    }

    func reject(_ r: DaemonReject) {
        send(.json(.reject, r))
        closeAfterFlush()
    }

    func close() {
        guard !closed else { return }
        closed = true
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        queue.removeAll()
        queuedBytes = 0
        Darwin.close(fd)
        daemon.connectionClosed(self)
    }
}

/// What every REQUEST has, read first so an unknown op can be answered (#118).
private struct RequestProbe: Decodable {
    var id: UInt32
    var op: String
}
