// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// The app's windows, one for each `id`. The app stays out of the Dock.
@MainActor final class Windows: NSObject, NSWindowDelegate {
    static let shared = Windows()
    private(set) var open: [String: NSWindow] = [:]

    /// - Parameter size: for a window that can be resized. Without it, the window follows its contents.
    func show(_ id: String, title: String, size: NSSize? = nil, _ view: () -> some View) {
        if open[id] == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: view()))
            w.title = title
            w.styleMask = size == nil ? [.titled, .closable, .miniaturizable] : [.titled, .closable, .miniaturizable, .resizable]
            if let size { w.setContentSize(size) }
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            open[id] = w
        }
        NSApp.activate(ignoringOtherApps: true)
        open[id]?.makeKeyAndOrderFront(nil)
    }
    func close(_ id: String) { open[id]?.close() }
    /// Forgets the window, so that its view stops updating.
    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, let id = open.first(where: { $0.value === w })?.key else { return }
        open[id] = nil
        DispatchQueue.main.async { w.contentViewController = nil }
    }

    func settings() { show("settings", title: "Outpost Monitor Settings") { SettingsView(store: .shared, alerts: Store.shared.alerts) } }
    func add() { show("add", title: "Add Machine") { AddMachineView(store: .shared) { Windows.shared.close("add") } } }
    func machine(_ name: String) { show("machine \(name)", title: name, size: NSSize(width: 640, height: 560)) { MachineView(store: .shared, name: name) } }
}
