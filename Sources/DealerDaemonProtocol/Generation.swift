// Daemon generations (#118): after a Dealer update, a daemon from the old build may still hold
// panes. A generation is what decides whether the new app can read that daemon's snapshots: the
// protocol version, the Ghostty commit and Dealer's runtime-patch marker. Each generation runs its
// own daemon, with its own socket and lock in the one daemon directory; pane ids stay unique across
// them (the `pane-ids` counter is shared). docs/daemon-protocol.md, "Generations", is the reference.

import CommonCrypto
import Foundation

public struct DaemonGeneration: Hashable, Sendable, CustomStringConvertible {
    /// The protocol version the daemon speaks natively (`DaemonWire.protocolVersion` of its build).
    public var protocolVersion: UInt32
    /// The abbreviated Ghostty commit its libghostty was built from (12 hex digits from
    /// build-ghosttykit.sh's version string), "" when the build recorded none.
    public var ghosttyCommit: String
    /// Dealer's runtime-patch marker (`dealer.2`), "" for a stock library.
    public var runtimeMarker: String

    public init(protocolVersion: UInt32, ghosttyCommit: String, runtimeMarker: String) {
        self.protocolVersion = protocolVersion
        self.ghosttyCommit = ghosttyCommit.lowercased()
        self.runtimeMarker = runtimeMarker
    }

    /// From a libghostty version string, `X.Y.Z-<marker>+<commit>` as build-ghosttykit.sh stamps
    /// it (`0.1.0-dealer.2+83fb95624b04` for libghostty-vt, `1.4.0-dealer.2+83fb95624b04` for
    /// GhosttyKit). The X.Y.Z differs between the two libraries and is ignored.
    public init(protocolVersion: UInt32, versionString v: String) {
        var commit = ""
        var rest = Substring(v)
        if let plus = v.lastIndex(of: "+") {
            let c = v[v.index(after: plus)...]
            if c.count >= 7, c.allSatisfy(\.isHexDigit) { commit = String(c) }
            rest = v[..<plus]
        }
        let marker = rest.firstIndex(of: "-").map { String(rest[rest.index(after: $0)...]) } ?? ""
        self.init(protocolVersion: protocolVersion, ghosttyCommit: commit, runtimeMarker: marker)
    }

    /// The readable name: `p1-83fb95624b04-dealer.2` (`unknown` for a missing commit, `stock` for
    /// a missing marker). WELCOME and `status` carry it, and the daemon's lock file holds it.
    public var token: String {
        "p\(protocolVersion)-\(ghosttyCommit.isEmpty ? "unknown" : ghosttyCommit)-\(runtimeMarker.isEmpty ? "stock" : runtimeMarker)"
    }
    public var description: String { token }

    /// The stem of the generation's files in the daemon directory, `daemon-<10 hex>`: the first
    /// 10 hex digits of the token's SHA-256. A hash, not the token, keeps a socket path under its
    /// 103-byte limit in a `$TMPDIR` directory. **Frozen**: daemons and apps of every build must
    /// name the same generation's files the same way.
    public var fileStem: String {
        let bytes = Array(token.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256(bytes, CC_LONG(bytes.count), &digest)
        return "daemon-" + digest.prefix(5).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a client of generation `self` can create its surfaces from GHOSTSNP snapshots
    /// taken by a daemon of generation `daemon`. The snapshot format has no compatibility
    /// guarantee across Ghostty commits (#109), and the runtime patch can change it, so: the same
    /// commit and the same marker, both known. Otherwise the client attaches as VT
    /// (`DaemonAttachFormat.vt`). The protocol version doesn't enter into it: the handshake has
    /// already settled that.
    public func readsSnapshots(of daemon: DaemonGeneration) -> Bool {
        !ghosttyCommit.isEmpty && ghosttyCommit == daemon.ghosttyCommit && runtimeMarker == daemon.runtimeMarker
    }
}

/// How `attach` sends the pane's screen before its output (`DaemonRequest.format`).
public enum DaemonAttachFormat: String, Codable, Sendable {
    /// A GHOSTSNP snapshot (#109): the client's surface is created from it. Only between
    /// generations that `readsSnapshots` (the default, and all a pre-#118 client knows).
    case snapshot
    /// The screen and scrollback as plain VT sequences from libghostty-vt's VT formatter: any
    /// terminal can parse them. For a client whose Ghostty can't read the daemon's snapshots
    /// (another commit or patch level). **A stable part of protocol 1** (docs, "Stability").
    case vt
}
