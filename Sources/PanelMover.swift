// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Lets the user drag the menu bar panel by any part that is not a control. macOS puts that panel under
/// its icon each time it opens, and again when its size changes, so its place is set again after that. Main-thread only.
final class PanelMover {
    static let shared = PanelMover()
    private static let key = "panelPlace"
    private weak var window: NSWindow?
    private var observers: [NSObjectProtocol] = [], monitor: Any?, visible: NSKeyValueObservation?
    /// The top left corner it was dragged to; nil leaves it to macOS.
    private(set) var place: NSPoint?
    private var start: (mouse: NSPoint, corner: NSPoint)?, moving = false, placing = false
    var remembers: Bool { UserDefaults.standard.bool(forKey: "rememberPanelPlace") }
    /// Replaced in tests.
    var mouse: () -> NSPoint = { NSEvent.mouseLocation }

    func attach(_ w: NSWindow) {
        guard w !== window else { return }
        detach()
        window = w
        let c = NotificationCenter.default
        func on(_ n: Notification.Name, _ f: @escaping () -> Void) { observers.append(c.addObserver(forName: n, object: w, queue: nil) { _ in f() }) }
        on(NSWindow.didBecomeKeyNotification) { [weak self] in self?.opened() }
        on(NSWindow.didResizeNotification) { [weak self] in self?.restore() }
        on(NSWindow.didMoveNotification) { [weak self] in self?.restore() }
        on(NSWindow.didResignKeyNotification) { [weak self] in self?.start = nil; self?.moving = false }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { PanelMover.shared.handle($0) }
        // The panel stays in memory while it is closed.
        visible = w.observe(\.isVisible, options: .initial) { w, _ in if Store.shared.menuIsOpen != w.isVisible { Store.shared.menuIsOpen = w.isVisible } }
        if w.isVisible { opened() }
    }
    private func detach() {
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
    }

    private func opened() {
        place = remembers ? UserDefaults.standard.string(forKey: Self.key).map(NSPointFromString) : nil
        // The screen it was on may be gone.
        if let p = place, let w = window, !Self.reachable(p, width: w.frame.width, NSScreen.screens.map(\.visibleFrame)) { place = nil }
        restore()
    }
    /// Whether enough of the top is on a screen to drag it by.
    static func reachable(_ corner: NSPoint, width: Double, _ screens: [NSRect]) -> Bool {
        screens.contains { $0.intersection(NSRect(x: corner.x, y: corner.y - 30, width: width, height: 30)).width > 80 && corner.y - 30 >= $0.minY && corner.y <= $0.maxY + 1 }
    }
    private func restore() {
        guard let p = place, let w = window, !placing, !moving, NSPoint(x: w.frame.minX, y: w.frame.maxY) != p else { return }
        put(w, p)
    }
    private func put(_ w: NSWindow, _ corner: NSPoint) { placing = true; w.setFrameTopLeftPoint(corner); placing = false }

    /// Text that can be selected and scroll bars are dragged for their own reasons.
    private func isControl(_ e: NSEvent) -> Bool {
        var v = window?.contentView.flatMap { $0.hitTest($0.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow) }
        while let x = v { if x is NSTextView || x is NSTextField || x is NSScroller { return true }; v = x.superview }
        return false
    }

    /// Nil keeps the event from the panel.
    func handle(_ e: NSEvent) -> NSEvent? {
        guard let w = window, e.window === w else { return e }
        switch e.type {
        case .leftMouseDown:
            start = isControl(e) ? nil : (mouse(), NSPoint(x: w.frame.minX, y: w.frame.maxY)); moving = false
            return e
        case .leftMouseDragged:
            guard let s = start else { return e }
            let m = mouse(), dx = m.x - s.mouse.x, dy = m.y - s.mouse.y
            // A click may wobble a little.
            if !moving, hypot(dx, dy) < 5 { return e }
            moving = true
            put(w, NSPoint(x: s.corner.x + dx, y: s.corner.y + dy))
            return nil
        case .leftMouseUp:
            defer { start = nil; moving = false }
            guard moving else { return e }
            place = NSPoint(x: w.frame.minX, y: w.frame.maxY)
            if remembers { save() }
            // Let go outside, so a button the drag began on is not clicked.
            return NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -9999, y: -9999), modifierFlags: [], timestamp: e.timestamp, windowNumber: e.windowNumber, context: nil, eventNumber: e.eventNumber, clickCount: 0, pressure: 0)
        default: return e
        }
    }
    private func save() { if let place { UserDefaults.standard.set(NSStringFromPoint(place), forKey: Self.key) } }
    /// Starts with where it is now, if it was dragged.
    func setRemembers(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "rememberPanelPlace")
        UserDefaults.standard.removeObject(forKey: Self.key)
        if on { save() }
    }
}

/// Tells `PanelMover` which window the panel is in.
struct PanelWindowFinder: NSViewRepresentable {
    final class Finder: NSView {
        // Pictures and measuring use plain windows, or none.
        override func viewDidMoveToWindow() { if let w = window, !Store.testing || w is NSPanel { PanelMover.shared.attach(w) } }
    }
    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ v: NSView, context: Context) {}
}
