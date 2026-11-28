// `dealer-daemon encode-snapshot --cols C --rows R` (#113, a test helper): plays the VT bytes on
// stdin into a fresh libghostty-vt terminal of that grid and writes its GHOSTSNP snapshot to
// stdout. The app's self-test (`remote surface:`) uses it to create a surface from a snapshot,
// since the app can't link libghostty-vt. Nothing is logged or written anywhere else.

import Foundation
import GhosttyVt

func encodeSnapshotCommand(_ args: [String]) -> Int32 {
    func value(_ flag: String) -> UInt16? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return UInt16(args[i + 1])
    }
    guard let cols = value("--cols"), let rows = value("--rows"), cols > 0, rows > 0 else {
        FileHandle.standardError.write(Data("usage: dealer-daemon encode-snapshot --cols C --rows R < vt > snapshot\n".utf8))
        return 2
    }
    var term: GhosttyTerminal?
    guard ghostty_terminal_new(nil, &term, cols, rows) == GHOSTTY_SUCCESS, let term else { return 1 }
    defer { ghostty_terminal_free(term) }
    // Before any output, so a snapshot cut mid-sequence carries its continuation (#109).
    var maxContinuation = 64 * 1024
    _ = ghostty_terminal_set(term, GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &maxContinuation)
    let input = FileHandle.standardInput.readDataToEndOfFile()
    input.withUnsafeBytes { buf in
        ghostty_terminal_vt_write(term, buf.bindMemory(to: UInt8.self).baseAddress, buf.count)
    }
    var ptr: UnsafeMutablePointer<UInt8>?
    var len = 0
    guard ghostty_snapshot_encode_alloc(term, nil, &ptr, &len) == GHOSTTY_SUCCESS, let ptr else { return 1 }
    defer { ghostty_free(nil, ptr, len) }
    FileHandle.standardOutput.write(Data(bytes: ptr, count: len))
    return 0
}
