// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// The app's windows, one for each `id`. The app stays out of the Dock.
@MainActor final class Windows: NSObject, NSWindowDelegate {
    static let shared = Windows()
    private(set) var open: [String: NSWindow] = [:]

    /// - Parameter size: for a window that can be resized. Without it, the window follows its contents.
    func show(_ id: String, title: String, size: NSSize? = nil, active: Bool = true, _ view: () -> some View) {
        if open[id] == nil {
            let c = NSHostingController(rootView: view())
            // Otherwise a window the user has resized would go back to the size of its contents.
            if size != nil { c.sizingOptions = [.minSize] }
            let w = NSWindow(contentViewController: c)
            w.title = title
            w.styleMask = size == nil ? [.titled, .closable, .miniaturizable] : [.titled, .closable, .miniaturizable, .resizable]
            if let size { w.setContentSize(size) }
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            open[id] = w
        }
        guard active else { open[id]?.orderFrontRegardless(); return }
        NSApp.activate(ignoringOtherApps: true)
        open[id]?.makeKeyAndOrderFront(nil)
    }

    /// The panel as a window. It opens again with the app, where it was, until it is closed.
    /// - Parameter active: false when the app opens it by itself, so it does not take over the keyboard.
    func panel(active: Bool = true) {
        let new = open["panel"] == nil, store = Store.shared
        let fit = new ? NSHostingView(rootView: Panel(store: store)).fittingSize : .zero
        show("panel", title: "Outpost Monitor", size: fit, active: active) { PinnedPanel(store: store) }
        guard new, let w = open["panel"] else { return }
        store.windowIsSeen = true
        w.setFrameUsingName(Self.frameName)
        // The screen it was on may be gone.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersection(w.frame).width > 80 && $0.visibleFrame.contains(NSPoint(x: w.frame.midX, y: w.frame.maxY - 10)) }) { w.setContentSize(fit); w.center() }
        w.setFrameAutosaveName(Self.frameName)
        keepInFront(store.pinInFront)
        UserDefaults.standard.set(true, forKey: "panelPinned")
    }
    private static let frameName = "PinnedPanel"
    func reopenPanel() { if UserDefaults.standard.bool(forKey: "panelPinned") { panel(active: false) } }
    func keepInFront(_ on: Bool) { open["panel"]?.level = on ? .floating : .normal }
    func close(_ id: String) { open[id]?.close() }
    /// Only asked when the user closes it. Quitting closes windows too, and then the panel should come back.
    func windowShouldClose(_ w: NSWindow) -> Bool {
        if w === open["panel"] { UserDefaults.standard.set(false, forKey: "panelPinned") }
        return true
    }
    /// Covered by other windows, minimized, or on another desktop.
    func windowDidChangeOcclusionState(_ n: Notification) {
        if let w = n.object as? NSWindow, w === open["panel"] { Store.shared.windowIsSeen = w.occlusionState.contains(.visible) }
    }
    /// Forgets the window, so that its view stops updating.
    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, let id = open.first(where: { $0.value === w })?.key else { return }
        open[id] = nil
        if id.hasPrefix("machine ") { MachineModel.open.object(forKey: id.dropFirst(8) as NSString)?.stop() }
        DispatchQueue.main.async { w.contentViewController = nil }
    }

    func settings() { show("settings", title: "Outpost Monitor Settings") { SettingsView(store: .shared, alerts: Store.shared.alerts) } }
    /// Opens the app that is set for .command files, Terminal unless the user chose another.
    func terminal(_ c: HostConfig) {
        guard let ssh = c.ssh, !ssh.isEmpty else { return }
        do { if !NSWorkspace.shared.open(try TerminalSession.write(c.name, ssh)) { throw CocoaError(.executableNotLoadable) } } catch { NSAlert(error: error).runModal() }
    }
    func add() { show("add", title: "Add Machine") { AddMachineView(store: .shared) { Windows.shared.close("add") } } }
    func renamed(_ old: String, _ new: String) {
        guard let w = open["machine \(old)"] else { return }
        w.close()
        // The list has the new name once this update is done.
        DispatchQueue.main.async { self.machine(new) }
    }
    /// - Parameter tab: what it shows, also when it is open already. Without one, it stays on its tab.
    func machine(_ name: String, tab: MachineModel.Tab? = nil) {
        show("machine \(name)", title: name, size: NSSize(width: 640, height: 560)) { MachineView(store: .shared, name: name, tab: tab) }
        if let tab { MachineModel.open.object(forKey: name as NSString)?.tab = tab }
    }
}
