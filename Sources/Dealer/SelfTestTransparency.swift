import AppKit
import GhosttyKit

// MARK: - Self-test section: background-opacity, background-blur and glass (#67, WindowTransparency.swift)

extension TerminalWindowController {
    /// ghostty's `background-opacity` / `background-blur` from a temp config (through
    /// `GhosttyRuntime.configFileOverride` and ⌘⇧,'s reload path): the `Theme.transparency` read,
    /// the window's opacity and background, the chrome drawn at the background's alpha around holes
    /// for the deck cards (PixelProbe on chrome views; terminals are Metal and render blank), the
    /// glass view in glass mode on macOS 26, and the way back to opaque rendering byte for byte as
    /// before. The blur itself and the glass's look are the window server's: screenshots only.
    /// Self-contained (`DEALER_SELFTEST_ONLY=transparency:`); restores the launch config.
    func transparencySelfTestSteps(_ t: SelfTestKit) {
        func all(_ problems: String?...) -> String? {
            let p = problems.compactMap { $0 }
            return p.isEmpty ? nil : p.joined(separator: "; ")
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("dealer-selftest-transparency-\(getpid())", isDirectory: true)
        let file = dir.appendingPathComponent("config")
        // Catppuccin Frappé's background and foreground, set directly (no theme lookup).
        let colors = "background = #303446\nforeground = #c6d0f5\n"
        func load(_ extra: String) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? (colors + extra).write(to: file, atomically: true, encoding: .utf8)
            GhosttyRuntime.configFileOverride = file.path
            GhosttyRuntime.shared.reloadConfig()
            layoutNow()
        }
        func hex(_ c: NSColor?) -> String {
            guard let c = c?.usingColorSpace(.sRGB) else { return "nil" }
            return c.hexString + String(format: "@%.2f", c.alphaComponent)
        }
        /// Same color and alpha within the probe's tolerance (alpha gets one more step: 8-bit storage).
        func same(_ a: NSColor?, _ b: NSColor) -> Bool {
            guard let x = a?.usingColorSpace(.sRGB), let y = b.usingColorSpace(.sRGB) else { return false }
            if y.alphaComponent < 0.01 { return x.alphaComponent < 0.01 }
            return PixelProbe.matches(x.withAlphaComponent(1), y.withAlphaComponent(1), tolerance: PixelProbe.tolerance * 2)
                && abs(x.alphaComponent - y.alphaComponent) <= PixelProbe.tolerance * 1.5
        }
        func expect(_ what: String, _ got: NSColor?, _ want: NSColor) -> String? {
            same(got, want) ? nil : "\(what) \(hex(got)) ≠ \(hex(want))"
        }

        var tab: Tab?
        func paneA() -> Pane { t.pane("tpA") }
        func paneB() -> Pane { t.pane("tpB") }
        func deckView() -> DeckView? { tab.flatMap { self.deck(of: $0) }?.view }
        func activeRow() -> WorkspaceRow? {
            (0..<workspaces.count).compactMap { self.workspaceSidebar.row(at: $0) as? WorkspaceRow }.first { $0.isActive }
        }
        func paneDividers() -> [DividerView] { deckView()?.content.subviews.compactMap { $0 as? DividerView } ?? [] }
        func gapLayer(_ d: DividerView) -> CALayer? { d.layer?.sublayers?.first { $0.name == "dealer.gapFill" } }

        /// The chrome a translucent window shows, at alpha `a` (1 = today's opaque colors), sampled
        /// where nothing else draws: the active tab, the strip past its "+", the sidebar row, the
        /// pane bar's right end, the 1pt gap between the two panes.
        func chromePixels(alpha a: CGFloat) -> String? {
            guard let dv = deckView() else { return "test tab is gone" }
            // The glass view is the window server's: an offscreen render draws a regular glass
            // opaque (a clear one blank), under the chrome fill. Leave it out of the samples, which
            // are about what the chrome itself draws. Take it out of the view tree for the samples,
            // then put the same view back in its place: hiding it isn't enough, a hidden regular
            // glass still renders opaque into `cacheDisplay` (macOS 27.2.1, #120).
            let backdrop = contentView.backdrop
            let glassView = backdrop.glassView
            if let g = glassView, g.superview === backdrop, let i = backdrop.subviews.firstIndex(of: g) {
                let above = i + 1 < backdrop.subviews.count ? backdrop.subviews[i + 1] : nil
                g.removeFromSuperview()
                defer { backdrop.addSubview(g, positioned: .below, relativeTo: above) }
                return sampleChrome(dv, alpha: a)
            }
            return sampleChrome(dv, alpha: a)
        }
        func sampleChrome(_ dv: DeckView, alpha a: CGFloat) -> String? {
            func at(_ c: NSColor) -> NSColor { c.withAlphaComponent(c.alphaComponent * a) }
            var p: [String?] = []
            // Tabs are the exception: fully opaque at any opacity (#67 follow-up), with a solid
            // chrome pill for inactive tabs while translucent (none when opaque, as before). A
            // connected active tab (#84) shows what its terminal shows instead (`connectedFill`).
            if let b = dv.strip.buttons.first(where: { $0.isActive }) {
                let want = b.style == .connected ? TabButton.connectedFill : Theme.surface
                p.append(expect("active tab", PixelProbe.sample(b, at: CGPoint(x: 4, y: b.bounds.midY)), want))
            } else { p.append("no active tab button") }
            if let b = dv.strip.buttons.first(where: { !$0.isActive }) {
                let pill = Theme.transparency.isTranslucent ? Theme.chrome : NSColor.clear
                p.append(expect("inactive tab", PixelProbe.sample(b, at: CGPoint(x: 4, y: b.bounds.midY)), pill))
            } else { p.append("no inactive tab button") }
            // The strip between two tabs is chrome at the window's alpha.
            let bs = dv.strip.buttons
            if bs.count >= 2 {
                let between = dv.strip.convert(CGPoint(x: (bs[0].frame.maxX + bs[1].frame.minX) / 2, y: dv.strip.bounds.midY), to: contentView)
                p.append(expect("strip between tabs", PixelProbe.sample(contentView, at: between), at(Theme.chrome)))
            }
            let past = dv.strip.convert(CGPoint(x: dv.strip.addButton.frame.maxX + 12, y: dv.strip.bounds.midY), to: contentView)
            p.append(expect("strip chrome", PixelProbe.sample(contentView, at: past), at(Theme.chrome)))
            if let row = activeRow() {
                // Its selection outline: outlines stay solid at any opacity (the row has no fill).
                p.append(expect("sidebar row outline", PixelProbe.sample(row, at: PixelProbe.outlinePoint(in: row)), Theme.text))
            } else { p.append("no active sidebar row") }
            let bar = paneA().view.bar
            p.append(expect("pane bar", PixelProbe.sample(bar, at: CGPoint(x: bar.bounds.maxX - 3, y: bar.bounds.midY)), at(Theme.paneBar)))
            let gapX = paneA().view.frame.maxX + 0.5
            p.append(expect("pane gap", PixelProbe.sample(dv.content, at: CGPoint(x: gapX, y: paneA().view.frame.midY)), at(Theme.divider)))
            return all(p.compactMap { $0 }.isEmpty ? nil : p.compactMap { $0 }.joined(separator: "; "))
        }
        /// Inside the deck card the window draws nothing under a terminal: the chrome fill has a hole
        /// at a pane's centre. (The content view itself can't be sampled there: a live surface's
        /// layer may or may not show up offscreen.)
        func cardIsHole() -> String? {
            let b = paneB().view, fill = contentView.backdrop.chrome
            let centre = b.convert(CGPoint(x: b.bounds.midX, y: b.bounds.midY), to: fill)
            let c = PixelProbe.sample(fill, at: centre)
            var p = [(c?.alphaComponent ?? 1) < 0.02 ? nil : "under a terminal the window should draw nothing, got \(hex(c))"]
            // #84: a connected active tab that shows its terminal is cut out with its card (its own
            // fill is the terminal's). #87: by default (`TabStyle.translucent == .opaque`) it's an
            // opaque tab like the others, on the chrome.
            if let a = deckView()?.strip.buttons.first(where: { $0.isActive }), a.style == .connected {
                let tc = PixelProbe.sample(fill, at: a.convert(CGPoint(x: a.bounds.midX, y: a.bodyHeight / 2), to: fill))
                let hole = (tc?.alphaComponent ?? 1) < 0.02
                p.append(hole == TabStyle.connectedMatchesTerminal ? nil
                         : hole ? "an opaque connected active tab should sit on the chrome, got a hole"
                         : "under a connected active tab the window should draw nothing, got \(hex(tc))")
            }
            return all(p.compactMap { $0 }.isEmpty ? nil : p.compactMap { $0 }.joined(separator: "; "))
        }
        func windowIs(opaque: Bool) -> String? {
            guard let w = window else { return "no window" }
            if opaque {
                return all(w.isOpaque ? nil : "the window should be opaque",
                           expect("window background", w.backgroundColor, Theme.chrome),
                           contentView.backdrop.isHidden ? nil : "the backdrop should be hidden",
                           contentView.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)).map { same($0, Theme.chrome) } == true
                               ? nil : "the content view should be filled with the chrome color",
                           deckView()?.content.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)).map { same($0, Theme.divider) } == true
                               ? nil : "the deck card should show the divider color",
                           paneB().view.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)).map { same($0, Theme.background) } == true
                               ? nil : "a pane should be backed by the terminal background",
                           paneDividers().contains { gapLayer($0).map { !$0.isHidden } ?? false } ? "no pane divider should paint its gap" : nil)
            }
            return all(w.isOpaque ? "the window should be non-opaque" : nil,
                       w.backgroundColor.alphaComponent <= 0.01 ? nil : "the window background should be (almost) clear, got \(hex(w.backgroundColor))",
                       contentView.backdrop.isHidden ? "the backdrop should show" : nil,
                       contentView.layer?.backgroundColor == nil ? nil : "the content view should have no fill of its own",
                       deckView()?.content.layer?.backgroundColor == nil ? nil : "the deck card should be clear",
                       paneB().view.layer?.backgroundColor == nil ? nil : "a pane should have no background of its own",
                       contentView.backdrop.chrome.holes.count == decks.count ? nil
                           : "one hole per deck card expected, got \(contentView.backdrop.chrome.holes.count) for \(decks.count)",
                       paneDividers().isEmpty ? "the split should have a divider" : nil,
                       paneDividers().allSatisfy { gapLayer($0).map { !$0.isHidden } ?? false } ? nil : "every pane divider should paint its gap")
        }
        func glass() -> NSView? { contentView.backdrop.glassView }
        func noGlass() -> String? { glass() == nil ? nil : "no glass view expected" }
        func glassIs(clear: Bool) -> String? {
            #if compiler(>=6.2)
            guard #available(macOS 26.0, *) else {
                return all(noGlass(), Theme.transparency.showsGlass ? "glass can't show before macOS 26" : nil,
                           blurRadius() == Transparency.glassFallbackRadius ? nil : "the fallback radius blur should be set")
            }
            guard let g = glass() as? NSGlassEffectView else { return "a glass view should be attached" }
            return all(g.superview === contentView.backdrop ? nil : "the glass should live in the backdrop",
                       g.frame == contentView.backdrop.bounds ? nil : "the glass should cover the window, \(g.frame) vs \(contentView.backdrop.bounds)",
                       contentView.backdrop.subviews.firstIndex(of: g)! < contentView.backdrop.subviews.firstIndex(of: contentView.backdrop.chrome)!
                           ? nil : "the glass should be under the chrome fill",
                       g.style == (clear ? .clear : .regular) ? nil : "the glass style should be \(clear ? "clear" : "regular")",
                       expect("glass tint", g.tintColor, Theme.background.withAlphaComponent(Theme.transparency.opacity)),
                       blurRadius() == 0 ? nil : "no radius blur under glass, got \(blurRadius().map(String.init) ?? "none")")
            #else
            return noGlass()
            #endif
        }
        func blurRadius() -> Int? { window.flatMap { WindowBlur.lastRadius[$0.windowNumber] } }
        func read(_ want: Transparency) -> String? {
            Theme.transparency == want ? nil : "Theme.transparency should be \(want), got \(Theme.transparency)"
        }

        var opaqueBytes: [Data?] = []
        var savedName: String?
        func chromeBytes() -> [Data?] {
            guard let dv = deckView() else { return [] }
            return [PixelProbe.pixels(dv.strip), activeRow().flatMap { PixelProbe.pixels($0) }, PixelProbe.pixels(paneA().view.bar)]
        }

        t.step("transparency: the user's own config never makes the self-test translucent", nil, {
            all(GhosttyRuntime.configFileOverride == nil ? nil : "expected the user's config to be loaded",
                Transparency.ignoresConfig ? nil : "the self-test should ignore the config's opacity and blur",
                read(Transparency()), self.window?.isOpaque == true ? nil : "the window should be opaque",
                self.contentView.backdrop.isHidden ? nil : "the backdrop should be hidden")
        }) {
            GhosttyRuntime.configFileOverride = nil
            GhosttyRuntime.shared.reloadConfig()
            self.layoutNow()
        }
        t.step("transparency: without background-opacity the window stays opaque, chrome as before", nil, {
            all(read(Transparency()), windowIs(opaque: true), chromePixels(alpha: 1), noGlass(),
                { let c = Theme.chrome; return Theme.fill(c) === c }() ? nil : "Theme.fill must hand back the color itself when opaque")
        }) {
            load("")
            guard let deck = self.focusedDeck else { return }
            self.newTab(in: deck)
            t.named(self.focusedPane, "tpA")
            tab = deck.activeTab
            self.split(paneA(), side: .right)
            t.named(self.focusedPane, "tpB")
            self.sidebarPreference = true
            // Fixed titles: the shells retitle the tab, pane bar and sidebar row once they start,
            // and step 11's byte comparison then failed on the changed text, not the drawing.
            paneA().customTitle = "tpA"
            paneB().customTitle = "tpB"
            tab?.customTitle = "tp"
            savedName = self.activeWorkspace.name
            self.activeWorkspace.name = "tp"
            self.refreshChrome()
            self.layoutNow()
            opaqueBytes = chromeBytes()
        }
        t.step("transparency: background-opacity = 0.85 makes the window translucent, chrome at 0.85", nil, {
            all(read(Transparency(opacity: 0.85, blur: .off)), windowIs(opaque: false), chromePixels(alpha: 0.85), cardIsHole(), noGlass())
        }) {
            load("background-opacity = 0.85\n")
        }
        t.step("transparency: text and the attention outline stay opaque over translucent chrome", nil, {
            guard let b = deckView()?.strip.buttons.first(where: { $0.isActive }) else { return "no active tab" }
            let edge = PixelProbe.sample(b, at: PixelProbe.outlinePoint(in: b))
            return all(edge.map { $0.alphaComponent > 0.99 } == true ? nil : "the outline should be opaque, got \(hex(edge))",
                       PixelProbe.isWaitingOutlined(b) ? nil : "the tab should read as waiting-outlined")
        }) {
            self.setAttention(.waiting, on: paneA())
            self.refreshChrome()
        }
        t.step("transparency: background-blur = 20 and = true read as radius blurs", nil, {
            read(Transparency(opacity: 0.85, blur: .radius(20)))
        }) {
            self.setAttention(.none, on: paneA())
            load("background-opacity = 0.85\nbackground-blur = 20\n")
        }
        t.step("transparency: background-blur = true is ghostty's radius 20; = 7 is 7", nil, {
            let t7 = Theme.transparency
            load("background-opacity = 0.85\nbackground-blur = true\n")
            return all(t7 == Transparency(opacity: 0.85, blur: .radius(7)) ? nil : "blur 7 read as \(t7)",
                       read(Transparency(opacity: 0.85, blur: .radius(20))), windowIs(opaque: false))
        }) {
            load("background-opacity = 0.85\nbackground-blur = 7\n")
        }
        t.step("transparency: macos-glass-regular attaches a regular glass view under the chrome", nil, {
            all(read(Transparency(opacity: 0.85, blur: .glassRegular)), windowIs(opaque: false), glassIs(clear: false),
                chromePixels(alpha: 0.85), cardIsHole())
        }) {
            load("background-opacity = 0.85\nbackground-blur = macos-glass-regular\n")
        }
        var firstGlass: NSView?
        t.step("transparency: macos-glass-clear switches the same glass view to clear", nil, {
            all(read(Transparency(opacity: 0.85, blur: .glassClear)), glassIs(clear: true),
                firstGlass == nil || glass() === firstGlass ? nil : "the glass view should be reused")
        }) {
            firstGlass = glass()
            load("background-opacity = 0.85\nbackground-blur = macos-glass-clear\n")
        }
        t.step("transparency: glass alone (opacity 1) still makes the window non-opaque, chrome opaque", nil, {
            all(read(Transparency(opacity: 1, blur: .glassClear)), windowIs(opaque: false), chromePixels(alpha: 1))
        }) {
            load("background-blur = macos-glass-clear\n")
        }
        t.step("transparency: where glass can't show, glass falls back to a radius-20 blur", nil, {
            all(noGlass(), Theme.transparency.showsGlass ? "glass shouldn't show in the fallback" : nil,
                blurRadius() == Transparency.glassFallbackRadius ? nil : "the fallback blur radius should be \(Transparency.glassFallbackRadius), got \(blurRadius().map(String.init) ?? "none")",
                windowIs(opaque: false))
        }) {
            Transparency.forceGlassFallback = true
            load("background-opacity = 0.85\nbackground-blur = macos-glass-regular\n")
        }
        t.step("transparency: reloading back to no opacity removes the glass and renders as before, byte for byte", nil, {
            let now = chromeBytes()
            return all(read(Transparency()), windowIs(opaque: true), noGlass(), chromePixels(alpha: 1),
                       now.count == 3 && !now.contains(nil) && now == opaqueBytes ? nil
                           : "the strip, sidebar row and pane bar should render exactly as before (differ: \((0..<min(now.count, opaqueBytes.count)).filter { now[$0] != opaqueBytes[$0] }), sizes \(now.map { $0?.count ?? -1 }) vs \(opaqueBytes.map { $0?.count ?? -1 }))")
        }) {
            Transparency.forceGlassFallback = false
            load("background-opacity = 0.85\nbackground-blur = macos-glass-regular\n")
            load("")
        }
        t.step("transparency: clean up (back to the launch config)", nil, {
            tab.flatMap { self.deck(of: $0) } == nil ? nil : "test tab should be closed"
        }) {
            if let tab { self.close(tab: tab) }
            self.activeWorkspace.name = savedName
            self.sidebarPreference = nil
            GhosttyRuntime.configFileOverride = nil
            try? fm.removeItem(at: dir)
            GhosttyRuntime.shared.reloadConfig()
            self.layoutNow()
        }
    }
}
