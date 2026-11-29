import AppKit
import DealerDaemonProtocol
import GhosttyKit

// MARK: - Self-test section: daemon generations (#118)

/// Daemons of two "builds" in one directory: the app's own, and an older one posed with the daemon's
/// test hooks (`--test-version-string`, `--test-protocol-versions`; the wire stays this build's). An
/// incompatible one (another runtime marker) is attached as VT, a compatible one (same Ghostty, an
/// older protocol the app still speaks) with snapshots. New panes go to the app's own daemon, an old
/// daemon exits after its last pane, and the frozen handshake and receive rules hold. Old daemons
/// run without `--exit-with-client` (they must outlive their clients), so each is our child, reaped
/// or killed by pid before the section ends. `DEALER_SELFTEST_ONLY=generations:` runs it alone.
extension TerminalWindowController {
    func generationsSelfTestSteps(_ t: SelfTestKit) {
        let pp = PersistentPanes.shared
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("dealer-gen-\(getpid())")
        let pin12 = String(GhosttyVersion.pinnedCommit.prefix(12))
        let marker = GhosttyVersion.runtimeMarker
        // An older build: the same Ghostty commit, an older runtime patch, so its snapshots aren't ours.
        let oldVT = "0.1.0-dealer.1+\(pin12)"
        let oldGen = DaemonGeneration(protocolVersion: 1, versionString: oldVT)
        var win: TerminalWindowController?
        var noSurfaces = false
        var oldPID: pid_t = 0
        var old: DaemonConnection?
        var oldPane: DaemonPaneID = 0
        var recovered: Pane?
        var snap: WindowSnapshot?
        var spawned: [pid_t] = []

        func all(_ problems: String?...) -> String? {
            let p = problems.compactMap { $0 }
            return p.isEmpty ? nil : p.joined(separator: "; ")
        }
        func writeSettings(_ body: String) {
            let url = Settings.fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? body.write(to: url, atomically: true, encoding: .utf8)
            Settings.reload()
        }
        func type(_ p: Pane?, _ s: String) { p?.surface.perform("text:" + ControlHandler.escapeForBinding(s)) }
        func screen(_ p: Pane?) -> String { p?.surface.readText(scrollback: true) ?? "" }
        func skipped() -> String? {
            print("      (skipped: ghostty couldn't create terminal surfaces here)")
            return nil
        }
        func openWindow(_ snapshot: WindowSnapshot? = nil) -> TerminalWindowController {
            let wc = TerminalWindowController(snapshot: snapshot)
            AppDelegate.shared.openWindow(wc)
            wc.layoutNow()
            return wc
        }
        /// Lines without trailing blanks, blank lines dropped: what both sides' text agrees on.
        func normalized(_ s: String) -> [String] {
            s.split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0.reversed().drop { $0 == " " }.reversed()) }.filter { !$0.isEmpty }
        }
        func reaped(_ pid: pid_t, _ timeout: TimeInterval) -> Bool {
            var st: Int32 = 0
            return SelfTest.waitUntil(timeout: timeout) { waitpid(pid, &st, WNOHANG) == pid }
        }
        /// Starts a daemon posing as `gen` in the app's directory (no `--exit-with-client`) and connects.
        func startOld(_ extra: [String], _ gen: DaemonGeneration) -> (pid_t, DaemonConnection)? {
            let paths = pp.paths.with(gen)
            guard let pid = try? DaemonLauncher.spawn(executable: pp.executable, paths: paths,
                                                      extraArguments: extra + ["--idle-exit", "20"],
                                                      logPath: dir + "/\(gen.fileStem).log") else { return nil }
            spawned.append(pid)
            var c: DaemonConnection?
            _ = SelfTest.waitUntil(timeout: 10) { c = try? DaemonConnection(socket: paths.socket, client: "selftest"); return c != nil }
            return c.map { (pid, $0) }
        }
        /// A login shell in `c`'s daemon that prints `marker`, as an older Dealer would have left it.
        func spawnPane(_ c: DaemonConnection, input: String) -> DaemonPaneID? {
            guard let id = try? c.allocateIDs(1).first,
                  let plan = LaunchPlan.forPane(id: Int(id), workingDirectory: dir, command: nil, input: input) else { return nil }
            return (try? c.spawn(id: id, plan: plan.daemonPlan, terminal: PersistentPanes.terminalConfig(size: DaemonGridSize(cols: 80, rows: 24)))).map { _ in id }
        }

        t.step("generations: a generation is (protocol, Ghostty commit, runtime marker), and names its own socket and lock", nil, {
            let own = pp.generation
            let socketA = pp.paths.socket, socketB = pp.paths.with(oldGen).socket
            let stem = own.fileStem
            let kit = DaemonGeneration(protocolVersion: 1, versionString: "1.4.0-dealer.2+\(pin12)")
            let vt = DaemonGeneration(protocolVersion: 1, versionString: "0.1.0-dealer.2+\(pin12)")
            let p2 = DaemonGeneration(protocolVersion: 2, ghosttyCommit: pin12, runtimeMarker: marker)
            return all(own.token == "p\(DaemonWire.protocolVersion)-\(pin12)-\(marker)" ? nil : "own token \(own.token)",
                       own == DaemonHarness.generation ? nil : "the app (\(own)) and its dealer-daemon (\(DaemonHarness.generation)) should be one generation",
                       oldGen.token == "p1-\(pin12)-dealer.1" ? nil : "old token \(oldGen.token)",
                       kit == vt ? nil : "GhosttyKit's and libghostty-vt's version strings should give one generation",
                       stem.count == 17 && stem.hasPrefix("daemon-") && stem.dropFirst(7).allSatisfy(\.isHexDigit) ? nil : "file stem \(stem)",
                       socketA != socketB ? nil : "two generations share a socket",
                       socketA.utf8.count <= DaemonSocket.maxPathBytes && socketB.utf8.count <= DaemonSocket.maxPathBytes ? nil : "socket path too long: \(socketA)",
                       own.readsSnapshots(of: own) && own.readsSnapshots(of: p2) ? nil : "the same Ghostty should read snapshots across protocol versions",
                       !own.readsSnapshots(of: oldGen) ? nil : "another runtime marker must not read snapshots",
                       !DaemonGeneration(protocolVersion: 1, versionString: "1.4.0").readsSnapshots(of: DaemonGeneration(protocolVersion: 1, versionString: "1.4.0"))
                           ? nil : "an unknown commit must never read snapshots",
                       DaemonGeneration(protocolVersion: 1, versionString: "1.4.0").token == "p1-unknown-stock" ? nil : "a stock build's token")
        }) {}

        t.step("generations: an older build's daemon runs beside the app's in one directory, and they share the pane-id counter", nil, {
            guard let old, let own = pp.daemonControl else { return "no daemons (\(pp.problem ?? "old daemon didn't start"))" }
            let w = old.welcome
            let lock = (try? String(contentsOfFile: pp.paths.with(oldGen).lock, encoding: .utf8)) ?? ""
            let files = Set((try? FileManager.default.contentsOfDirectory(atPath: pp.directory)) ?? [])
            let want: Set = [pp.paths.generation.fileStem + ".sock", pp.paths.generation.fileStem + ".lock",
                             oldGen.fileStem + ".sock", oldGen.fileStem + ".lock", "pane-ids", "pane-ids.lock"]
            let a = (try? old.allocateIDs(2)) ?? [], b = (try? own.allocateIDs(2)) ?? [], c = (try? old.allocateIDs(1)) ?? []
            let ids = a + b + c
            return all(w.daemonGeneration == oldGen ? nil : "the old daemon says it's \(w.daemonGeneration)",
                       w.generation == oldGen.token ? nil : "WELCOME generation \(w.generation ?? "nil")",
                       w.has(DaemonCapability.attachVT) ? nil : "the daemon should offer attach.vt",
                       lock.contains("generation \(oldGen.token)") && lock.contains("pid \(oldPID)") ? nil : "the lock file says \(lock)",
                       want.isSubset(of: files) ? nil : "the directory holds \(files.sorted())",
                       ids.count == 5 && zip(ids, ids.dropFirst()).allSatisfy { $0 < $1 } ? nil : "ids from both daemons should increase without repeats: \(ids)",
                       (try? old.status().lastPaneID) == ids.last && (try? own.status().lastPaneID) == ids.last
                           ? nil : "both daemons should report the shared counter \(ids.last ?? 0)",
                       (try? old.status().generation) == oldGen.token ? nil : "status should name the generation")
        }) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            writeSettings("[sessions]\nkeep_panes_running = true\n")
            win = openWindow()  // its pane starts the app's own daemon
            if let (pid, c) = startOld(["--test-version-string", oldVT], oldGen) { oldPID = pid; old = c }
        }

        t.step("generations: an incompatible generation's pane comes up as VT, keeps streaming, and its screen matches the daemon's", nil, {
            guard let w = win, let old else { return "no window or old daemon" }
            guard w.allPanes.first?.surface.surface != nil else { noSurfaces = true; return skipped() }
            guard oldPane != 0 else { return "couldn't start a pane in the old daemon" }
            guard let ws = w.workspaces.first(where: { $0.name == "Recovered" }), let p = ws.panes.first else { return "no Recovered pane" }
            recovered = p
            guard let s = p.daemon else { return "the recovered pane isn't a daemon pane" }
            let shown = SelfTest.waitUntil("its output", timeout: 10) { screen(p).contains("gen-old-42") }
            type(p, "echo gen-typed-$((8*8))\r")
            let typed = SelfTest.waitUntil("typing to reach it and its output to stream back", timeout: 10) { screen(p).contains("gen-typed-64") }
            var theirs: [String] = []
            let match = SelfTest.waitUntil("the surface's text to match the daemon's", timeout: 5) {
                theirs = normalized((try? old.text(oldPane)) ?? "")
                return !theirs.isEmpty && normalized(screen(p)) == theirs
            }
            return all(p.id == Int(oldPane) ? nil : "recovered \(p.id), expected \(oldPane)",
                       s.daemon.generation == oldGen && s.daemon.format == .vt ? nil : "attached to \(s.daemon)",
                       shown, typed,
                       match.map { "\($0): daemon \(theirs.suffix(4)) vs surface \(normalized(screen(p)).suffix(4))" },
                       (try? old.list())?.first { $0.id == oldPane }?.attached == true ? nil : "the old daemon should list it attached")
        }) {
            guard let w = win, let old else { return }
            if let id = spawnPane(old, input: " echo gen-old-$((6*7))\r") {
                oldPane = id
                _ = SelfTest.waitUntil(timeout: 15) { (try? old.text(id))?.contains("gen-old-42") == true }
            }
            pp.prepareRestore(SessionSnapshot(windows: w.snapshot().map { [$0] } ?? []))
            w.adoptRecovered(pp.orphans())
        }

        t.step("generations: new panes go to the app's own daemon, never to the older one", nil, {
            guard !noSurfaces, let w = win, let p = w.focusedPane, let old else { return skipped() }
            let ours = (try? pp.daemonControl?.list())??.map(\.id) ?? []
            let theirs = (try? old.list())?.map(\.id) ?? []
            return all(p.daemon?.daemon.generation == pp.generation ? nil : "the new pane is in \(String(describing: p.daemon?.daemon))",
                       ours.contains(UInt64(p.id)) ? nil : "the app's daemon doesn't list pane \(p.id)",
                       theirs == [oldPane] ? nil : "the old daemon should hold only its own pane, holds \(theirs)")
        }) {
            if let w = win, let deck = w.focusedDeck { w.newTab(in: deck) }
        }

        t.step("generations: a session names each pane's generation, and a relaunch reattaches the old one as VT", nil, {
            guard !noSurfaces, let w = win else { return skipped() }
            let names = snap?.daemonPanes ?? []
            guard let p = w.allPanes.first(where: { $0.id == Int(oldPane) }) else { return "the rebuilt window lacks pane \(oldPane)" }
            recovered = p
            return all(names.first { $0.id == oldPane }?.generation == oldGen.token ? nil : "the session records \(names)",
                       names.contains { $0.generation == pp.generation.token } ? nil : "the app's own panes should name its generation",
                       p.daemon?.daemon.format == .vt ? nil : "it should be attached as VT again",
                       SelfTest.waitUntil("the marker on the new surface", timeout: 10) { screen(p).contains("gen-typed-64") })
        }) {
            guard let w = win else { return }
            snap = w.snapshot()
            pp.detachAll()
            w.window?.close()
            guard let snap else { return }
            pp.prepareRestore(SessionSnapshot(windows: [snap]))
            win = openWindow(snap)
            win?.adoptRecovered(pp.orphans())
        }

        t.step("generations: the older daemon exits once its last pane closes", nil, {
            guard !noSurfaces, oldPID > 0 else { return skipped() }
            let gone = reaped(oldPID, 10)
            if gone { spawned.removeAll { $0 == oldPID } }
            return all(gone ? nil : "dealer-daemon \(oldPID) is still running",
                       win?.allPanes.contains { $0.daemon?.daemon.generation == pp.generation } == true ? nil : "the app's own panes should stay")
        }) {
            old?.close()
            old = nil
            if let w = win, let p = recovered { w.remove(p) }
        }

        // A newer app (protocol [2, 1]) over the same Ghostty: the app's daemon (p1) becomes the old one.
        var compatPID: pid_t = 0
        var compatPane: DaemonPaneID = 0
        var compatTyped = false
        let p1 = DaemonHarness.generation
        t.step("generations: a compatible older generation (same Ghostty, an older protocol) attaches with snapshots", nil, {
            guard !noSurfaces, let w = win else { return skipped() }
            guard compatPane != 0 else { return "couldn't start the protocol-1 daemon's pane" }
            guard let p = w.workspaces.first(where: { $0.name == "Recovered" })?.panes.first(where: { $0.id == Int(compatPane) }) else {
                return "no recovered pane \(compatPane)"
            }
            recovered = p
            let toOld = try? DaemonConnection(socket: pp.paths.with(p1).socket, client: "selftest", versions: [2, 1])
            let toOwn = pp.daemonControl?.welcome
            return all(pp.generation.protocolVersion == 2 ? nil : "the app should pose as protocol 2",
                       p.daemon?.daemon == DaemonEndpoint(generation: p1, format: .snapshot) ? nil : "attached to \(String(describing: p.daemon?.daemon))",
                       // Out of view it's a placeholder (#117); reading the screen attaches it.
                       SelfTest.waitUntil("its output", timeout: 10) { screen(p).contains("gen-compat-21") },
                       p.surface.remote != nil ? nil : "it should be a remote surface",
                       toOld?.welcome.protocolVersion == 1 && toOld?.welcome.nativeProtocolVersion == 1 ? nil : "a [2, 1] client and a protocol-1 daemon should speak 1",
                       toOwn?.protocolVersion == 2 && toOwn?.daemonGeneration == pp.generation ? nil : "the app's own daemon should speak 2 as \(pp.generation)",
                       w.focusedPane?.daemon?.daemon.generation == pp.generation ? nil : "the window's pane should be in the app's own daemon")
        }) {
            win?.window?.close()
            win = nil
            _ = pp.stopForTest()
            if let (pid, c) = startOld([], p1) {
                compatPID = pid
                compatPane = spawnPane(c, input: " echo gen-compat-$((3*7))\r") ?? 0
                if compatPane != 0 { _ = SelfTest.waitUntil(timeout: 15) { (try? c.text(compatPane))?.contains("gen-compat-21") == true } }
                c.close()
            }
            writeSettings("[sessions]\nkeep_panes_running = true\n")
            pp.versions = [2, 1]
            win = openWindow()
            pp.prepareRestore(SessionSnapshot(windows: win?.snapshot().map { [$0] } ?? []))
            win?.adoptRecovered(pp.orphans())
        }

        t.step("generations: typing reaches the compatible pane; closing it ends its daemon", nil, {
            guard !noSurfaces, compatPID > 0 else { return skipped() }
            let gone = reaped(compatPID, 10)
            if gone { spawned.removeAll { $0 == compatPID } }
            return all(compatTyped ? nil : "typed text never came back from the protocol-1 daemon",
                       gone ? nil : "the protocol-1 daemon \(compatPID) is still running")
        }) {
            guard let p = recovered else { return }
            type(p, "echo gen-compat-typed-$((9*9))\r")
            compatTyped = SelfTest.waitUntil(timeout: 10) { screen(p).contains("gen-compat-typed-81") }
            if let w = win { w.remove(p) }
        }

        t.step("generations: an old client against a new daemon works, or gets a clean refusal (frozen handshake and receive rules)", nil, {
            guard let own = pp.daemonControl else { return "no daemon" }
            let socket = pp.paths.socket
            /// Writes raw frames, returns the frames read until `count` came or the socket closed.
            func exchange(_ frames: [Data], count: Int) -> [DaemonFrame] {
                guard let fd = try? DaemonSocket.connect(path: socket) else { return [] }
                defer { Darwin.close(fd) }
                DaemonSocket.setTimeouts(fd, 5)
                for f in frames { try? DaemonSocket.writeAll(fd, f) }
                var d = DaemonFrameDecoder(), out: [DaemonFrame] = []
                var buf = [UInt8](repeating: 0, count: 65536)
                while out.count < count {
                    if let f = try? d.next() { out.append(f); continue }
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { break }
                    d.append(Data(buf[0..<n]))
                }
                return out
            }
            func raw(_ kind: DaemonFrameKind, _ json: String) -> Data { DaemonFrame(kind, Data(json.utf8)).encoded() }
            // #114's client, byte for byte: no `protocolVersions`.
            let legacy = raw(.hello, #"{"magic":"dealer-daemon","protocolVersion":1,"client":"selftest"}"#)
            let a = exchange([legacy, raw(.request, #"{"id":7,"op":"list"}"#)], count: 2)
            let welcome = a.first.flatMap { $0.kind == .welcome ? try? $0.decode(DaemonWelcome.self) : nil }
            let listed = a.dropFirst().first.flatMap { $0.kind == .reply ? try? $0.decode(DaemonReply.self) : nil }
            // A client of a version this daemon doesn't speak (an imagined older one).
            let b = exchange([raw(.hello, #"{"magic":"dealer-daemon","protocolVersion":0,"protocolVersions":[0],"client":"selftest"}"#)], count: 1)
            let refused = b.first.flatMap { $0.kind == .reject ? try? $0.decode(DaemonReject.self) : nil }
            // A newer client: an unknown frame kind is skipped, an unknown op answered, and the
            // connection goes on.
            let c = exchange([legacy, DaemonFrame(.input, Data("?".utf8)).encodedAsKind(0x7e),
                              raw(.request, #"{"id":8,"op":"teleport","pane":1}"#),
                              raw(.request, #"{"id":9,"op":"status"}"#)], count: 3)
            let unknown = c.dropFirst().first.flatMap { try? $0.decode(DaemonReply.self) }
            let status = c.dropFirst(2).first.flatMap { try? $0.decode(DaemonReply.self) }
            // The client side: a frame of an unknown kind between two known ones is skipped.
            var d = DaemonFrameDecoder()
            d.append(DaemonFrame(.output, Data("a".utf8)).encoded() + DaemonFrame(.output, Data("junk".utf8)).encodedAsKind(0xfe)
                     + DaemonFrame(.output, Data("b".utf8)).encoded())
            let first = try? d.next(), second = try? d.next()
            return all(welcome?.protocolVersion == 1 && welcome?.nonce != 0 && welcome?.vtVersion.isEmpty == false
                           && welcome?.daemonPID == own.welcome.daemonPID ? nil : "a #114 HELLO should get a protocol-1 WELCOME: \(a.map(\.kind))",
                       listed?.id == 7 && listed?.panes != nil ? nil : "and its list should work",
                       refused?.reason == "protocol" && refused?.supportedVersions == pp.versions
                           ? nil : "version 0 should be refused cleanly: \(String(describing: refused))",
                       unknown?.id == 8 && unknown?.error?.code == "unknown_op" ? nil : "an unknown op: \(String(describing: unknown))",
                       status?.id == 9 && status?.status != nil ? nil : "the connection should go on after it",
                       first?.payload == Data("a".utf8) && second?.payload == Data("b".utf8) && d.skippedUnknown == 1
                           ? nil : "the decoder should skip the unknown frame")
        }) {}

        t.step("generations: the client skips an EVENT type from a newer daemon and keeps the stream", nil, {
            self.fakeDaemonCheck()
        }) {}

        t.step("generations: cleanup", nil, {
            let left = spawned.filter { kill($0, 0) == 0 }
            return all(left.isEmpty ? nil : "old daemons still running: \(left)",
                       pp.hasDaemonPanes ? "no daemon panes should be left" : nil,
                       pp.versions == DaemonWire.supportedVersions ? nil : "the protocol pose should be reset")
        }) {
            win?.window?.close()
            win = nil
            old?.close()
            for pid in spawned {
                var st: Int32 = 0
                if waitpid(pid, &st, WNOHANG) == 0 { kill(pid, SIGTERM); if !reaped(pid, 5) { kill(pid, SIGKILL); waitpid(pid, &st, 0) } }
            }
            spawned = []
            writeSettings("")
            _ = pp.stopForTest()
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    /// A one-connection fake daemon on a temp socket: WELCOME, an attach REPLY, then an EVENT of an
    /// unknown type, a frame of an unknown kind, OUTPUT and a known EVENT. The real client must
    /// deliver the output and the known event and keep the stream open.
    private func fakeDaemonCheck() -> String? {
        let path = NSTemporaryDirectory() + "dgf-\(getpid()).sock"
        unlink(path)
        guard var addr = try? DaemonSocket.address(path) else { return "socket path" }
        let lfd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { Darwin.close(lfd); unlink(path) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(lfd, 1) == 0 else { return "can't listen on \(path)" }
        let nonce: UInt64 = 0x5eed_1234
        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { served.signal() }
            let fd = accept(lfd, nil, nil)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            DaemonSocket.setTimeouts(fd, 5)
            var d = DaemonFrameDecoder()
            var buf = [UInt8](repeating: 0, count: 65536)
            func next() -> DaemonFrame? {
                while true {
                    if let f = try? d.next() { return f }
                    let n = read(fd, &buf, buf.count)
                    guard n > 0 else { return nil }
                    d.append(Data(buf[0..<n]))
                }
            }
            func send(_ f: DaemonFrame) { try? DaemonSocket.writeAll(fd, f.encoded()) }
            guard next()?.kind == .hello else { return }
            send(.json(.welcome, DaemonWelcome(protocolVersion: 1, nonce: nonce, daemonPID: getpid(), vtVersion: "0.1.0-dealer.9+0123456789ab",
                                               signatureCheck: "off: fake", capabilities: [DaemonCapability.attachVT, "from.the.future"])))
            guard let req = next(), let r = try? req.decode(DaemonRequest.self) else { return }
            var reply = DaemonReply(id: r.id)
            reply.pane = 1
            reply.snapshotBytes = 0
            reply.size = DaemonGridSize(cols: 80, rows: 24)
            send(.json(.reply, reply))
            send(DaemonFrame(.event, Data(#"{"nonce":\#(nonce),"type":"from_the_future","x":[1,2]}"#.utf8)))
            try? DaemonSocket.writeAll(fd, DaemonFrame(.output, Data("x".utf8)).encodedAsKind(0x9f))
            send(DaemonFrame(.output, Data("fake-out".utf8)))
            send(DaemonFrame(.event, Data(#"{"nonce":\#(nonce),"type":"title","title":"t1"}"#.utf8)))
            _ = next()  // until the client detaches or closes
        }
        let lock = NSLock()
        var out = Data(), events: [DaemonPaneEvent] = [], closed: DaemonStreamClose?
        do {
            let c = try DaemonConnection(socket: path, client: "selftest", timeout: 5)
            let a = try c.attach(pane: 1, size: DaemonGridSize(cols: 80, rows: 24))
            let s = a.start(handler: DaemonPaneStreamHandler(
                output: { d in lock.withLock { out.append(d) } },
                event: { e in lock.withLock { events.append(e) } },
                closed: { r in lock.withLock { closed = r } }))
            let got = SelfTest.waitUntil("the output and the title event", timeout: 5) {
                lock.withLock { events.contains(.title("t1")) }
            }
            let result = lock.withLock { () -> String? in
                [got, String(decoding: out, as: UTF8.self) == "fake-out" ? nil : "output \(String(decoding: out, as: UTF8.self))",
                 closed == nil ? nil : "the stream closed: \(String(describing: closed))",
                 events == [.title("t1")] ? nil : "events \(events)"].compactMap { $0 }.first
            }
            s.detach()
            _ = served.wait(timeout: .now() + 5)
            return result
        } catch {
            return "the fake daemon: \(error)"
        }
    }
}

private extension DaemonFrame {
    /// The frame's bytes with another kind byte, for kinds this build doesn't know.
    func encodedAsKind(_ raw: UInt8) -> Data {
        var d = encoded()
        d[d.startIndex + 4] = raw
        return d
    }
}
