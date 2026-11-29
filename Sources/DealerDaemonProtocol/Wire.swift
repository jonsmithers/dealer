// What Dealer.app and dealer-daemon say to each other (#107, #114): length-prefixed binary frames
// over a Unix stream socket. Foundation only (the daemon links no AppKit), and no Ghostty module
// (the app links GhosttyKit, the daemon GhosttyVt, and they clash, #110). docs/daemon-protocol.md
// is the reference; keep it in step with this file.

import Darwin
import Foundation

public enum DaemonWire {
    /// This build's native protocol version, part of its daemon generation (#118). Bumped only
    /// for an incompatible change: new optional JSON fields, ops, event types and capabilities
    /// are additive and don't bump it (docs/daemon-protocol.md, "Stability").
    public static let protocolVersion: UInt32 = 1
    /// Every version this build speaks, as a client and as a daemon, native first. The HELLO
    /// lists them; the daemon picks the highest it shares and says so in the WELCOME, or answers
    /// REJECT `protocol` with its own list. On a bump, keep the old version here (and working)
    /// for as long as daemons of the old one may still hold panes, so the new app can reach them.
    public static let supportedVersions: [UInt32] = [protocolVersion]
    /// The first field of a HELLO, so a stray client is told apart from an old Dealer.
    public static let magic = "dealer-daemon"
    /// Frame header: payload length (u32, little-endian), then the kind (u8).
    public static let headerSize = 5
    /// The largest payload either side accepts. Snapshots are sent in `snapshotChunk` pieces.
    public static let maxPayload = 4 << 20
    public static let snapshotChunk = 1 << 20
    /// How long a new connection has to send its HELLO.
    public static let helloTimeout: TimeInterval = 5
}

/// A frame's kind byte. Client-to-daemon kinds are below 0x80, daemon-to-client kinds above.
public enum DaemonFrameKind: UInt8, Sendable {
    case hello = 0x01      // JSON DaemonHello
    case request = 0x02    // JSON DaemonRequest
    case input = 0x03      // raw bytes for the pane's pty (attached connections only)

    case welcome = 0x81    // JSON DaemonWelcome
    case reject = 0x82     // JSON DaemonReject; the daemon closes after it
    case reply = 0x83      // JSON DaemonReply
    case snapshot = 0x84   // raw GHOSTSNP bytes, a piece of the attach snapshot
    case output = 0x85     // raw program output (attached connections only)
    case event = 0x86      // JSON DaemonEventMessage, carries the connection's nonce
}

public struct DaemonFrame: Sendable {
    public var kind: DaemonFrameKind
    public var payload: Data
    public init(_ kind: DaemonFrameKind, _ payload: Data) {
        self.kind = kind
        self.payload = payload
    }

    /// Header and payload, ready to write.
    public func encoded() -> Data {
        var d = Data(capacity: DaemonWire.headerSize + payload.count)
        var len = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
        d.append(kind.rawValue)
        d.append(payload)
        return d
    }

    public static func json<T: Encodable>(_ kind: DaemonFrameKind, _ value: T) -> DaemonFrame {
        // Encoding our own Codable types can't fail.
        DaemonFrame(kind, (try? DaemonJSON.encoder.encode(value)) ?? Data())
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        do { return try DaemonJSON.decoder.decode(type, from: payload) } catch {
            throw DaemonProtocolError.malformed("\(kind) payload: \(error)")
        }
    }
}

public enum DaemonJSON {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dataEncodingStrategy = .base64
        return e
    }()
    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dataDecodingStrategy = .base64
        return d
    }()
}

public enum DaemonProtocolError: Error, CustomStringConvertible, Sendable {
    case malformed(String)
    case tooLarge(Int)
    case unknownKind(UInt8)
    case closed
    case timedOut(String)
    case rejected(DaemonReject)
    case system(String, Int32)

    public var description: String {
        switch self {
        case .malformed(let s): return "malformed frame: \(s)"
        case .tooLarge(let n): return "frame of \(n) bytes is over the \(DaemonWire.maxPayload)-byte limit"
        case .unknownKind(let k): return "unknown frame kind 0x\(String(k, radix: 16))"
        case .closed: return "connection closed"
        case .timedOut(let s): return "timed out \(s)"
        case .rejected(let r): return "rejected (\(r.reason)): \(r.message)"
        case .system(let call, let e): return "\(call): \(String(cString: strerror(e)))"
        }
    }
}

/// Splits a byte stream into frames. Feed it whatever arrives; `next()` returns whole frames.
public struct DaemonFrameDecoder: Sendable {
    private var buffer = Data()
    private var start = 0
    public init() {}

    public mutating func append(_ bytes: Data) { buffer.append(bytes) }
    public mutating func append(_ p: UnsafeRawBufferPointer) { buffer.append(contentsOf: p) }

    /// Bytes received but not yet returned as frames.
    public var buffered: Int { buffer.count - start }

    public mutating func next() throws -> DaemonFrame? {
        guard buffer.count - start >= DaemonWire.headerSize else { compact(); return nil }
        let base = buffer.startIndex + start
        let len = Int(buffer[base]) | Int(buffer[base + 1]) << 8 | Int(buffer[base + 2]) << 16 | Int(buffer[base + 3]) << 24
        guard len <= DaemonWire.maxPayload else { throw DaemonProtocolError.tooLarge(len) }
        let raw = buffer[base + 4]
        guard buffer.count - start >= DaemonWire.headerSize + len else { compact(); return nil }
        guard let kind = DaemonFrameKind(rawValue: raw) else {
            // A kind from a newer build (#118, frozen): skipped whole, so the framing holds. A
            // peer sends a new kind only when the other side advertised it, so this is a
            // safety net, not a negotiation.
            start += DaemonWire.headerSize + len
            skippedUnknown += 1
            return try next()
        }
        let body = buffer.subdata(in: (base + DaemonWire.headerSize)..<(base + DaemonWire.headerSize + len))
        start += DaemonWire.headerSize + len
        return DaemonFrame(kind, body)
    }

    /// Frames of unknown kinds skipped so far (tests).
    public private(set) var skippedUnknown = 0

    private mutating func compact() {
        if start > 0 && (start > 1 << 20 || start == buffer.count) {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + start))
            start = 0
        }
    }
}

/// Unix socket plumbing both sides share.
public enum DaemonSocket {
    /// `sun_path` holds 104 bytes with the terminating NUL.
    public static let maxPathBytes = 103

    public static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else {
            throw DaemonProtocolError.malformed("socket path is \(bytes.count) bytes, over the \(maxPathBytes)-byte limit: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// A connected, blocking socket, or a thrown error (ENOENT/ECONNREFUSED: no daemon there).
    public static func connect(path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonProtocolError.system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            close(fd)
            throw DaemonProtocolError.system("connect \(path)", e)
        }
        return fd
    }

    public static func setNonBlocking(_ fd: Int32, _ on: Bool) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, on ? flags | O_NONBLOCK : flags & ~O_NONBLOCK)
    }

    /// Writes everything to a blocking fd.
    public static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var off = 0
            while off < p.count {
                let n = Darwin.write(fd, p.baseAddress! + off, p.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN) { throw DaemonProtocolError.timedOut("writing to the daemon") }
                throw n == 0 ? DaemonProtocolError.closed : DaemonProtocolError.system("write", errno)
            }
        }
    }

    public static func setTimeouts(_ fd: Int32, _ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}

/// A random 64-bit value that is never zero, from the system CSPRNG.
public func daemonRandomNonce() -> UInt64 {
    var n: UInt64 = 0
    repeat { arc4random_buf(&n, MemoryLayout<UInt64>.size) } while n == 0
    return n
}
