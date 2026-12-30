// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var alerts: Alerts

    private func has<T>(_ path: WritableKeyPath<MenuBarOptions, Set<T>>, _ v: T, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { store.options[keyPath: path].contains(v) != inverted },
                set: { on in if on != inverted { store.options[keyPath: path].insert(v) } else { store.options[keyPath: path].remove(v) } })
    }
    /// A column title that switches the whole column on, or off when it is all on.
    private func title(_ short: String, _ help: String, color: Color? = nil, _ boxes: [Binding<Bool>]) -> some View {
        Button {
            let on = !boxes.allSatisfy(\.wrappedValue)
            boxes.forEach { $0.wrappedValue = on }
        } label: {
            HStack(spacing: 2) {
                if let color { Circle().fill(color).frame(width: 5, height: 5) }
                Text(short).fixedSize()
            }.frame(minWidth: 28)
        }.buttonStyle(.plain).help("\(help): click to change it for every machine").accessibilityLabel("\(help), every machine")
    }
    /// Names of machines with a reading, and of those not heard from yet.
    private func having(_ test: (Sample) -> Bool) -> [String] {
        store.hosts.filter { $0.sample.map(test) ?? true }.map(\.config.name)
    }
    /// In place of a checkbox for a reading the machine does not have.
    private func missing(_ title: String, _ n: String) -> some View {
        Text("–").foregroundStyle(.tertiary).help("\(n) has no reading for this").accessibilityLabel("\(title): \(n) has no reading for this")
    }
    private func bar(_ g: Graph, _ n: String) -> Binding<Bool> {
        Binding(get: { store.options.shows(g, n) }, set: { store.options.set(g, n, $0) })
    }
    private func part(_ i: PanelItem, _ n: String) -> Binding<Bool> {
        Binding(get: { store.options.shows(i, n) }, set: { store.options.set(i, n, $0) })
    }
    private func alert(_ n: String) -> Binding<Bool> {
        Binding(get: { !alerts.muted.contains(n) }, set: { on in if on { alerts.muted.remove(n) } else { alerts.muted.insert(n) } })
    }

    /// Listed in menu bar order: the top one is leftmost.
    private var machines: some View {
        let names = store.hosts.map(\.config.name)
        return Grid(alignment: .center, horizontalSpacing: 5, verticalSpacing: 4) {
            GridRow {
                Text("Left to right").fixedSize().gridColumnAlignment(.leading)
                if store.tableForPanel {
                    ForEach(PanelItem.allCases) { i in title(i.short, i.title, having(i.available).map { part(i, $0) }) }
                } else {
                    title("Show", "Show in the menu bar", names.map { has(\.hidden, $0, inverted: true) })
                    ForEach(Graph.allCases) { g in
                        title(g.short, g.title, color: store.options.color == .graph ? Color(nsColor: store.options.nsColor(g.slot)) : nil, having { g.value($0) != nil }.map { bar(g, $0) })
                    }
                }
                title("Alert", "Offline alerts", names.map(alert)).disabled(!alerts.enabled)
                Text("Order")
            }.foregroundStyle(.secondary).font(.system(size: 10))
            ForEach(store.hosts) { h in
                let n = h.config.name
                GridRow {
                    Text(n).lineLimit(1).truncationMode(.tail).frame(width: 70, alignment: .leading).help(n)
                    if store.tableForPanel {
                        ForEach(PanelItem.allCases) { i in
                            if let s = h.sample, !i.available(s) { missing(i.title, n) } else {
                                Toggle("\(i.title) of \(n) in the panel", isOn: part(i, n))
                            }
                        }
                    } else {
                        let shown = has(\.hidden, n, inverted: true)
                        Toggle("Show \(n) in the menu bar", isOn: shown)
                        ForEach(Graph.allCases) { g in
                            if let s = h.sample, g.value(s) == nil { missing(g.title, n) } else {
                                Toggle("\(g.title) of \(n) in the menu bar", isOn: bar(g, n)).disabled(!shown.wrappedValue)
                            }
                        }
                    }
                    Toggle("Alert me about \(n)", isOn: alert(n)).disabled(!alerts.enabled)
                    HStack(spacing: 2) {
                        Button { store.move(h, by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(h.id == store.hosts.first?.id).accessibilityLabel("Move \(n) left").help("Move left in the menu bar")
                        Button { store.move(h, by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(h.id == store.hosts.last?.id).accessibilityLabel("Move \(n) right").help("Move right in the menu bar")
                    }.buttonStyle(.borderless)
                }.labelsHidden()
            }
        }
    }

    /// The color wells of the chosen color mode.
    private func wells(_ slots: [(ColorSlot, String)]) -> some View {
        HStack(spacing: 12) {
            ForEach(slots, id: \.0) { slot, name in
                HStack(spacing: 4) {
                    ColorPicker(name, selection: Binding(get: { Color(nsColor: store.options.nsColor(slot)) }, set: { store.options.colors[slot.rawValue] = NSColor($0).hex }),
                                supportsOpacity: false).labelsHidden()
                    Text(name).fixedSize()
                }
            }
        }
    }
    /// Puts the colors of the chosen mode back to the usual ones.
    private var reset: some View {
        let slots = store.options.color == .load ? ColorSlot.levels : Graph.allCases.map(\.slot)
        return Button("Reset colors") { slots.forEach { store.options.colors[$0.rawValue] = nil } }
            .disabled(!slots.contains { store.options.colors[$0.rawValue] != nil })
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 8, content: content)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.05)))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let e = store.configError { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            section("Menu bar graphs") {
                Picker("Style", selection: $store.options.style) { ForEach(BarStyle.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).fixedSize()
                HStack {
                    Picker("Color", selection: $store.options.color) { ForEach(BarColor.allCases) { Text($0.title).tag($0) } }
                        .pickerStyle(.segmented).fixedSize()
                    if store.options.color != .mono { reset }
                }
                switch store.options.color {
                case .mono: EmptyView()
                case .graph: wells(Graph.allCases.map { ($0.slot, $0.short) })
                case .load: wells([(.normal, "Normal"), (.high, "From 75%"), (.critical, "From 90%")])
                }
            }
            section("Machines") {
                Picker("Show", selection: $store.tableForPanel) { Text("In the menu bar").tag(false); Text("In the panel").tag(true) }
                    .pickerStyle(.segmented).fixedSize()
                machines
                HStack {
                    Button("Edit machine list") { NSWorkspace.shared.open([Store.configURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: .init()) }
                    Button("Reload") { store.reload() }.help("Read the machine list again and reconnect")
                }
            }
            section("General") {
                Toggle("Open at login", isOn: Binding(get: { store.opensAtLogin }, set: { store.setOpensAtLogin($0) }))
                HStack {
                    Toggle("Notify me when a machine goes offline", isOn: $alerts.enabled).fixedSize()
                    Button("Test") { alerts.sendTest() }.disabled(!alerts.enabled)
                }
                if alerts.enabled && alerts.blocked {
                    Text("Notifications are off for this app, so alerts stay in the corner of the screen until clicked. To change that: System Settings > Notifications.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox).controlSize(.small).font(.system(size: 11))
        .padding(16).frame(width: 440)
    }
}

/// The Settings window. One at a time, and the app stays out of the Dock.
@MainActor final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(store: .shared, alerts: Store.shared.alerts)))
            w.title = "Outpost Monitor Settings"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
