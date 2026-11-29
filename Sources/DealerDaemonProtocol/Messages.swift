// The JSON bodies of DealerDaemonProtocol's frames (#114). docs/daemon-protocol.md lists them.
// New optional fields are compatible both ways (JSONDecoder ignores unknown keys and leaves a
// missing optional nil). New ops, event types and capabilities are additive too: receivers skip
// what they don't know (#118, docs "Stability"). Anything else bumps `DaemonWire.protocolVersion`.

import Foundation

public typealias DaemonPaneID = UInt64

// MARK: - Handshake

/// The client's first frame. **Frozen layout** (#118): `magic` and `protocolVersion` stay as they
/// are in every future build, so any daemon can tell an old Dealer from a stray client and answer
/// it cleanly. Newer fields are optional.
public struct DaemonHello: Codable, Sendable {
    public var magic: String
    /// The client's native (highest) version. A pre-#118 daemon reads only this.
    public var protocolVersion: UInt32
    /// Who is calling, for the daemon's log: "Dealer", "dealer", "selftest".
    public var client: String
    /// Every version the client speaks (#118), native first; nil means `[protocolVersion]`.
    public var protocolVersions: [UInt32]?
    public init(client: String, versions: [UInt32] = DaemonWire.supportedVersions) {
        magic = DaemonWire.magic
        protocolVersion = versions.max() ?? DaemonWire.protocolVersion
        protocolVersions = versions
        self.client = client
    }

    /// The versions to pick from: `protocolVersions`, or the lone `protocolVersion`.
    public var offered: [UInt32] { protocolVersions.flatMap { $0.isEmpty ? nil : $0 } ?? [protocolVersion] }
}

/// What a daemon can do beyond protocol 1's base (#118). Advertised in WELCOME `capabilities`; a
/// client uses a feature (or sends a new frame kind) only when the daemon listed it.
public enum DaemonCapability {
    /// `attach` with `format: "vt"` (`DaemonAttachFormat.vt`). Every daemon from #118 on has it.
    public static let attachVT = "attach.vt"
}

/// The daemon's answer to a HELLO. **Frozen layout** (#118): `protocolVersion` (the version this
/// connection speaks from now on), `nonce`, `daemonPID` and `vtVersion` stay in every future
/// build. Newer fields are optional.
public struct DaemonWelcome: Codable, Sendable {
    /// The version chosen for this connection: the highest both sides speak.
    public var protocolVersion: UInt32
    /// Random per connection, never zero. Every EVENT frame on this connection carries it.
    public var nonce: UInt64
    public var daemonPID: Int32
    /// libghostty-vt's version string, `0.1.0-<marker>+<commit>` (#112). With the daemon's
    /// native protocol version it gives its generation (`generation(nativeVersion:)`).
    public var vtVersion: String
    /// Whether peers' code signatures are checked: "enforced", or "off" with why.
    public var signatureCheck: String
    /// The daemon's generation token, `p1-83fb95624b04-dealer.2` (#118). For display: clients
    /// derive the generation from `nativeProtocolVersion` and `vtVersion`.
    public var generation: String?
    /// The daemon's own native version, when it differs from the chosen `protocolVersion` (#118).
    public var nativeProtocolVersion: UInt32?
    /// `DaemonCapability` names (#118).
    public var capabilities: [String]?
    public init(protocolVersion: UInt32, nonce: UInt64, daemonPID: Int32, vtVersion: String, signatureCheck: String,
                generation: String? = nil, nativeProtocolVersion: UInt32? = nil, capabilities: [String]? = nil) {
        self.protocolVersion = protocolVersion
        self.nonce = nonce
        self.daemonPID = daemonPID
        self.vtVersion = vtVersion
        self.signatureCheck = signatureCheck
        self.generation = generation
        self.nativeProtocolVersion = nativeProtocolVersion
        self.capabilities = capabilities
    }

    /// The daemon's generation, from what every daemon sends.
    public var daemonGeneration: DaemonGeneration {
        DaemonGeneration(protocolVersion: nativeProtocolVersion ?? protocolVersion, versionString: vtVersion)
    }

    public func has(_ capability: String) -> Bool { capabilities?.contains(capability) == true }
}

public struct DaemonReject: Codable, Sendable, Error {
    /// "protocol" (no version in common; `supportedVersions` lists the daemon's), "magic",
    /// "peer" (uid or signature check), "handshake". **Frozen** (#118), with the frame kind.
    public var reason: String
    public var message: String
    public var supportedVersions: [UInt32]?
    public init(reason: String, message: String, supportedVersions: [UInt32]? = nil) {
        self.reason = reason
        self.message = message
        self.supportedVersions = supportedVersions
    }
}

// MARK: - Launch plan and terminal settings

/// What to run, as libghostty computed it for a surface (#111's `ghostty_launch_plan_s`; #113
/// wraps the C struct in the app's `LaunchPlan`, #115 maps that to this). The environment holds
/// the user's secrets: it travels on the Unix socket only, and the daemon never logs it or
/// writes it to disk.
public struct DaemonLaunchPlan: Codable, Sendable, Equatable {
    /// argv[0] is the executable (`/usr/bin/login` on macOS). Without a slash it is searched in
    /// the daemon's PATH, as Ghostty searches its own.
    public var argv: [String]
    /// "KEY=VALUE", the child's whole environment.
    public var env: [String]
    /// nil: inherit the daemon's (its home directory). Dropped when inaccessible, like Ghostty.
    public var cwd: String?
    /// Raw bytes the daemon writes to the pty once, right after the spawn. Never again on attach.
    public var initialInput: Data
    /// Keep the pane and its "Process exited" screen after the child exits.
    public var waitAfterCommand: Bool
    /// `abnormal-command-exit-runtime`: an exit this soon shows the failed-to-launch screen.
    /// Runtime alone decides (`login` hides the exit status on macOS, #111).
    public var abnormalExitMs: UInt32
    /// RLIMIT_NOFILE to restore in the child (Ghostty raised its own), or nil to leave it.
    public var nofile: DaemonNofile?

    public init(argv: [String], env: [String], cwd: String? = nil, initialInput: Data = Data(),
                waitAfterCommand: Bool = false, abnormalExitMs: UInt32 = 250, nofile: DaemonNofile? = nil) {
        self.argv = argv
        self.env = env
        self.cwd = cwd
        self.initialInput = initialInput
        self.waitAfterCommand = waitAfterCommand
        self.abnormalExitMs = abnormalExitMs
        self.nofile = nofile
    }
}

public struct DaemonNofile: Codable, Sendable, Equatable {
    public var cur: UInt64
    public var max: UInt64
    public init(cur: UInt64, max: UInt64) { self.cur = cur; self.max = max }
}

/// A terminal's grid, as #108's `resize_cb` reports it: cells, and the whole grid in pixels
/// (0 when unknown).
public struct DaemonGridSize: Codable, Sendable, Equatable, CustomStringConvertible {
    public var cols: UInt16
    public var rows: UInt16
    public var widthPx: UInt32
    public var heightPx: UInt32
    public init(cols: UInt16, rows: UInt16, widthPx: UInt32 = 0, heightPx: UInt32 = 0) {
        self.cols = cols
        self.rows = rows
        self.widthPx = widthPx
        self.heightPx = heightPx
    }
    public var description: String { "\(cols)x\(rows)" }
}

/// A color as "rrggbb" on the wire.
public struct DaemonRGB: Codable, Sendable, Equatable {
    public var r: UInt8, g: UInt8, b: UInt8
    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) { self.r = r; self.g = g; self.b = b }
    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        let hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
        guard hex.count == 6, let v = UInt32(hex, radix: 16) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad color \(s)"))
        }
        r = UInt8(v >> 16 & 0xff); g = UInt8(v >> 8 & 0xff); b = UInt8(v & 0xff)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(String(format: "%02x%02x%02x", r, g, b))
    }
}

public enum DaemonColorScheme: String, Codable, Sendable { case light, dark }

/// The app's colors. The daemon's terminal answers OSC 4/10/11/12 and CSI ? 996 n from them.
public struct DaemonTheme: Codable, Sendable, Equatable {
    public var foreground: DaemonRGB?
    public var background: DaemonRGB?
    public var cursor: DaemonRGB?
    /// 256 entries, or nil for libghostty's built-in palette.
    public var palette: [DaemonRGB]?
    public var scheme: DaemonColorScheme
    public init(foreground: DaemonRGB? = nil, background: DaemonRGB? = nil, cursor: DaemonRGB? = nil,
                palette: [DaemonRGB]? = nil, scheme: DaemonColorScheme = .dark) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.palette = palette
        self.scheme = scheme
    }
}

/// What only the app knows: focus and visibility. The daemon answers queries (DSR ?998,
/// mode 1004/2033 enables) from these. It never sends a report when they change: the app's
/// surface sends those as input (#108).
public struct DaemonViewState: Codable, Sendable, Equatable {
    public var focused: Bool
    public var visible: Bool
    public init(focused: Bool, visible: Bool) { self.focused = focused; self.visible = visible }
}

/// A mode's reset default, as the app's surface has it (`ghostty_mode_new(mode, ansi)`).
/// Grapheme clustering (`grapheme-width-method = unicode`) is DEC mode 2027.
public struct DaemonModeDefault: Codable, Sendable, Equatable {
    public var mode: UInt16
    public var ansi: Bool
    public var value: Bool
    public init(mode: UInt16, ansi: Bool = false, value: Bool) { self.mode = mode; self.ansi = ansi; self.value = value }
}

/// How the daemon's headless terminal is set up, so its parser and its query answers match the
/// app's surface (#108, #109).
public struct DaemonTerminalConfig: Codable, Sendable, Equatable {
    public var size: DaemonGridSize
    /// `scrollback-limit` in bytes; nil keeps libghostty-vt's default.
    public var scrollbackBytes: Int?
    public var modeDefaults: [DaemonModeDefault]
    /// "block", "bar", "underline" or "block_hollow" (`cursor-style`); nil: block.
    public var cursorStyle: String?
    /// `cursor-style-blink`; nil leaves libghostty-vt's default.
    public var cursorBlink: Bool?
    public var theme: DaemonTheme
    public var view: DaemonViewState
    /// The XTVERSION answer without the DCS wrapper, "ghostty <version>" as the app reports it.
    public var xtversion: String
    /// `enquiry-response`.
    public var enquiryResponse: String
    /// `title-report`: answer CSI 21 t.
    public var titleReport: Bool
    /// `clipboard-write` isn't `deny`: DA1 lists feature 52, as Ghostty does.
    public var clipboardWriteAllowed: Bool
    /// Answered to XTGETTCAP TN.
    public var terminfoName: String

    public init(size: DaemonGridSize, scrollbackBytes: Int? = nil, modeDefaults: [DaemonModeDefault] = [],
                cursorStyle: String? = nil, cursorBlink: Bool? = nil, theme: DaemonTheme = DaemonTheme(),
                view: DaemonViewState = DaemonViewState(focused: false, visible: false),
                xtversion: String = "", enquiryResponse: String = "", titleReport: Bool = false,
                clipboardWriteAllowed: Bool = true, terminfoName: String = "xterm-ghostty") {
        self.size = size
        self.scrollbackBytes = scrollbackBytes
        self.modeDefaults = modeDefaults
        self.cursorStyle = cursorStyle
        self.cursorBlink = cursorBlink
        self.theme = theme
        self.view = view
        self.xtversion = xtversion
        self.enquiryResponse = enquiryResponse
        self.titleReport = titleReport
        self.clipboardWriteAllowed = clipboardWriteAllowed
        self.terminfoName = terminfoName
    }
}

// MARK: - Requests and replies

public enum DaemonOp: String, Codable, Sendable {
    // Any connection that hasn't attached:
    case allocateIDs = "allocate_ids", spawn, list, kill, status, text, attach
    /// The CLI's fallback while the app isn't answering (#116): keeps one hook call for the
    /// pane's next attach. Only the commands `DaemonJournalEntry.commands` names.
    case journal
    // An attached connection, about its own pane (sent with id 0: no reply):
    case resize, theme, view, detach
}

/// One request. `id` is the caller's; the reply echoes it. 0 asks for no reply (resize, theme,
/// view and input are fire-and-forget on an attached connection).
public struct DaemonRequest: Codable, Sendable {
    public var id: UInt32
    public var op: DaemonOp
    public var pane: DaemonPaneID?
    public var count: Int?
    public var plan: DaemonLaunchPlan?
    public var terminal: DaemonTerminalConfig?
    public var size: DaemonGridSize?
    public var theme: DaemonTheme?
    public var view: DaemonViewState?
    /// attach: how to send the screen (#118); nil is `snapshot`.
    public var format: DaemonAttachFormat?
    /// `journal`: the call to keep (#116).
    public var entry: DaemonJournalEntry?
    public init(id: UInt32, op: DaemonOp, pane: DaemonPaneID? = nil, count: Int? = nil,
                plan: DaemonLaunchPlan? = nil, terminal: DaemonTerminalConfig? = nil,
                size: DaemonGridSize? = nil, theme: DaemonTheme? = nil, view: DaemonViewState? = nil,
                format: DaemonAttachFormat? = nil, entry: DaemonJournalEntry? = nil) {
        self.format = format
        self.id = id
        self.op = op
        self.pane = pane
        self.count = count
        self.plan = plan
        self.terminal = terminal
        self.size = size
        self.theme = theme
        self.view = view
        self.entry = entry
    }
}

public struct DaemonError: Codable, Sendable, Error, CustomStringConvertible {
    /// "bad_request", "no_such_pane", "exited" (`exit` set), "spawn_failed", "not_attached",
    /// "attached" (this connection already streams a pane), "internal".
    public var code: String
    public var message: String
    public var exit: DaemonExit?
    public init(_ code: String, _ message: String, exit: DaemonExit? = nil) {
        self.code = code
        self.message = message
        self.exit = exit
    }
    public var description: String { "\(code): \(message)" }
}

public struct DaemonReply: Codable, Sendable {
    public var id: UInt32
    public var error: DaemonError?
    public var ids: [DaemonPaneID]?
    public var pane: DaemonPaneID?
    public var panes: [DaemonPaneInfo]?
    public var status: DaemonStatus?
    public var text: String?
    /// attach: how many SNAPSHOT bytes follow, before any OUTPUT or EVENT.
    public var snapshotBytes: Int?
    /// attach: the grid the snapshot was taken at.
    public var size: DaemonGridSize?
    /// attach: what the SNAPSHOT bytes are (#118). nil means GHOSTSNP, so a client that asked for
    /// VT from a daemon that ignored `format` can tell.
    public var format: DaemonAttachFormat?
    /// attach: what happened while no app was attached (#116), handed over once; nil when nothing.
    public var away: DaemonAwayReport?
    public init(id: UInt32) { self.id = id }
}

public struct DaemonExit: Codable, Sendable, Equatable {
    /// The exit status, or 128 + the signal (as a shell reports it).
    public var exitCode: UInt32
    public var signal: Int32?
    public var runtimeMs: UInt64
    /// `runtimeMs <= abnormalExitMs`: the failed-to-launch screen is showing.
    public var abnormal: Bool
    public init(exitCode: UInt32, signal: Int32?, runtimeMs: UInt64, abnormal: Bool) {
        self.exitCode = exitCode
        self.signal = signal
        self.runtimeMs = runtimeMs
        self.abnormal = abnormal
    }
}

/// OSC 9;4. `state`: "remove", "set", "error", "indeterminate", "pause".
public struct DaemonProgress: Codable, Sendable, Equatable {
    public var state: String
    /// 0...100, or nil when the report had none.
    public var percent: Int?
    public init(state: String, percent: Int?) { self.state = state; self.percent = percent }
}

/// One OSC 7501 report (#89), as libghostty-vt decoded it. `state`: "idle", "working", "done",
/// "blocked", "error", "clear"; `kind`: "", "permission", "question", "auth".
public struct DaemonProgramStatus: Codable, Sendable, Equatable {
    public var state: String
    public var kind: String
    public var progress: Int?
    public var id: String
    public var app: String
    public var title: String
    public var message: String
    public init(state: String, kind: String, progress: Int?, id: String, app: String, title: String, message: String) {
        self.state = state
        self.kind = kind
        self.progress = progress
        self.id = id
        self.app = app
        self.title = title
        self.message = message
    }
}

public struct DaemonProcessInfo: Codable, Sendable, Equatable {
    /// The pty's foreground process group (`tcgetpgrp`), 0 when unknown.
    public var foregroundPID: Int32
    /// Its executable's name, when it could be read.
    public var foregroundName: String?
    /// The pty slave's path, `/dev/ttysNNN`.
    public var tty: String
    public init(foregroundPID: Int32, foregroundName: String?, tty: String) {
        self.foregroundPID = foregroundPID
        self.foregroundName = foregroundName
        self.tty = tty
    }
}

public struct DaemonPaneInfo: Codable, Sendable {
    public var id: DaemonPaneID
    /// The spawned child (the `login` wrapper on macOS), 0 once exited.
    public var pid: Int32
    public var size: DaemonGridSize
    public var title: String
    public var pwd: String
    public var process: DaemonProcessInfo
    public var progress: DaemonProgress?
    /// The program-status records (#89), at most 256, by the spec's rules.
    public var programStatus: [DaemonProgramStatus]
    /// The shell is at its prompt (OSC 133), as far as the daemon's terminal knows.
    public var atPrompt: Bool
    public var attached: Bool
    public var exit: DaemonExit?
    /// Wall-clock start, ms since 1970.
    public var startedAtMs: UInt64
    /// Journal entries, bells and notifications waiting for the pane's next attach (#116).
    public var pending: Int?
    public init(id: DaemonPaneID, pid: Int32, size: DaemonGridSize, title: String, pwd: String, process: DaemonProcessInfo,
                progress: DaemonProgress?, programStatus: [DaemonProgramStatus], atPrompt: Bool, attached: Bool,
                exit: DaemonExit?, startedAtMs: UInt64, pending: Int? = nil) {
        self.id = id
        self.pid = pid
        self.size = size
        self.title = title
        self.pwd = pwd
        self.process = process
        self.progress = progress
        self.programStatus = programStatus
        self.atPrompt = atPrompt
        self.attached = attached
        self.exit = exit
        self.startedAtMs = startedAtMs
        self.pending = pending
    }
}

public struct DaemonStatus: Codable, Sendable {
    public var daemonPID: Int32
    public var protocolVersion: UInt32
    public var vtVersion: String
    public var panes: Int
    public var clients: Int
    public var exitWithClient: Bool
    public var signatureCheck: String
    /// The highest pane id ever handed out (persisted).
    public var lastPaneID: DaemonPaneID
    /// What the daemon read about the caller: its pid (from the audit token) and, when the
    /// signature could be read, its signing identifier.
    public var peerPID: Int32
    public var peerIdentifier: String?
    /// The daemon's generation token (#118), as in WELCOME.
    public var generation: String?
    public init(daemonPID: Int32, protocolVersion: UInt32, vtVersion: String, panes: Int, clients: Int, exitWithClient: Bool,
                signatureCheck: String, lastPaneID: DaemonPaneID, peerPID: Int32, peerIdentifier: String?,
                generation: String? = nil) {
        self.generation = generation
        self.daemonPID = daemonPID
        self.protocolVersion = protocolVersion
        self.vtVersion = vtVersion
        self.panes = panes
        self.clients = clients
        self.exitWithClient = exitWithClient
        self.signatureCheck = signatureCheck
        self.lastPaneID = lastPaneID
        self.peerPID = peerPID
        self.peerIdentifier = peerIdentifier
    }
}

// MARK: - While the app is away (#116)

/// One `dealer` call the CLI couldn't deliver to the app (its control socket wasn't answering),
/// kept by the daemon for the pane's next attach, where the app replays it through the same
/// controller methods as a live call. Only the calls Claude Code's hooks and `dealer run` jobs
/// make: `notify`, `agent-session` (recording or ending one) and `job-done`. In daemon memory
/// only, never on disk.
public struct DaemonJournalEntry: Codable, Sendable, Equatable {
    /// The only commands the daemon keeps. Everything else fails in the CLI as before.
    public static let commands: Set<String> = ["notify", "agent-session", "job-done"]
    public static let notifyStates: Set<String> = ["unread", "done", "waiting", "failed", "none"]
    /// At most this many per pane; the oldest go first.
    public static let maxPerPane = 256

    public var command: String
    /// When the daemon took it, ms since 1970 (set by the daemon).
    public var atMs: UInt64?
    // notify
    public var state: String?
    public var title: String?
    public var body: String?
    public var hold: Bool?
    /// The hook's `--internal-log-source` label (`claude:stop`).
    public var source: String?
    // agent-session
    public var agent: String?
    public var session: String?
    public var transcript: String?
    public var end: Bool?
    // job-done
    public var status: Int?
    /// Reserved (#122): whether something already posted a macOS notification for it.
    public var notified: Bool?

    public init(command: String) { self.command = command }

    /// Why the daemon refuses it, or nil.
    public func refusal() -> String? {
        guard Self.commands.contains(command) else {
            return "'\(command)' isn't kept while Dealer is closed (only \(Self.commands.sorted().joined(separator: ", ")))"
        }
        func long(_ v: String?, _ max: Int) -> Bool { (v?.utf8.count ?? 0) > max }
        if long(title, 1024) || long(body, 4096) || long(source, 64) || long(agent, 32) || long(session, 256) || long(transcript, 4096) {
            return "a field is too long"
        }
        switch command {
        case "notify":
            if let s = state, !Self.notifyStates.contains(s) { return "bad state '\(s)'" }
        case "agent-session":
            guard let a = agent, !a.isEmpty, let s = session, !s.isEmpty else { return "agent-session needs an agent and a session id" }
        case "job-done":
            guard status != nil else { return "job-done needs a status" }
        default: break
        }
        return nil
    }
}

/// An OSC 9 / OSC 777 desktop notification the program sent while no app was attached.
public struct DaemonNotification: Codable, Sendable, Equatable {
    public var title: String
    public var body: String
    public var atMs: UInt64
    public init(title: String, body: String, atMs: UInt64) { self.title = title; self.body = body; self.atMs = atMs }
}

/// What the app should show for a pane it attaches to (#116), in the attach REPLY. The journal,
/// bells and notifications are since the last attach and handed over once; `progress` and
/// `programStatus` are the pane's current state (a new surface doesn't get them from the snapshot).
public struct DaemonAwayReport: Codable, Sendable, Equatable {
    public var journal: [DaemonJournalEntry]
    /// BEL characters while detached.
    public var bells: Int
    /// At most 32, the latest.
    public var notifications: [DaemonNotification]
    public var progress: DaemonProgress?
    public var programStatus: [DaemonProgramStatus]
    public init(journal: [DaemonJournalEntry] = [], bells: Int = 0, notifications: [DaemonNotification] = [],
                progress: DaemonProgress? = nil, programStatus: [DaemonProgramStatus] = []) {
        self.journal = journal
        self.bells = bells
        self.notifications = notifications
        self.progress = progress
        self.programStatus = programStatus
    }
    public var isEmpty: Bool {
        journal.isEmpty && bells == 0 && notifications.isEmpty && progress == nil && programStatus.isEmpty
    }
}

// MARK: - Events

/// An EVENT frame. In stream order with OUTPUT: an event follows the output chunk that caused it.
public struct DaemonEventMessage: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case resized, title, pwd, progress, programStatus = "program_status", process, exited
        /// You were more than the daemon's limit behind and are cut off; reattach for a snapshot.
        case overflow
        /// Another connection attached to this pane; this one is closed.
        case replaced
    }
    public var nonce: UInt64
    public var type: Kind
    public var size: DaemonGridSize?
    public var title: String?
    public var pwd: String?
    public var progress: DaemonProgress?
    public var programStatus: DaemonProgramStatus?
    public var process: DaemonProcessInfo?
    public var exit: DaemonExit?
    public init(nonce: UInt64, type: Kind) { self.nonce = nonce; self.type = type }
}
