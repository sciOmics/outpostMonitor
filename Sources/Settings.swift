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

    static func hasHealth(_ s: Sample) -> Bool { !s.arrays.isEmpty || !s.drives.isEmpty || !s.containers.isEmpty || s.upkeep?.failed != nil }

    private func rename(_ h: HostMonitor) {
        let a = NSAlert(), f = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        f.stringValue = h.config.name
        a.messageText = "Rename \(h.config.name)"
        a.informativeText = "Its settings and history move to the new name. If there is history under that name already, both are kept."
        a.accessoryView = f; a.window.initialFirstResponder = f
        a.addButton(withTitle: "Rename"); a.addButton(withTitle: "Cancel")
        while a.runModal() == .alertFirstButtonReturn {
            guard let e = store.rename(h, to: f.stringValue) else { return }
            a.informativeText = e
        }
    }

    private func remove(_ h: HostMonitor) {
        let a = NSAlert(), n = h.config.name
        a.messageText = "Remove \(n) from Outpost Monitor?"
        a.informativeText = "Nothing changes on the machine itself." + (h.config.snmp != nil ? " Its SNMP login is deleted from your Mac's keychain." : "") + " Its saved history stays on this Mac until it expires."
        a.addButton(withTitle: "Remove"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { store.remove(h) }
    }
    private func health(_ n: String) -> Binding<Bool> {
        Binding(get: { !alerts.healthMuted.contains(n) }, set: { on in if on { alerts.healthMuted.remove(n) } else { alerts.healthMuted.insert(n) } })
    }
    private func name(_ n: String) -> Binding<String> {
        Binding(get: { store.options.labels[n] ?? "" }, set: { store.options.labels[n] = $0.isEmpty ? nil : String($0.prefix(MenuBarOptions.longestLabel)) })
    }
    /// Empty and 0 both mean off.
    private func limit(_ l: Limit, _ n: String) -> Binding<String> {
        Binding(get: { let v = alerts.limit(l, n); return v == 0 ? "" : "\(v)" },
                set: { alerts.limits[n, default: [:]][l.rawValue] = min(150, Int($0.filter(\.isNumber).prefix(3)) ?? 0) })
    }

    /// Listed in menu bar order: the top one is leftmost.
    private var machines: some View {
        let names = store.hosts.map(\.config.name)
        return Grid(alignment: .center, horizontalSpacing: 5, verticalSpacing: 4) {
            GridRow {
                Text("Left to right").fixedSize().gridColumnAlignment(.leading)
                switch store.table {
                case .panel:
                    ForEach(PanelItem.allCases) { i in title(i.short, i.title, having(i.available).map { part(i, $0) }) }
                case .menuBar:
                    Text("Name").frame(width: 74, alignment: .leading)
                    title("Show", "Show in the menu bar", names.map { has(\.hidden, $0, inverted: true) })
                    ForEach(Graph.allCases) { g in
                        title(g.short, g.title, color: store.options.color == .graph ? Color(nsColor: store.options.nsColor(g.slot)) : nil, having { g.value($0) != nil }.map { bar(g, $0) })
                    }
                case .alerts:
                    title("Offline", "Offline alerts", names.map(alert))
                    title("Health", "Alerts about drives, containers and services", having(Self.hasHealth).map(health))
                    ForEach(Limit.allCases) { l in Text(l.short).fixedSize().help("\(l.title): alert at or above this. Empty means no alert.") }
                }
                Text("Order")
            }.foregroundStyle(.secondary).font(.system(size: 10))
            ForEach(store.hosts) { h in
                let n = h.config.name
                GridRow {
                    Text(n).lineLimit(1).truncationMode(.tail).frame(width: 70, alignment: .leading).help(n)
                    switch store.table {
                    case .panel:
                        ForEach(PanelItem.allCases) { i in
                            if let s = h.sample, !i.available(s) { missing(i.title, n) } else {
                                Toggle("\(i.title) of \(n) in the panel", isOn: part(i, n))
                            }
                        }
                    case .menuBar:
                        TextField(String(n.prefix(1)), text: name(n)).frame(width: 74).accessibilityLabel("Name of \(n) in the menu bar")
                        let shown = has(\.hidden, n, inverted: true)
                        Toggle("Show \(n) in the menu bar", isOn: shown)
                        ForEach(Graph.allCases) { g in
                            if let s = h.sample, g.value(s) == nil { missing(g.title, n) } else {
                                Toggle("\(g.title) of \(n) in the menu bar", isOn: bar(g, n)).disabled(!shown.wrappedValue)
                            }
                        }
                    case .alerts:
                        Toggle("Alert me when \(n) is offline", isOn: alert(n))
                        if let s = h.sample, !Self.hasHealth(s) { missing("Drives, containers and services", n) } else {
                            Toggle("Alert me about drives, containers and services of \(n)", isOn: health(n))
                        }
                        ForEach(Limit.allCases) { l in
                            if let s = h.sample, l.values(s).isEmpty { missing(l.title, n) } else {
                                TextField("off", text: limit(l, n)).multilineTextAlignment(.trailing).frame(width: 38).accessibilityLabel("\(l.title) limit of \(n)")
                            }
                        }
                    }
                    HStack(spacing: 2) {
                        Button { store.move(h, by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(h.id == store.hosts.first?.id).accessibilityLabel("Move \(n) left").help("Move left in the menu bar")
                        Button { store.move(h, by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(h.id == store.hosts.last?.id).accessibilityLabel("Move \(n) right").help("Move right in the menu bar")
                    }.buttonStyle(.borderless)
                }.labelsHidden()
            }
        }.textFieldStyle(.roundedBorder)
    }

    /// The color wells of the chosen color mode.
    private func wells(_ slots: [(ColorSlot, String)]) -> some View {
        HStack(spacing: 7) {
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
        // Scrolls when it is taller than the screen.
        ScrollView { sections }.scrollBounceBehavior(.basedOnSize)
            .frame(width: 590).frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 900) - 40).fixedSize(horizontal: true, vertical: true)
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let e = store.configError { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            section("Menu bar graphs") {
                Picker("Style", selection: $store.options.style) { ForEach(BarStyle.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).fixedSize()
                HStack {
                    Picker("Names", selection: $store.options.place) { ForEach(NamePlace.allCases) { Text($0.title).tag($0) } }
                        .pickerStyle(.segmented).fixedSize().disabled(store.options.style == .numbers)
                    if store.options.style == .numbers { Text("Always beside numbers").foregroundStyle(.secondary) }
                }
                HStack {
                    Picker("Color names", selection: $store.options.nameHeat) { ForEach(NameHeat.allCases) { Text($0.title).tag($0) } }.fixedSize()
                    if store.options.nameHeat != .off {
                        Picker("by", selection: $store.options.nameMetric) { ForEach(Graph.allCases) { Text($0.title).tag($0) } }.fixedSize()
                    }
                }.pickerStyle(.menu)
                    .help("Green, orange from 75% and red from 90%. For temperature: orange near a machine’s alert limit and red at it. Machines without the reading keep the usual color.")
                HStack {
                    Picker("Show at most", selection: $store.options.most) { ForEach(MenuBarOptions.mostChoices, id: \.self) { Text($0 == 0 ? "All machines" : $0 == 1 ? "1 machine" : "\($0) machines").tag($0) } }
                        .pickerStyle(.menu).fixedSize()
                    if store.options.most > 0 { Text("Scroll over them in the menu bar to see the others.").foregroundStyle(.secondary) }
                }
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
            section("Panel") {
                Picker("Layout", selection: $store.options.columns) {
                    Text("Automatic").tag(0); Text("1 column").tag(1); Text("2 columns").tag(2); Text("3 columns").tag(3)
                }.pickerStyle(.segmented).fixedSize()
                Picker("Clicking a machine", selection: $store.options.click) { ForEach(ClickAction.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).fixedSize()
                Toggle("Remember where I drag the panel", isOn: $store.remembersPlace)
                    .help("Off: it opens under its menu bar icon every time")
            }
            section("Machines") {
                Picker("Machines", selection: $store.table) { ForEach(Store.Table.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).fixedSize().labelsHidden()
                machines.disabled(store.table == .alerts && !alerts.enabled)
                if store.table == .alerts {
                    Text("Temperatures and memory must stay at the limit for 3 minutes, disks for one. Clear a limit to switch it off. Health covers RAID, NAS drives, containers and services that fail.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Add machine…") { Windows.shared.add() }
                    Menu("Rename") { ForEach(store.hosts) { h in Button(h.config.name + "…") { rename(h) } } }.fixedSize().disabled(store.hosts.isEmpty)
                    Menu("Remove") { ForEach(store.hosts) { h in Button(h.config.name + "…") { remove(h) } } }.fixedSize().disabled(store.hosts.isEmpty)
                    Button("Edit list") { NSWorkspace.shared.open([Store.configURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: .init()) }
                    Button("Reload") { store.reload() }.help("Read the machine list again and reconnect")
                }
            }
            section("History") {
                HStack {
                    Picker("Keep readings and events for", selection: $store.keepDays) {
                        Text("Off").tag(0); Text("7 days").tag(7); Text("30 days").tag(30); Text("90 days").tag(90)
                    }.fixedSize()
                    Button("Show files") { store.showHistoryFiles() }
                }
                Text("One line a minute for each machine, as CSV files on this Mac. Older ones are deleted once a day. The graph button in the panel shows them.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            section("General") {
                Picker("Update every", selection: $store.every) { ForEach(HostMonitor.choices, id: \.self) { Text("\($0) seconds").tag($0) } }
                    .pickerStyle(.segmented).fixedSize()
                Text("Slower means less work for this Mac and for the computers it watches.").foregroundStyle(.secondary)
                Toggle("Open at login", isOn: Binding(get: { store.opensAtLogin }, set: { store.setOpensAtLogin($0) }))
                HStack {
                    Toggle("Send alerts", isOn: $alerts.enabled).fixedSize()
                    Button("Test") { alerts.sendTest() }.disabled(!alerts.enabled)
                }
                ReleaseSettings(releases: store.releases)
                if alerts.enabled && alerts.blocked {
                    Text("Notifications are off for this app, so alerts stay in the corner of the screen until clicked. To change that: System Settings > Notifications.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox).controlSize(.small).font(.system(size: 11))
        .padding(16).frame(width: 590)
    }
}

struct ReleaseSettings: View {
    @ObservedObject var releases: ReleaseChecker
    var body: some View {
        HStack {
            Toggle("Check for new versions once a day", isOn: $releases.daily).fixedSize()
            Button("Check now") { releases.check() }.disabled(releases.checking)
        }
        HStack(spacing: 5) {
            Text("This is version \(releases.current). \(releases.status)").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if releases.available != nil { Link("What’s new", destination: Release.page) }
        }
        Text("Asks GitHub for the newest version number. Nothing is downloaded or installed, and nothing about your machines is sent.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
