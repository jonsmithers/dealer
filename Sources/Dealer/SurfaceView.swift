import AppKit
import DealerDaemonProtocol
import GhosttyKit

/// An NSView hosting one libghostty surface. Handles keyboard (including IME),
/// mouse, sizing and focus; everything about layout lives elsewhere.
final class SurfaceView: NSView, NSTextInputClient {
    private(set) var surface: ghostty_surface_t?
    weak var pane: Pane?
    /// The daemon side of a remote surface (#113), nil for a local pty.
    private(set) var remote: RemoteSurfaceIO?

    var pwd: String?
    var onTitle: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onFocus: (() -> Void)?

    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    /// A lead surrogate from `insertText` waiting for its trail (Unicode Hex Input).
    private var leadSurrogate: UTF16Char?
    private var trackingArea: NSTrackingArea?
    private var cursor: NSCursor = .iBeam

    static func from(_ ud: UnsafeMutableRawPointer?) -> SurfaceView? {
        guard let ud else { return nil }
        return Unmanaged<SurfaceView>.fromOpaque(ud).takeUnretainedValue()
    }

    /// `env` is added to the child process environment (e.g. DEALER_PANE_ID).
    /// `command` replaces the shell (`dealer create --command`); the pane closes when it exits.
    /// `input` is written to the pty once the shell starts, as if typed (ghostty's `input` config;
    /// session restore's agent resume, #93). It replaces any `input` the ghostty config sets.
    /// With `remote` (#113) the surface has no pty: its program runs elsewhere and talks to it
    /// through `remote`, which this view keeps until it frees the surface. Then `command`, `env`,
    /// the directory and `input` are the plan's business (`LaunchPlan`), not the surface's.
    /// `deferred` (#117, lazy attach): a daemon pane not yet shown. No surface is made: the view is
    /// a placeholder until the layout first shows it (`setVisible(true)` → `onFirstShow`), and the
    /// pane's session then hands it a `RemoteSurfaceIO` (`attachDeferred`).
    init(workingDirectory: String?, env: [String: String] = [:], command: String? = nil, input: String? = nil,
         remote: RemoteSurfaceIO? = nil, deferred: Bool = false) {
        self.remote = deferred ? nil : remote
        isPlaceholder = deferred
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        registerForDraggedTypes(Array(Self.dropTypes))  // #51, SurfaceView+Drop.swift
        pwd = workingDirectory
        if deferred {
            LiveObjects.add(.surfaceView)
            updateTrackingAreas()
            return
        }

        surface = makeSurface(workingDirectory: workingDirectory, env: env, command: command,
                              input: remote == nil ? input : nil)
        // A conditional `theme = light:…,dark:…` follows the macOS appearance (#33).
        if let surface { ghostty_surface_set_color_scheme(surface, GhosttyRuntime.shared.colorScheme) }
        // Start occluded (#53): the layout unoccludes the panes it shows. A pane created out of
        // view otherwise draws a frame at its real size, and its layer keeps that buffer until shown.
        syncOcclusion()
        LiveObjects.add(.surfaceView)
        if surface != nil { LiveObjects.add(.ghosttySurface) }
        updateTrackingAreas()
    }

    private func makeSurface(workingDirectory: String?, env: [String: String], command: String?, input: String?) -> ghostty_surface_t? {
        let me = Unmanaged.passUnretained(self).toOpaque()
        let s = Self.withConfig(workingDirectory: workingDirectory, env: env, command: command, input: input) { cfg in
            cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
            cfg.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(nsview: me))
            cfg.userdata = me
            guard let remote else { return ghostty_surface_new(GhosttyRuntime.shared.app, &cfg) }
            return remote.withConfig(&cfg) { ghostty_surface_new(GhosttyRuntime.shared.app, &$0) }
        }
        remote?.attach(s)
        return s
    }

    /// A remote pane's resync (#115, decided in #109): frees the terminal and creates a new one from
    /// `io`'s snapshot, in this same view, so the pane, its views and everything holding them stay.
    /// Never a hot-swap into the old terminal. The new surface gets this view's size, scale,
    /// focus, visibility and color scheme. False (and nothing changes) for a local pane.
    /// How many times `replaceRemote` made a new terminal (self-test witness: a freed surface's
    /// address can come back for the next one).
    private(set) var surfaceGeneration = 0

    @discardableResult
    func replaceRemote(with io: RemoteSurfaceIO) -> Bool {
        guard remote != nil else { return false }
        if let old = surface {
            surface = nil
            remote?.detach()
            ghostty_surface_free(old)
            LiveObjects.remove(.ghosttySurface)
        }
        surfaceGeneration += 1
        installRemote(io)
        return true
    }

    // MARK: Lazy attach (#117)

    /// A daemon pane that hasn't been shown yet: no surface, no stream. Busy checks, the
    /// foreground process and the tty come from the daemon's metadata (`pane.daemon.info`) until
    /// `attachDeferred`.
    private(set) var isPlaceholder: Bool
    /// The layout showed the placeholder for the first time: the pane's session attaches it.
    /// Called once, synchronously, from `setVisible(true)`, after the layout sized the view.
    var onFirstShow: (() -> Void)?
    /// Shown in a placeholder whose attach failed (the program ended, the daemon is gone).
    private var placeholderLabel: NSTextField?

    /// The placeholder's surface, from `io` (its snapshot): the view becomes an ordinary remote pane.
    func attachDeferred(_ io: RemoteSurfaceIO) {
        guard isPlaceholder else { return }
        isPlaceholder = false
        placeholderLabel?.removeFromSuperview()
        placeholderLabel = nil
        installRemote(io)
    }

    /// A placeholder that will never attach says why, dimmed, in its middle. It stays surface-less.
    func showPlaceholderMessage(_ text: String) {
        let label = placeholderLabel ?? NSTextField(wrappingLabelWithString: "")
        label.stringValue = text
        label.alignment = .center
        label.font = Theme.Fonts.paneBar
        label.textColor = Theme.text.withAlphaComponent(0.6)
        if label.superview !== self { addSubview(label) }
        placeholderLabel = label
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if let l = placeholderLabel {
            let w = max(bounds.width - 40, 0)
            let h = l.sizeThatFits(NSSize(width: w, height: .greatestFiniteMagnitude)).height
            l.frame = CGRect(x: 20, y: (bounds.height - h) / 2, width: w, height: h)
        }
    }

    /// The terminal, attaching a placeholder first: for callers that need the terminal itself
    /// (`dealer send-text`, `read`, a job), which work on a hidden pane as before.
    var liveSurface: ghostty_surface_t? {
        if isPlaceholder, let wake = onFirstShow { onFirstShow = nil; wake() }
        return surface
    }

    /// The pane's foreground process group: libghostty's (the pty's, or the daemon's pushed one),
    /// or for a placeholder the daemon's metadata. 0 when unknown.
    var foregroundPID: Int32 {
        if let surface { return Int32(truncatingIfNeeded: ghostty_surface_foreground_pid(surface)) }
        return isPlaceholder ? pane?.daemon?.info?.process.foregroundPID ?? 0 : 0
    }

    /// The pane's tty (`/dev/ttysNNN`), from libghostty or a placeholder's metadata.
    var ttyName: String? {
        if let surface {
            let str = ghostty_surface_tty_name(surface)
            defer { ghostty_string_free(str) }
            guard let ptr = str.ptr, str.len > 0 else { return nil }
            return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(str.len)), as: UTF8.self)
        }
        guard isPlaceholder, let t = pane?.daemon?.info?.process.tty, !t.isEmpty else { return nil }
        return t
    }

    /// A placeholder's grid, as the daemon has it (the pty's size).
    var placeholderGrid: (columns: Int, rows: Int)? {
        guard isPlaceholder, let s = pane?.daemon?.info?.size else { return nil }
        return (Int(s.cols), Int(s.rows))
    }

    /// The new remote surface in this view: this view's size, scale, focus, visibility and color
    /// scheme. Shared by a resync and lazy attach.
    private func installRemote(_ io: RemoteSurfaceIO) {
        remote = io
        surface = makeSurface(workingDirectory: pwd, env: [:], command: nil, input: nil)
        guard let surface else { return }
        LiveObjects.add(.ghosttySurface)
        ghostty_surface_set_color_scheme(surface, GhosttyRuntime.shared.colorScheme)
        sentOcclusion = nil
        lastPushed = nil
        syncOcclusion()
        updateScale()
        pushSize()
        if hasFocus { ghostty_surface_set_focus(surface, true) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The surface config for these options, valid only inside `body` (ghostty copies what it needs
    /// during the call). Shared by `init` and `LaunchPlan` (#111), so a plan matches the surface.
    static func withConfig<T>(workingDirectory: String?, env: [String: String], command: String?, input: String?,
                              _ body: (inout ghostty_surface_config_s) -> T) -> T {
        var cfg = ghostty_surface_config_new()
        cfg.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        cfg.context = GHOSTTY_SURFACE_CONTEXT_SPLIT

        let cEnv = env.map { (strdup($0.key), strdup($0.value)) }
        defer { cEnv.forEach { free($0.0); free($0.1) } }
        var envVars = cEnv.map { ghostty_env_var_s(key: $0.0, value: $0.1) }
        cfg.env_var_count = envVars.count

        let cCommand = command.map { strdup($0) }
        defer { cCommand.map { free($0) } }
        cfg.command = UnsafePointer(cCommand ?? nil)
        let cInput = input.map { strdup($0) }
        defer { cInput.map { free($0) } }
        cfg.initial_input = UnsafePointer(cInput ?? nil)

        func make() -> T {
            envVars.withUnsafeMutableBufferPointer { buf in
                cfg.env_vars = buf.count > 0 ? buf.baseAddress : nil
                return body(&cfg)
            }
        }
        if let wd = workingDirectory, FileManager.default.fileExists(atPath: wd) {
            return wd.withCString { p in
                cfg.working_directory = p
                return make()
            }
        }
        return make()
    }

    deinit {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        LiveObjects.remove(.surfaceView)
        if let surface {
            remote?.detach()  // no feed may run during or after the free
            ghostty_surface_free(surface)
            LiveObjects.remove(.ghosttySurface)
        }
    }

    /// Frees the terminal now (shell, threads, renderer memory) and leaves an inert view. For the
    /// self-test, whose name table keeps closed panes' objects alive (#43); the app frees surfaces
    /// only in `deinit`.
    func freeSurface() {
        guard let s = surface else { return }
        surface = nil
        remote?.detach()
        ghostty_surface_free(s)
        LiveObjects.remove(.ghosttySurface)
    }

    var needsConfirmQuit: Bool {
        // A placeholder (#117) asks what ghostty would: busy unless the program exited or the
        // shell is at its prompt (OSC 133), as the daemon's terminal last saw it.
        if surface == nil, isPlaceholder, let info = pane?.daemon?.currentInfo { return info.exit == nil && !info.atPrompt }
        guard let surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    // MARK: Occlusion (#43, #54)
    //
    // One rule: libghostty is told a pane is visible only when the layout shows it AND its window
    // is visible (not minimized, not fully covered, not on another Space). Occluded surfaces stop
    // drawing and free their GPU swap chain; their shell, scrollback, size and attention go on.

    /// The layout's say: false for background tabs, parked decks, other workspaces, zoomed-away panes.
    /// False until the layout first shows the pane (#53), so a surface created out of view never draws.
    private(set) var layoutVisible = false
    /// The window's say, from `NSWindow.occlusionState` (see `WindowVisibility`).
    private(set) var windowVisible = true
    private var sentOcclusion: Bool?
    private var windowObservers: [NSObjectProtocol] = []

    /// What libghostty was last told: the pane is drawn.
    var isEffectivelyVisible: Bool { layoutVisible && windowVisible }

    func setVisible(_ visible: Bool) {
        layoutVisible = visible
        if visible, isPlaceholder, let wake = onFirstShow {
            onFirstShow = nil
            wake()  // lazy attach (#117): makes the surface, then syncOcclusion below shows it
        }
        syncOcclusion()
    }

    private func syncOcclusion() {
        let visible = isEffectivelyVisible
        guard let surface, sentOcclusion != visible else { return }
        sentOcclusion = visible
        ghostty_surface_set_occlusion(surface, visible)
        pushViewState()
        // ghostty's layer also draws synchronously from Core Animation's display callback when its
        // bounds change, and that path ignores occlusion: a hidden pane being sized (#45) would
        // rebuild its swap chain and keep the frame as layer contents (#53). So it's off while
        // occluded; on show, one display draws the first frame at the real size.
        layer?.needsDisplayOnBoundsChange = visible
        if visible { layer?.setNeedsDisplay() }
    }

    /// Re-reads the window's visibility. A view outside any window keeps its last state, so a
    /// reparent (moving a pane between decks or windows) doesn't flap occlusion.
    func updateWindowVisibility() {
        guard let window else { return }
        windowVisible = WindowVisibility.isVisible(window)
        syncOcclusion()
    }

    private func observeWindow() {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers = []
        guard let window else { return }
        let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                          NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification]
        windowObservers = names.map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWindowVisibility() }
            }
        }
        updateWindowVisibility()
    }

    func perform(_ action: String) {
        guard let surface else { return }
        _ = action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    // MARK: Sizing

    override var acceptsFirstResponder: Bool { true }
    /// Terminals stay out of the key-view loop (#101). Hiding the first responder hands focus to
    /// its next valid key view, and the loop AppKit builds when a window shows ran through every
    /// terminal in it: a tab or workspace switch then focused a terminal in another deck, which
    /// `becomeFirstResponder` reports as the user focusing it (that tab's memory, the workspace's
    /// focused pane, its mark). Out of the loop, a hidden terminal leaves the window as first
    /// responder, and the controller focuses the pane it means. Tab never moves between panes
    /// anyway: the terminal takes it.
    override var canBecomeKeyView: Bool { false }
    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        pushSize()
    }

    /// Self-test hook: how often the size pushed to libghostty changed (#97 checks that a zoom
    /// resizes a terminal once). A pass that re-sets the same frame pushes the same size again.
    private(set) var sizeChanges = 0
    private var lastPushed: CGSize?

    private func pushSize() {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        let px = convertToBacking(bounds.size)
        if px != lastPushed { sizeChanges += 1; lastPushed = px }
        ghostty_surface_set_size(surface, UInt32(px.width), UInt32(px.height))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        if window != nil { observeWindow() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    private func updateScale() {
        guard let surface, let window else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = window.backingScaleFactor
        CATransaction.commit()
        let s = window.backingScaleFactor
        ghostty_surface_set_content_scale(surface, s, s)
        if let id = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 {
            ghostty_surface_set_display_id(surface, id)
        }
        pushSize()
    }

    // MARK: Focus

    /// What libghostty was last told about focus (`ghostty_surface_set_focus`).
    private(set) var hasFocus = false

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let surface {
            ghostty_surface_set_focus(surface, true)
            hasFocus = true
            pushViewState()
            onFocus?()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let surface {
            ghostty_surface_set_focus(surface, false)
            hasFocus = false
            pushViewState()
        }
        return ok
    }

    /// A remote pane's daemon answers focus and visibility queries itself (#108, #114), so it's
    /// told whenever what libghostty was told changes. The reports themselves still come from this
    /// surface, as input.
    private func pushViewState() {
        remote?.onViewState?(hasFocus, sentOcclusion ?? false)
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways, .cursorUpdate], owner: self)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func cursorUpdate(with event: NSEvent) { cursor.set() }

    func setCursorShape(_ shape: ghostty_action_mouse_shape_e) {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT: cursor = .arrow
        case GHOSTTY_MOUSE_SHAPE_POINTER: cursor = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: cursor = .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB: cursor = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: cursor = .closedHand
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP: cursor = .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_COL_RESIZE, GHOSTTY_MOUSE_SHAPE_EW_RESIZE: cursor = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, GHOSTTY_MOUSE_SHAPE_NS_RESIZE: cursor = .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT: cursor = .iBeamCursorForVerticalLayout
        default: cursor = .iBeam
        }
        cursor.set()
    }

    private func sendPos(_ event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, p.x, p.y, Self.mods(event.modifierFlags))
    }

    private func button(_ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e, _ event: NSEvent) -> Bool {
        guard let surface else { return false }
        return ghostty_surface_mouse_button(surface, state, button, Self.mods(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        sendPos(event)
        _ = button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, event)
    }

    override func mouseUp(with event: NSEvent) {
        _ = button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, event)
        if let surface { ghostty_surface_mouse_pressure(surface, 0, 0) }
    }

    override func rightMouseDown(with event: NSEvent) {
        if !button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseDown(with: event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        if !button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseUp(with: event) }
    }

    override func otherMouseDown(with event: NSEvent) {
        _ = button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE, event)
    }

    override func otherMouseUp(with event: NSEvent) {
        _ = button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE, event)
    }

    override func mouseMoved(with event: NSEvent) { sendPos(event) }
    override func mouseDragged(with event: NSEvent) { sendPos(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPos(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPos(event) }
    override func mouseEntered(with event: NSEvent) { sendPos(event) }

    override func mouseExited(with event: NSEvent) {
        guard let surface, NSEvent.pressedMouseButtons == 0 else { return }
        ghostty_surface_mouse_pos(surface, -1, -1, Self.mods(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        var mods: Int32 = 0
        if event.hasPreciseScrollingDeltas {
            x *= 2
            y *= 2
            mods |= 1
        }
        let momentum: Int32
        switch event.momentumPhase {
        case .began: momentum = 1
        case .stationary: momentum = 2
        case .changed: momentum = 3
        case .ended: momentum = 4
        case .cancelled: momentum = 5
        case .mayBegin: momentum = 6
        default: momentum = 0
        }
        mods |= momentum << 1
        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    // MARK: Keyboard

    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var m = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { m |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { m |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { m |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { m |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(m)
    }

    private static func flags(_ mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var f = NSEvent.ModifierFlags()
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { f.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { f.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { f.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { f.insert(.command) }
        return f
    }

    private func keyEvent(_ action: ghostty_input_action_e, _ event: NSEvent, translationMods: NSEvent.ModifierFlags? = nil) -> ghostty_input_key_s {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = UInt32(event.keyCode)
        ev.mods = Self.mods(event.modifierFlags)
        // Heuristic from Ghostty: control and command never contribute to text translation.
        ev.consumed_mods = Self.mods((translationMods ?? event.modifierFlags).subtracting([.control, .command]))
        if event.type == .keyDown || event.type == .keyUp,
           let chars = event.characters(byApplyingModifiers: []),
           let cp = chars.unicodeScalars.first {
            ev.unshifted_codepoint = cp.value
        }
        return ev
    }

    /// Text to hand to ghostty for a key event; control characters and PUA
    /// function-key codepoints are encoded by ghostty itself.
    private static func characters(_ event: NSEvent) -> String? {
        guard let chars = event.characters else { return nil }
        if chars.count == 1, let s = chars.unicodeScalars.first {
            if s.value < 0x20 { return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control)) }
            if s.value >= 0xF700 && s.value <= 0xF8FF { return nil }
        }
        return chars
    }

    @discardableResult
    private func keyAction(_ action: ghostty_input_action_e, event: NSEvent, translationEvent: NSEvent? = nil, text: String? = nil, composing: Bool = false) -> Bool {
        guard let surface else { return false }
        var ev = keyEvent(action, event, translationMods: translationEvent?.modifierFlags)
        ev.composing = composing
        // Control characters (and DEL, 0x7F) are encoded by ghostty itself (`keyEventText` upstream).
        if let text, let first = text.unicodeScalars.first, first.value >= 0x20, first.value != 0x7F {
            return text.withCString { p in
                ev.text = p
                return ghostty_surface_key(surface, ev)
            }
        }
        return ghostty_surface_key(surface, ev)
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else {
            interpretKeyEvents([event])
            return
        }

        // Honour option-as-alt and friends when translating characters.
        let tmods = Self.flags(ghostty_surface_key_translation_mods(surface, Self.mods(event.modifierFlags)))
        var translationMods = event.modifierFlags
        for f in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if tmods.contains(f) { translationMods.insert(f) } else { translationMods.remove(f) }
        }
        let translationEvent: NSEvent
        if translationMods == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type, location: event.locationInWindow, modifierFlags: translationMods,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
        }

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }

        let hadMarked = markedText.length > 0
        interpretKeyEvents([translationEvent])
        syncPreedit(clearIfNeeded: hadMarked)

        let composing = markedText.length > 0 || hadMarked
        if let list = keyTextAccumulator, !list.isEmpty {
            for text in list {
                keyAction(action, event: event, translationEvent: translationEvent, text: text)
            }
        } else {
            keyAction(action, event: event, translationEvent: translationEvent,
                      text: Self.characters(translationEvent), composing: composing)
        }
    }

    override func keyUp(with event: NSEvent) {
        keyAction(GHOSTTY_ACTION_RELEASE, event: event)
    }

    override func flagsChanged(with event: NSEvent) {
        let mod: UInt32
        switch event.keyCode {
        case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        if hasMarkedText() { return }
        let pressed = Self.mods(event.modifierFlags).rawValue & mod != 0
        keyAction(pressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE, event: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, let surface else { return false }

        // Our own menu shortcuts (split, promote, fold, …) win over ghostty keybinds.
        if Self.performMenuKeyEquivalent(event) { return true }

        var ev = keyEvent(GHOSTTY_ACTION_PRESS, event)
        var flags = ghostty_binding_flags_e(0)
        let isBinding = (event.characters ?? "").withCString { p in
            ev.text = p
            return ghostty_surface_key_is_binding(surface, ev, &flags)
        }
        if isBinding {
            keyDown(with: event)
            return true
        }

        // Control combos like ctrl+return or ctrl+/ never reach keyDown otherwise.
        if event.modifierFlags.contains(.control) && !event.modifierFlags.contains(.command) {
            keyDown(with: event)
            return true
        }
        return false
    }

    /// Offers a key press to the main menu. With Control held, a real ⌃⇧R arrives with
    /// `charactersIgnoringModifiers` "r": AppKit drops the Shift, so an item for ⌃⇧R ("R" +
    /// `.control`) never matches it, and the key went to the shell as CSI 114;5u. Declaring the item
    /// "r" + ⌃⇧ instead would also catch plain ⌃R. So a ⌃⇧ press the menu misses is offered once
    /// more with Shift applied through the keyboard layout. (Synthetic `NSEvent(cgEvent:)` events
    /// carry "R" and match either way; only real key presses showed it.)
    static func performMenuKeyEquivalent(_ event: NSEvent) -> Bool {
        guard let menu = NSApp.mainMenu else { return false }
        if menu.performKeyEquivalent(with: event) { return true }
        let flags = event.modifierFlags
        guard flags.contains(.control), flags.contains(.shift),
              let shifted = event.characters(byApplyingModifiers: .shift), !shifted.isEmpty,
              shifted != event.charactersIgnoringModifiers,
              let retry = NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow, modifierFlags: flags,
                                           timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                                           characters: event.characters ?? "", charactersIgnoringModifiers: shifted,
                                           isARepeat: event.isARepeat, keyCode: event.keyCode)
        else { return false }
        return menu.performKeyEquivalent(with: retry)
    }

    // MARK: Edit menu

    @objc func copy(_ sender: Any?) { perform("copy_to_clipboard") }
    @objc func paste(_ sender: Any?) { perform("paste_from_clipboard") }
    @objc override func selectAll(_ sender: Any?) { perform("select_all") }

    // MARK: NSTextInputClient

    func hasMarkedText() -> Bool { markedText.length > 0 }

    func markedRange() -> NSRange {
        markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let s as NSAttributedString: markedText = NSMutableAttributedString(attributedString: s)
        case let s as String: markedText = NSMutableAttributedString(string: s)
        default: return
        }
        if keyTextAccumulator == nil { syncPreedit() }
    }

    func unmarkText() {
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        // ghostty reports a top-left origin; our view is flipped so that maps directly.
        let r = NSRect(x: x, y: y, width: w, height: max(h, 1))
        return window.convertToScreen(convert(r, to: nil))
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard NSApp.currentEvent != nil else { return }
        var chars: String
        switch string {
        case let s as NSAttributedString: chars = s.string
        case let s as NSString:
            // Unicode Hex Input commits a surrogate pair as two calls; join them (as Terminal.app,
            // a lone trail surrogate is dropped).
            if s.length == 1, UTF16.isLeadSurrogate(s.character(at: 0)) {
                leadSurrogate = s.character(at: 0)
                chars = ""
            } else if s.length == 1, UTF16.isTrailSurrogate(s.character(at: 0)) {
                chars = leadSurrogate.map { String(decoding: [$0, s.character(at: 0)], as: UTF16.self) } ?? ""
                leadSurrogate = nil
            } else {
                chars = s as String
                leadSurrogate = nil
            }
        default: return
        }
        unmarkText()
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(chars)
            return
        }
        // Committed text (IME, dictation, …) goes in as a key event so programs see typing, never
        // a paste (upstream #13817).
        guard let surface, !chars.isEmpty else { return }
        var ev = ghostty_input_key_s()
        ev.action = GHOSTTY_ACTION_PRESS
        ev.mods = GHOSTTY_MODS_NONE
        ev.consumed_mods = GHOSTTY_MODS_NONE
        _ = chars.withCString { p in
            ev.text = p
            return ghostty_surface_key(surface, ev)
        }
    }

    override func doCommand(by selector: Selector) {
        // Keys like return/backspace reach us here; ghostty already encoded them in keyDown.
    }

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let s = markedText.string
            s.withCString { ghostty_surface_preedit(surface, $0, UInt(s.utf8.count)) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}

extension SurfaceView {
    /// The terminal's text, as Ghostty's own app reads it: the active screen (what the program
    /// shows now, the alternate screen for a full-screen app, whatever the user has scrolled to),
    /// or with `scrollback` everything from the top of the scrollback. Nil without a surface.
    func readText(scrollback: Bool) -> String? {
        guard let surface = liveSurface else { return nil }
        let tag = scrollback ? GHOSTTY_POINT_SCREEN : GHOSTTY_POINT_ACTIVE
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, sel, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }
}
