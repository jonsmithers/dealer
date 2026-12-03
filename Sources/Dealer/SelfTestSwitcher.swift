import AppKit
import GhosttyKit

// MARK: - Self-test section: workspace switcher mode, sidebar vs top-bar pills (issue #8)

extension TerminalWindowController {
    func switcherSelfTestSteps(_ t: SelfTestKit) {
        let sb = workspaceSidebar
        let bar = workspaceBar
        let g = Self.deckGap
        let w = Theme.Metrics.sidebarWidth
        func tree() -> String { describeWorkspaces(name: t.name) }
        func expect(_ e: String) -> String? { tree() == e ? nil : "expected workspaces \(e)\n         got      \(tree())" }
        func all(_ problems: String?...) -> String? {
            let p = problems.compactMap { $0 }
            return p.isEmpty ? nil : p.joined(separator: "; ")
        }
        func near(_ a: CGFloat, _ b: CGFloat, _ what: String) -> String? { abs(a - b) < 0.5 ? nil : "\(what): \(a), expected \(b)" }
        /// #7's check: the waiting outline in exactly Theme.attentionWaiting (SelfTestPixels.swift).
        func outlined(_ v: NSView?) -> Bool { PixelProbe.isWaitingOutlined(v) }
        func toggleEnabled() -> Bool {
            validateWorkspaceMenuItem(NSMenuItem(title: "", action: #selector(toggleWorkspaceSidebar(_:)), keyEquivalent: "")) ?? true
        }
        /// #13: a ⌘/ keystroke into a terminal pane, the way a real one travels (`pressMenuKeyForTest`,
        /// SelfTestShortcuts.swift). A chain member that also answers the selector (NSWindow has its
        /// own `toggleSidebar:`) wins. Returns whether the item ⌘/ matched was enabled for its target.
        @discardableResult func pressCmdSlash() -> Bool {
            pressMenuKeyForTest("/", .command, keyCode: 44, surface: (self.focusedPane ?? t.pane("srv")).surface)
        }

        var before = ""
        var problem: String?
        var srvWidth: CGFloat = 0
        var srvSurface: ghostty_surface_t?

        t.step("switcher: sidebar mode by default, sidebar shown and pinned open", nil, {
            all(Settings.workspaceSwitcher == .sidebar ? nil : "default should be sidebar",
                !sb.isHidden && bar.isHidden && !self.sidebarToggle.isHidden ? nil : "sidebar + toggle should show, pills not",
                near(self.deckArea.minX, g + w + g, "deck area minX"))
        }) {
            self.newWorkspace(nil)
            t.named(self.focusedPane, "t2")
            self.activateWorkspace(index: 0)
            self.sidebarPreference = true
            self.layoutNow()
        }
        t.step("switcher: ⌘/ (main menu key equivalent) hides the sidebar", nil, {
            all(problem, sb.isHidden && self.sidebarPreference == false ? nil : "⌘/ should hide the sidebar",
                near(self.deckArea.minX, g, "deck area minX"))
        }) {
            problem = pressCmdSlash() ? nil : "⌘/ should match an enabled Show/Hide Workspace Sidebar item"
        }
        t.step("switcher: ⌘/ shows it again", nil, {
            all(!sb.isHidden && self.sidebarPreference == true ? nil : "⌘/ should show the sidebar",
                near(self.deckArea.minX, g + w + g, "deck area minX"))
        }) {
            pressCmdSlash()
        }
        t.step("switcher: going to top bar is live; tree and surfaces untouched, decks widen", nil, {
            all(expect(before),
                sb.isHidden && self.sidebarToggle.isHidden && !bar.isHidden ? nil : "pills should show, sidebar and toggle not",
                bar.button(at: 1) != nil ? nil : "two pills expected",
                near(self.deckArea.minX, g, "deck area minX"),
                near(t.pane("srv").view.frame.width - srvWidth, w + g, "srv widened by"),
                t.pane("srv").surface.surface == srvSurface ? nil : "srv's surface was replaced",
                self.sidebarPreference == true ? nil : "the window's sidebar choice should be kept")
        }) {
            before = tree()
            srvWidth = t.pane("srv").view.frame.width
            srvSurface = t.pane("srv").surface.surface
            Settings.workspaceSwitcher = .top
        }
        t.step("switcher: ⌘/ is disabled in top-bar mode and does nothing", nil, {
            all(problem, toggleEnabled() ? "⌘/ should be disabled" : nil,
                self.sidebarPreference == true && sb.isHidden && !bar.isHidden ? nil : "⌘/ must not change anything",
                near(self.deckArea.minX, g, "deck area minX"))
        }) {
            problem = pressCmdSlash() ? "the ⌘/ item should be disabled" : nil
        }
        t.step("switcher: clicking a pill switches workspace", nil, { expect("1:Deck0[*srv, Row(srv2, edit)] | *2:Deck0[*t2]") }) {
            if let b = bar.button(at: 1) { self.clickForTest(b) }
        }
        t.step("switcher: drag a pill past the next one to reorder", nil, { expect("1:Deck0[*t2] | *2:Deck0[*srv, Row(srv2, edit)]") }) {
            guard let b0 = bar.button(at: 0), let b1 = bar.button(at: 1) else { return }
            self.dragForTest(b0, to: b1.convert(CGPoint(x: b1.bounds.maxX - 2, y: b1.bounds.midY), to: nil))
        }
        t.step("switcher: drop a tab on a pill (DragController) moves it to that workspace", nil, {
            expect("1:Deck0[t2, *Row(srv2, edit)] | *2:Deck0[*srv]")
        }) {
            self.activateWorkspace(index: 1)
            guard let tab = self.locate(t.pane("srv2"))?.tab, let pill = bar.button(at: 0) else { return }
            let from = t.pane("srv").view.convert(CGPoint(x: 40, y: 40), to: nil)
            self.dragControllerForTest(.tab(tab), from: from, to: pill)
        }
        t.step("switcher: waiting attention outlines the pill", nil, {
            all(outlined(bar.button(at: 0)) ? nil : "workspace 1's pill should have the waiting outline",
                outlined(bar.button(at: 1)) ? "workspace 2's pill should not" : nil)
        }) {
            self.setAttention(.waiting, on: t.pane("t2"))
        }
        t.step("switcher: back to sidebar is live; the kept choice reopens it; the row shows attention", nil, {
            all(expect("1:Deck0[t2, *Row(srv2, edit)] | *2:Deck0[*srv]"),
                !sb.isHidden && !self.sidebarToggle.isHidden && bar.isHidden ? nil : "sidebar + toggle should show, pills not",
                near(self.deckArea.minX, g + w + g, "deck area minX"),
                t.pane("srv").surface.surface == srvSurface ? nil : "srv's surface was replaced",
                PixelProbe.hasWaitingDot(sb.row(at: 0)) ? nil : "workspace 1's row should have the large waiting dot (#91)",
                toggleEnabled() ? nil : "⌘/ should be enabled again")
        }) {
            Settings.workspaceSwitcher = .sidebar
        }
        t.step("switcher: clicking a row switches workspace", nil, { expect("*1:Deck0[t2, *Row(srv2, edit)] | 2:Deck0[*srv]") }) {
            if let r = sb.row(at: 0) { self.clickForTest(r) }
        }
        t.step("switcher: back to one workspace, automatic sidebar", nil, {
            all(expect("*1:Deck0[*srv]"), sb.isHidden ? nil : "automatic sidebar should hide with one workspace")
        }) {
            self.setAttention(.none, on: t.pane("t2"))
            self.sidebarPreference = nil
            if let home = self.workspace(of: t.pane("srv")) {
                self.activate(home)
                self.workspaces.filter { $0 !== home }.forEach { self.remove(workspace: $0) }
            }
        }
    }
}
