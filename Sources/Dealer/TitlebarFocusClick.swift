import AppKit

/// macOS 27's titlebar focus click (#120).
///
/// Since macOS 27 a titled window's frame view carries a single-click gesture recognizer (AppKit's
/// `_handleTitledFrameSingleClickGesture:`, which makes the window key). Only while the window is
/// not key, it claims a click anywhere in the titlebar band, content views under a transparent
/// titlebar included (titlebar strips, top-bar pills, group labels, the titlebar switcher). It
/// delays primary mouse events, and once it recognizes the click, the view under it never gets the
/// press or the release. In normal use that's the first click into a background window: it focuses
/// the window and does nothing else.
///
/// Self-test and demo windows are never key (the app doesn't activate, #100), so every click a step
/// sent into the titlebar row was eaten. `ignored` turns the recognizer off there, which is what a
/// key window gets: the recognizer doesn't even try in one. One switch, like `Confirmation.skip`.
/// It applies to self-test windows only; what real (non-key) windows should do is #121.
enum TitlebarFocusClick {
    static let action = "_handleTitledFrameSingleClickGesture:"
    /// On in self-test (and demo) mode only.
    static let ignored = SelfTest.enabled

    /// The recognizer(s) on `window`'s frame view; empty before macOS 27, or if AppKit renames it
    /// (the self-test's `titlebar tabs:` section checks for that).
    static func recognizers(in window: NSWindow) -> [NSGestureRecognizer] {
        window.contentView?.superview?.gestureRecognizers.filter { $0.action.map(NSStringFromSelector) == action } ?? []
    }

    /// Called on every layout pass: cheap (a frame view has a handful of recognizers), and it also
    /// covers a frame view that AppKit set up, or replaced, after the window was created.
    static func apply(to window: NSWindow?) {
        guard ignored, let window else { return }
        for r in recognizers(in: window) where r.isEnabled { r.isEnabled = false }
    }
}
