// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// Which machines fit when the menu bar shows at most `most` of them, 0 for all. Scrolling changes `first`.
func shownRange(count: Int, most: Int, first: Int) -> Range<Int> {
    guard most > 0, count > most else { return 0..<count }
    let start = min(max(0, first), count - most)
    return start..<start + most
}

/// Turns scrolling into whole machines: 1 is the next one, -1 the one before.
struct ScrollSteps {
    /// Points on a trackpad for one machine.
    static let each = 24.0
    private var sum = 0.0
    /// - Parameter precise: from a trackpad, with many small steps. A mouse wheel has one event for each notch.
    mutating func add(_ dx: Double, _ dy: Double, precise: Bool, begins: Bool = false) -> Int {
        // The direction already follows the user's setting: contents that move left or up show what comes later.
        let d = -(abs(dx) > abs(dy) ? dx : dy)
        if begins || d * sum < 0 { sum = 0 }
        guard precise else { sum = 0; return d == 0 ? 0 : d > 0 ? 1 : -1 }
        sum += d
        let n = (sum / Self.each).rounded(.towardZero)
        sum -= n * Self.each
        return Int(n)
    }
}

/// Scrolling over the menu bar item, which SwiftUI does not report. Main-thread only.
final class IconScroller {
    private var monitors: [Any] = [], steps = ScrollSteps()
    private let move: (Int) -> Void
    init(_ move: @escaping (Int) -> Void) { self.move = move }

    /// Only listens while there is something to scroll to. The system can own the item's window, so events for other apps count too.
    var on = false {
        didSet {
            guard on != oldValue else { return }
            monitors.forEach(NSEvent.removeMonitor); monitors = []
            guard on else { return }
            monitors = [NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.handle(e, at: NSEvent.mouseLocation); return e },
                        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] e in self?.handle(e, at: NSEvent.mouseLocation) }].compactMap { $0 }
        }
    }
    func handle(_ e: NSEvent, at p: NSPoint) {
        // After the fingers are lifted, it would run on to the end.
        guard e.momentumPhase == [], Self.isOverItem(p) else { return }
        let n = steps.add(e.scrollingDeltaX, e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas, begins: e.phase == .began)
        if n != 0 { move(n) }
    }
    static func isOverItem(_ p: NSPoint) -> Bool {
        // The menu bar is the top of a screen: most scrolling is ruled out here.
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }), p.y > s.frame.maxY - 50 else { return false }
        return NSApp.windows.contains { $0.className.contains("StatusBar") && NSMouseInRect(p, $0.frame, false) }
    }
}
