// dealer-daemon (#107, #114): owns each persistent pane's pty and a headless libghostty-vt
// terminal, so panes keep running while Dealer is closed. Headless: Foundation, Security and
// GhosttyVt only, never AppKit, Metal or GhosttyKit. docs/daemon-protocol.md is the reference.
//
//   dealer-daemon [version]       prints `libghostty-vt <version string>`, e.g.
//                                 `libghostty-vt 0.1.0-dealer.1+83fb95624b04` (the self-test checks
//                                 this line against the pin, #35: keep its format)
//   dealer-daemon serve [--dir DIR] [--exit-with-client] [--max-behind BYTES] [--idle-exit SECONDS]
//                       [--require-peer-uid UID] [--peer-requirement REQ]
//                                 the daemon; DIR defaults to ~/Library/Application Support/Dealer/daemon.
//                                 The last two are test hooks that only make it stricter.
//                       [--test-version-string S] [--test-protocol-versions V,V…]
//                                 test hooks (#118): pose as another build's generation (its
//                                 socket name, WELCOME and status); the wire stays this build's
//   dealer-daemon generation      prints this build's generation token, `p1-83fb95624b04-dealer.2` (#118)
//   dealer-daemon pty-exec …      internal: the trampoline a pane's child runs (Spawn.swift)
//   dealer-daemon decode-snapshot GHOSTSNP on stdin → grid and plain text on stdout (a test tool)
//   dealer-daemon encode-snapshot --cols C --rows R
//                                 VT on stdin → GHOSTSNP on stdout (a test tool, #113)

import DealerDaemonProtocol
import Foundation
import GhosttyVt

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: dealer-daemon [version | generation]
           dealer-daemon serve [--dir DIR] [--exit-with-client] [--max-behind BYTES] [--idle-exit SECONDS]
                               [--require-peer-uid UID] [--peer-requirement REQUIREMENT]
                               [--test-version-string S] [--test-protocol-versions V,V...]
           dealer-daemon decode-snapshot < snapshot
           dealer-daemon encode-snapshot --cols C --rows R < vt > snapshot

    """.utf8))
    exit(2)
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case nil, "version":
    print("libghostty-vt \(vtBuildInfo(GHOSTTY_BUILD_INFO_VERSION_STRING))")

case "generation":
    print(DaemonOptions(paths: DaemonPaths(directory: "", generation: DaemonGeneration(protocolVersion: 0, versionString: ""))).generation.token)

case "encode-snapshot":  // test helper (#113), EncodeSnapshot.swift
    exit(encodeSnapshotCommand(Array(args.dropFirst())))

case "pty-exec":
    ptyExecMain(Array(args.dropFirst()))

case "decode-snapshot":
    decodeSnapshotMain()

case "serve":
    var o = DaemonOptions(paths: DaemonPaths(directory: "", generation: DaemonGeneration(protocolVersion: 0, versionString: "")))
    var dir: String?
    var i = 1
    func value() -> String {
        guard i + 1 < args.count else { usage() }
        i += 2
        return args[i - 1]
    }
    while i < args.count {
        switch args[i] {
        case "--dir": dir = value()
        case "--exit-with-client": o.exitWithClient = true; i += 1
        case "--max-behind": guard let n = Int(value()), n > 0 else { usage() }; o.maxBehind = n
        case "--idle-exit": guard let n = Double(value()), n > 0 else { usage() }; o.idleExit = n
        case "--require-peer-uid": guard let n = UInt32(value()) else { usage() }; o.expectUID = n
        case "--peer-requirement": o.peerRequirement = value()
        case "--test-version-string": o.vtVersion = value()
        case "--test-protocol-versions":
            let v = value().split(separator: ",").compactMap { UInt32($0) }
            guard !v.isEmpty else { usage() }
            o.versions = v
        default: usage()
        }
    }
    // The generation is known only now: it names the socket and lock (#118).
    o.paths = dir.map { DaemonPaths(directory: $0, generation: o.generation) } ?? .standard(generation: o.generation)
    // Panes start in HOME when their cwd is gone; the daemon itself sits at `/` like an app.
    FileManager.default.changeCurrentDirectoryPath("/")
    Daemon(options: o).start()

default:
    usage()
}
