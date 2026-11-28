// What Dealer.app and dealer-daemon say to each other (#107). Empty until #114: both targets
// already depend on it, so the wire format has one home. Foundation only (the daemon links no
// AppKit), and no Ghostty module (the app links GhosttyKit, the daemon GhosttyVt, #110).

import Foundation

public enum DealerDaemonProtocol {}
