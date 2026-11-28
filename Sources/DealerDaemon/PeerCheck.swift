// Who may speak to the daemon (#114). Three layers, from the cheapest:
//   1. The socket's directory is 0700 and the socket 0600 (Server.listen).
//   2. The peer's uid (`getpeereid`) must be ours: this stops other users.
//   3. The peer's code signature (its audit token, `LOCAL_PEERTOKEN`) must satisfy a requirement
//      built from the daemon's own leaf certificate plus Dealer's identifiers: this stops other
//      programs from speaking the protocol directly. Enforced only when the daemon itself isn't
//      ad-hoc signed, since anything can claim an ad-hoc identity.
// None of this stops malware running as the user: it can run the signed `dealer` CLI, or edit the
// shell's rc files. docs/daemon-protocol.md, "Access", says so.

import CryptoKit
import Darwin
import Foundation
import Security

/// The identifiers a peer may be signed as: the app (whose executable is also the `dealer`
/// CLI, #21) and the daemon itself.
let allowedPeerIdentifiers = ["dev.smithers.dealer", "dev.smithers.dealer.daemon"]

struct PeerInfo {
    var uid: uid_t
    var pid: pid_t
    /// The audit token, when the kernel gave one.
    var token: audit_token_t?
    var identifier: String?
}

enum SignaturePolicy {
    case off(String)
    case enforced(SecRequirement, String)

    var description: String {
        switch self {
        case .off(let why): return "off: \(why)"
        case .enforced(_, let what): return "enforced (\(what))"
        }
    }

    /// The daemon's own signature decides. `override` (`--peer-requirement`, for tests) enforces
    /// that requirement instead, ad-hoc or not: it can only make the daemon stricter.
    static func make(override: String?) -> SignaturePolicy {
        if let text = override {
            var req: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else {
                fatal("--peer-requirement doesn't parse: \(text)")
            }
            return .enforced(req, "test requirement")
        }
        var me: SecCode?
        var staticMe: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess, let staticMe else {
            return .off("the daemon's own signature can't be read")
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticMe, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else {
            return .off("the daemon's own signing information can't be read")
        }
        let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 || certs.isEmpty {
            return .off(certs.isEmpty && flags & SecCodeSignatureFlags.adhoc.rawValue == 0
                        ? "the daemon has no signing certificate" : "the daemon is ad-hoc signed")
        }
        let der = SecCertificateCopyData(certs[0]) as Data
        let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
        let ids = allowedPeerIdentifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        let text = "certificate leaf = H\"\(sha1)\" and (\(ids))"
        var req: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else {
            return .off("couldn't build the requirement \(text)")
        }
        return .enforced(req, "leaf certificate \(sha1.prefix(12))…")
    }

    var isEnforced: Bool { if case .enforced = self { return true } else { return false } }
}

enum PeerCheck {
    /// Reads the peer's uid, pid and audit token from a connected Unix socket.
    static func read(_ fd: Int32) -> PeerInfo? {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        let ok = getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0
        // audit_token_to_pid reads at_val[5]; reading it here saves linking libbsm.
        return PeerInfo(uid: uid, pid: ok ? pid_t(bitPattern: token.val.5) : 0, token: ok ? token : nil)
    }

    /// The peer's running code, from its audit token.
    static func code(_ token: audit_token_t) -> SecCode? {
        var t = token
        let data = Data(bytes: &t, count: MemoryLayout<audit_token_t>.size)
        var code: SecCode?
        let attrs = [kSecGuestAttributeAudit: data] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess else { return nil }
        return code
    }

    static func identifier(_ code: SecCode) -> String? {
        var s: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &s) == errSecSuccess, let s else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(s, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String
    }

    /// nil when the peer may connect, else why not (for the REJECT and the log).
    static func refusal(_ peer: inout PeerInfo, expectUID: uid_t, policy: SignaturePolicy) -> String? {
        guard peer.uid == expectUID else { return "peer uid \(peer.uid) isn't the daemon's (\(expectUID))" }
        let code = peer.token.flatMap(PeerCheck.code)
        peer.identifier = code.flatMap(PeerCheck.identifier)
        guard case .enforced(let req, _) = policy else { return nil }
        guard let code else { return "the peer's code signature can't be read" }
        let rc = SecCodeCheckValidity(code, [], req)
        return rc == errSecSuccess ? nil : "the peer (\(peer.identifier ?? "unsigned")) doesn't satisfy the signature requirement (\(rc))"
    }
}
