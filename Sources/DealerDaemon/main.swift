// dealer-daemon (#107): will own each persistent pane's pty and a headless libghostty-vt terminal
// while the app is closed. For now (#112) it only links libghostty-vt and reports its build;
// #114 fills it in. Headless: Foundation and GhosttyVt only, never AppKit, Metal or GhosttyKit.
//
//   dealer-daemon [version]   prints `libghostty-vt <version string>`, e.g.
//                             `libghostty-vt 0.1.0-dealer.1+83fb95624b04`
//
// The self-test runs `dealer-daemon version` and checks that line against the pin (#35), so keep
// the subcommand and its output format.

import DealerDaemonProtocol
import Foundation
import GhosttyVt

/// One of libghostty-vt's build-info strings, or "" when it has none.
func vtBuildInfo(_ key: GhosttyBuildInfo) -> String {
    var s = GhosttyString(ptr: nil, len: 0)
    guard ghostty_build_info(key, &s) == GHOSTTY_SUCCESS, let p = s.ptr else { return "" }
    return String(decoding: UnsafeBufferPointer(start: p, count: s.len), as: UTF8.self)
}

let args = CommandLine.arguments.dropFirst()
switch args.first {
case nil, "version":
    print("libghostty-vt \(vtBuildInfo(GHOSTTY_BUILD_INFO_VERSION_STRING))")
case "encode-snapshot":  // test helper (#113), EncodeSnapshot.swift
    exit(encodeSnapshotCommand(Array(args.dropFirst())))
default:
    FileHandle.standardError.write(Data("usage: dealer-daemon [version]\n".utf8))
    exit(2)
}
