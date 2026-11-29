import AppKit

enum Axis: String, Codable {
    /// Children side by side.
    case row
    /// Children stacked.
    case col
}

enum Side: String, Codable {
    case left, right, top, bottom

    var axis: Axis { self == .left || self == .right ? .row : .col }
    /// True when the new node goes first (left/top) in its split.
    var isLeading: Bool { self == .left || self == .top }
}

/// A binary split tree. Used twice: panes inside a tab, and decks inside a window.
/// Nodes are reference types so that dividers, selections and fold origins can hold on to them.
final class Node<Leaf: AnyObject> {
    var leaf: Leaf?
    var axis: Axis = .row
    /// Fraction of the space given to `a`.
    var ratio: CGFloat = 0.5
    private(set) var a: Node?
    private(set) var b: Node?
    weak var parent: Node?

    init(_ leaf: Leaf) { self.leaf = leaf }

    init(axis: Axis, ratio: CGFloat, a: Node, b: Node) {
        self.axis = axis
        self.ratio = ratio
        self.a = a
        self.b = b
        a.parent = self
        b.parent = self
    }

    var isLeaf: Bool { leaf != nil }

    var leaves: [Leaf] {
        if let leaf { return [leaf] }
        return (a?.leaves ?? []) + (b?.leaves ?? [])
    }

    var root: Node {
        var n = self
        while let p = n.parent { n = p }
        return n
    }

    var sibling: Node? {
        guard let p = parent else { return nil }
        return p.a === self ? p.b : p.a
    }

    var isFirstChild: Bool { parent?.a === self }

    func node(for leaf: Leaf) -> Node? {
        if self.leaf === leaf { return self }
        return a?.node(for: leaf) ?? b?.node(for: leaf)
    }

    func contains(_ node: Node) -> Bool {
        var n: Node? = node
        while let x = n {
            if x === self { return true }
            n = x.parent
        }
        return false
    }

    private func replaceChild(_ old: Node, with new: Node) {
        if a === old { a = new } else if b === old { b = new } else { return }
        new.parent = self
    }

    /// Removes `node` from the tree rooted at `root`, collapsing its parent. Returns the new root.
    static func remove(_ node: Node, from root: Node) -> Node? {
        if node === root {
            node.parent = nil
            return nil
        }
        guard let parent = node.parent, let sibling = node.sibling else { return root }
        node.parent = nil
        if let gp = parent.parent {
            gp.replaceChild(parent, with: sibling)
            return root
        }
        sibling.parent = nil
        return sibling
    }

    /// Inserts `node` beside `target` on `side`. `fraction` is the share of the new split given to `node`.
    static func insert(_ node: Node, beside target: Node, side: Side, fraction: CGFloat = 0.5, root: Node) -> Node {
        let gp = target.parent
        let f = min(max(fraction, 0.1), 0.9)
        let split = side.isLeading
            ? Node(axis: side.axis, ratio: f, a: node, b: target)
            : Node(axis: side.axis, ratio: 1 - f, a: target, b: node)
        if let gp {
            gp.replaceChild(target, with: split)
            return root
        }
        return split
    }

    struct Divider {
        let node: Node
        let frame: CGRect
        /// The rect the split occupies, needed to turn a drag position into a ratio.
        let splitRect: CGRect
    }

    func layout(in rect: CGRect, gap: CGFloat, frames: inout [(Leaf, CGRect)], dividers: inout [Divider]) {
        if let leaf {
            frames.append((leaf, rect.integral))
            return
        }
        guard let a, let b else { return }
        let r0: CGRect, r1: CGRect, d: CGRect
        if axis == .row {
            let w = max(rect.width - gap, 0)
            let wa = (w * ratio).rounded()
            r0 = CGRect(x: rect.minX, y: rect.minY, width: wa, height: rect.height)
            d = CGRect(x: r0.maxX, y: rect.minY, width: gap, height: rect.height)
            r1 = CGRect(x: d.maxX, y: rect.minY, width: rect.maxX - d.maxX, height: rect.height)
        } else {
            let h = max(rect.height - gap, 0)
            let ha = (h * ratio).rounded()
            r0 = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ha)
            d = CGRect(x: rect.minX, y: r0.maxY, width: rect.width, height: gap)
            r1 = CGRect(x: rect.minX, y: d.maxY, width: rect.width, height: rect.maxY - d.maxY)
        }
        dividers.append(Divider(node: self, frame: d, splitRect: rect))
        a.layout(in: r0, gap: gap, frames: &frames, dividers: &dividers)
        b.layout(in: r1, gap: gap, frames: &frames, dividers: &dividers)
    }

    func frames(in rect: CGRect, gap: CGFloat) -> [(Leaf, CGRect)] {
        var f: [(Leaf, CGRect)] = []
        var d: [Divider] = []
        layout(in: rect, gap: gap, frames: &f, dividers: &d)
        return f
    }

    /// The outermost split above this node decides which window edge it belongs to.
    var outermostSide: Side? {
        var n = self
        while let p = n.parent {
            if p.parent == nil {
                let first = p.a === n
                return p.axis == .row ? (first ? .left : .right) : (first ? .top : .bottom)
            }
            n = p
        }
        return nil
    }
}

// MARK: - Panes, tabs, decks

final class Pane {
    /// Process-unique, exported to the shell as DEALER_PANE_ID for the control socket. A daemon
    /// pane's (#115) is the daemon's durable id, so it stays the same across relaunches.
    let id: Int
    /// The next locally numbered pane's id. Always above every daemon pane id this process has
    /// seen (`reserveIDs`), and the daemon's ids are drawn above it (`PersistentPanes.allocateID`),
    /// so the two never collide.
    private(set) static var nextID = 1
    /// Local ids start above `id` from now on.
    static func reserveIDs(through id: Int) { nextID = max(nextID, id + 1) }
    /// Environment added to each pane's shell. The control socket (#5) adds DEALER_SOCKET here.
    static func childEnvironment(_ id: Int) -> [String: String] {
        var env = ["DEALER_PANE_ID": String(id)]
        if let socket = ControlServer.shared.path { env["DEALER_SOCKET"] = socket }
        if let path = ControlServer.childPath { env["PATH"] = path }
        // Absolute path to this binary, which also acts as the `dealer` CLI (hooks use it, #12).
        if let exe = Bundle.main.executablePath { env["DEALER_CLI"] = exe }
        env.merge(ClaudeHooks.environment()) { $1 }
        env.merge(Demo.environment) { $1 }  // README demos (#26): neutral shell
        return env
    }
    let surface: SurfaceView
    let view: PaneView
    var shellTitle: String?
    /// Set by bells, desktop notifications and `dealer notify`; cleared on focus. See Attention.swift.
    /// Every clear passes here, so this is where the pane's banner is withdrawn (#78).
    var attention: Attention = .none {
        didSet {
            if attention == .none { attentionHeld = false }
            if attention == .none, oldValue != .none {
                AttentionNotifier.shared.withdraw(self, event: NotificationLog.clearCause ?? "attention-cleared")
                // Seen: OSC 7501's done and error records are dismissed with the mark (#89).
                programStatus.dismissFinished()
                programAttention = min(programAttention, programStatus.attentionLevel)
            }
        }
    }
    /// A mark set on the focused pane on purpose (Mark for Later, `dealer notify --hold`): looking at
    /// the pane doesn't clear it (re-focus, the window becoming key, the screen unlocking) until focus
    /// has left the pane; arriving back then clears it as usual. Dropped with the mark.
    var attentionHeld = false
    /// The program is reporting progress (OSC 9;4), e.g. an agent working. See AgentStatus.swift.
    var isReportingProgress = false
    /// The percentage of a determinate report (OSC 9;4;1;N), nil for indeterminate ones (#81).
    var progressPercent: Int?
    /// Whether the progress comes from Claude Code (#81, `ProgressSource`): picks the working mark.
    var progressFromClaude = false
    /// The foreground process group `progressFromClaude` was worked out for, so a report from the
    /// same job doesn't look again.
    var progressForeground: Int32 = 0
    /// The last title the program set started with Claude Code's working glyph (`◐ `/`◑ `), before
    /// `terminalTitle` stripped it: the fallback when the foreground process can't say (#81).
    var titleSaysClaudeWorking = false
    /// Drops progress nobody is reporting any more (#83, `ProgressSource.armTimeout`).
    var progressTimer: Timer?
    /// OSC 7501 records (#89, ProgramStatus.swift).
    let programStatus = ProgramStatusStore()
    /// The attention level 7501 last asked for, so it can lower only what it raised.
    var programAttention: Attention = .none
    /// The foreground process group when the last working/blocked report came in.
    var programReporter: Int32 = 0
    /// Checks that `programReporter` is still in the foreground (`ProgramStatus.armExitCheck`).
    var programExitTimer: Timer?

    /// A title as a program sets it (OSC 0/2), cleaned for display. Claude Code prefixes `◐ ` / `◑ `
    /// while it works; Dealer draws its own working spinner (#64), so that exact leading prefix is
    /// dropped (#75). A glyph elsewhere, and the idle `✳ `, stay. Applied once, where ghostty's
    /// SET_TITLE comes in, so the tab, pane bar, sidebar, Go to Pane and `dealer list` all agree.
    static func terminalTitle(_ raw: String) -> String {
        for prefix in claudeWorkingPrefixes where raw.hasPrefix(prefix) { return String(raw.dropFirst(prefix.count)) }
        return raw
    }
    static let claudeWorkingPrefixes = ["◐ ", "◑ "]

    var title: String {
        if let t = customTitle, !t.isEmpty { return t }
        if let t = shellTitle, !t.isEmpty { return t }
        if let pwd { return (pwd as NSString).lastPathComponent }
        return "shell"
    }

    /// `remote` (#113): the pane's program runs elsewhere (see `RemoteSurfaceIO`). `id`: a daemon
    /// pane's id (#115); nil numbers the pane locally. `deferred` (#117): a daemon pane restored
    /// out of view, a placeholder until first shown (`SurfaceView.isPlaceholder`).
    init(workingDirectory: String?, command: String? = nil, input: String? = nil, remote: RemoteSurfaceIO? = nil,
         id: Int? = nil, deferred: Bool = false) {
        if let id {
            self.id = id
            Pane.reserveIDs(through: id)
        } else {
            self.id = Pane.nextID
            Pane.nextID += 1
        }
        surface = SurfaceView(workingDirectory: workingDirectory ?? Demo.workingDirectory, env: Pane.childEnvironment(self.id),
                              command: command, input: input, remote: remote, deferred: deferred)
        view = PaneView()
        surface.pane = self
        view.pane = self
        view.addSubview(surface)
        LiveObjects.add(.pane)
    }

    deinit {
        progressTimer?.invalidate()
        programExitTimer?.invalidate()
        LiveObjects.remove(.pane)
    }

    var pwd: String? { surface.pwd }

    /// Set by `dealer rename`; wins over the title the shell sets.
    var customTitle: String?

    /// The pane's program runs in dealer-daemon (#115, PersistentPanes.swift): its session, which
    /// holds the stream. Nil for a local pane. Set by `DaemonPaneSession.bind`.
    var daemon: DaemonPaneSession?

    /// The Claude Code session running here, as the plugin's hooks report it (#93,
    /// AgentSession.swift). Saved with the session, so a relaunch can resume it.
    var agentSession: AgentSession?

    /// When the pane last took focus, as a process-wide sequence (0: never). The pane picker's
    /// empty query lists most recent first (#66).
    private(set) var focusSequence = 0
    private static var lastFocusSequence = 0
    func noteFocused() {
        Pane.lastFocusSequence += 1
        focusSequence = Pane.lastFocusSequence
    }
}

final class Tab {
    /// Stable for the tab's lifetime, for the control socket (`dealer`).
    let id = StableID.next(.tab)
    var root: Node<Pane>
    /// The pane that had focus last time this tab was active.
    weak var lastFocused: Pane?
    /// A title the user typed; otherwise the focused pane's title is used.
    var customTitle: String?
    /// The tab's own color (#9, Colors.swift). It belongs to the tab and moves with it.
    var color: NSColor?

    init(root: Node<Pane>) {
        self.root = root
        LiveObjects.add(.tab)
    }

    deinit { LiveObjects.remove(.tab) }

    var panes: [Pane] { root.leaves }

    var focusTarget: Pane? {
        if let p = lastFocused, root.node(for: p) != nil { return p }
        return panes.first
    }

    var title: String { customTitle ?? focusTarget?.title ?? "shell" }
}

/// Where a promoted deck came from, so fold can put it back.
enum FoldOrigin {
    /// A pane (or group of panes) promoted out of `tab`. `anchor` is the node it was split against.
    case panes(tab: WeakRef<Tab>, anchor: WeakRef<Node<Pane>>, side: Side, fraction: CGFloat)
    /// A whole tab promoted out of `deck`.
    case tab(deck: WeakRef<Deck>, index: Int)
}

final class WeakRef<T: AnyObject> {
    weak var value: T?
    init(_ value: T?) { self.value = value }
}

final class Deck {
    /// Stable for the deck's lifetime, for the control socket (`dealer`).
    let id = StableID.next(.deck)
    var tabs: [Tab] = []
    var activeIndex: Int = 0
    var colorIndex: Int
    var origin: FoldOrigin?
    lazy var view = DeckView(deck: self)

    init(colorIndex: Int) {
        self.colorIndex = colorIndex
        LiveObjects.add(.deck)
    }

    deinit { LiveObjects.remove(.deck) }

    var color: NSColor { Self.color(index: colorIndex) }
    static func color(index: Int) -> NSColor { Palette.deckColors[index % Palette.deckColors.count] }

    var activeTab: Tab? { tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil }

    func index(of tab: Tab) -> Int? { tabs.firstIndex { $0 === tab } }
}
