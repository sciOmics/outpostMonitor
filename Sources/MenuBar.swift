// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// A bar that can be shown for each machine in the menu bar.
enum Graph: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, disk, space
    var id: String { rawValue }
    var title: String {
        switch self { case .cpu: "CPU"; case .memory: "Memory"; case .gpu: "GPU"; case .disk: "Disk activity"; case .space: "Disk space" }
    }
    var short: String {
        switch self { case .cpu: "CPU"; case .memory: "MEM"; case .gpu: "GPU"; case .disk: "I/O"; case .space: "DSK" }
    }
    var color: NSColor {
        switch self { case .cpu: .systemBlue; case .memory: .systemGreen; case .gpu: .systemPurple; case .disk: .systemOrange; case .space: .systemTeal }
    }
    /// Nil when the machine has no such reading, for example no GPU.
    func value(_ s: Sample) -> Double? {
        switch self {
        case .cpu: s.cpu ?? 0
        case .memory: s.memFraction
        case .gpu: s.gpus.map(\.util).max()
        case .disk: s.busiest
        case .space: s.disks.map(\.fraction).max()
        }
    }
}

enum BarColor: String, CaseIterable, Identifiable {
    case mono, graph, load
    var id: String { rawValue }
    var title: String { switch self { case .mono: "None"; case .graph: "By graph"; case .load: "By level" } }
}

enum BarStyle: String, CaseIterable, Identifiable {
    case bars, lines, numbers
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    /// Space each graph takes, including the gap after it.
    var width: Double { switch self { case .bars: 5; case .lines: 25; case .numbers: 27 } }
}

/// Menu bar choices, remembered between launches.
struct MenuBarOptions {
    var color: BarColor { didSet { UserDefaults.standard.set(color.rawValue, forKey: "menuBarColor") } }
    var style: BarStyle { didSet { UserDefaults.standard.set(style.rawValue, forKey: "menuBarStyle") } }
    var graphs: Set<Graph> { didSet { UserDefaults.standard.set(graphs.map(\.rawValue), forKey: "menuBarGraphs") } }
    /// Names of machines left out of the menu bar; new machines are shown.
    var hidden: Set<String> { didSet { UserDefaults.standard.set(Array(hidden), forKey: "menuBarHidden") } }

    init() {
        let d = UserDefaults.standard
        color = d.string(forKey: "menuBarColor").flatMap(BarColor.init) ?? .mono
        style = d.string(forKey: "menuBarStyle").flatMap(BarStyle.init) ?? .bars
        graphs = d.stringArray(forKey: "menuBarGraphs").map { Set($0.compactMap(Graph.init)) } ?? [.cpu, .memory, .disk]
        hidden = Set(d.stringArray(forKey: "menuBarHidden") ?? [])
    }
}

/// Draws each shown machine's initial and its graphs. Faded when offline.
func menuBarIcon(_ hosts: [HostMonitor], _ options: MenuBarOptions, dark: Bool) -> NSImage {
    let cells: [(letter: String, live: Bool, bars: [(Graph, Double, [Double])])] = hosts.filter { !options.hidden.contains($0.config.name) }.map { h in
        let live = h.status == .live
        let bars = Graph.allCases.filter(options.graphs.contains).compactMap { g -> (Graph, Double, [Double])? in
            // Offline machines keep the bars they had, so the icon does not change width.
            guard let s = h.sample else { return g == .cpu || g == .memory ? (g, 0, []) : nil }
            let past = options.style == .lines && live ? h.recent.compactMap(g.value).map { min(1, max(0, $0)) } : []
            return g.value(s).map { (g, min(1, max(0, $0)), past) }
        }
        return (String(h.config.name.prefix(1)), live, bars)
    }
    // Always leave something to click.
    guard !cells.isEmpty else {
        let i = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "svg").flatMap(NSImage.init(contentsOf:)) ?? NSImage()
        i.isTemplate = true
        return i
    }
    let mono = options.color == .mono
    // Template images are tinted by macOS; colored ones must pick a readable text color here.
    let ink: NSColor = mono ? .black : dark ? .white : .black
    func width(_ n: Int) -> Double { 13 + Double(n) * options.style.width }
    let img = NSImage(size: NSSize(width: cells.reduce(0) { $0 + width($1.bars.count) }, height: 18), flipped: false) { _ in
        var x = 0.0
        for c in cells {
            (c.letter as NSString).draw(at: NSPoint(x: x + 1, y: 2), withAttributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: ink.withAlphaComponent(c.live ? 1 : 0.4)])
            for (j, (graph, v, past)) in c.bars.enumerated() {
                let left = x + 11 + Double(j) * options.style.width
                let color: NSColor = switch options.color {
                case .mono: ink
                case .graph: graph.color
                case .load: v >= 0.9 ? .systemRed : v >= 0.75 ? .systemOrange : .systemGreen
                }
                let track = ink.withAlphaComponent(c.live ? 0.28 : 0.15)
                switch options.style {
                case .bars:
                    let r = NSRect(x: left, y: 2, width: 4, height: 14)
                    track.setFill()
                    NSBezierPath(roundedRect: r, xRadius: 1, yRadius: 1).fill()
                    if c.live { color.setFill(); NSRect(x: r.minX, y: r.minY, width: r.width, height: max(1, r.height * v)).fill() }
                case .lines:
                    let r = NSRect(x: left, y: 2, width: 22, height: 14)
                    track.withAlphaComponent(0.12).setFill()
                    NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
                    guard past.count > 1 else { break }
                    let step = r.width / Double(HostMonitor.recentLength - 1), line = NSBezierPath()
                    for (i, p) in past.enumerated() {
                        let at = NSPoint(x: r.maxX - step * Double(past.count - 1 - i), y: r.minY + 0.5 + (r.height - 1) * p)
                        if i == 0 { line.move(to: at) } else { line.line(to: at) }
                    }
                    let area = line.copy() as! NSBezierPath
                    area.line(to: NSPoint(x: r.maxX, y: r.minY))
                    area.line(to: NSPoint(x: r.maxX - step * Double(past.count - 1), y: r.minY))
                    area.close()
                    color.withAlphaComponent(0.35).setFill(); area.fill()
                    color.setStroke(); line.lineWidth = 1; line.stroke()
                case .numbers:
                    let faded = c.live ? 1.0 : 0.4
                    (graph.short as NSString).draw(at: NSPoint(x: left, y: 9), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 6.5, weight: .medium), .foregroundColor: ink.withAlphaComponent(0.7 * faded)])
                    ((c.live ? "\(Int((v * 100).rounded()))%" : "–") as NSString).draw(at: NSPoint(x: left, y: -1), withAttributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: color.withAlphaComponent(faded)])
                }
            }
            x += width(c.bars.count)
        }
        return true
    }
    img.isTemplate = mono
    return img
}

/// The menu bar can be dark while the rest of the Mac is light, depending on the wallpaper.
func menuBarIsDark() -> Bool {
    let bar = NSApp.windows.first { $0.className.contains("StatusBar") }
    return (bar?.contentView?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
}

struct OptionsView: View {
    @ObservedObject var store: Store
    @ObservedObject var alerts: Alerts

    private static let columns = Array(repeating: GridItem(.fixed(95), spacing: 4, alignment: .leading), count: 3)
    private func has<T>(_ path: WritableKeyPath<MenuBarOptions, Set<T>>, _ v: T, inverted: Bool = false) -> Binding<Bool> {
        Binding(get: { store.options[keyPath: path].contains(v) != inverted },
                set: { on in if on != inverted { store.options[keyPath: path].insert(v) } else { store.options[keyPath: path].remove(v) } })
    }
    /// Listed in menu bar order: the top one is leftmost.
    private var machines: some View {
        Grid(alignment: .center, horizontalSpacing: 14, verticalSpacing: 3) {
            GridRow {
                Text("Top is leftmost").gridColumnAlignment(.leading)
                Text("Menu bar"); Text("Alerts"); Text("Order")
            }.foregroundStyle(.secondary).font(.system(size: 10))
            ForEach(store.hosts) { h in
                let n = h.config.name
                GridRow {
                    Text(n).lineLimit(1).frame(maxWidth: 110, alignment: .leading)
                    Toggle("Show \(n) in the menu bar", isOn: has(\.hidden, n, inverted: true)).labelsHidden()
                    Toggle("Alert me about \(n)", isOn: Binding(get: { !alerts.muted.contains(n) }, set: { on in if on { alerts.muted.remove(n) } else { alerts.muted.insert(n) } }))
                        .labelsHidden().disabled(!alerts.enabled)
                    HStack(spacing: 2) {
                        Button { store.move(h, by: -1) } label: { Image(systemName: "chevron.up") }
                            .disabled(h.id == store.hosts.first?.id).accessibilityLabel("Move \(n) left").help("Move left in the menu bar")
                        Button { store.move(h, by: 1) } label: { Image(systemName: "chevron.down") }
                            .disabled(h.id == store.hosts.last?.id).accessibilityLabel("Move \(n) right").help("Move right in the menu bar")
                    }
                }
            }
        }
    }

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("Style").foregroundStyle(.secondary)
                Picker("Style", selection: $store.options.style) { ForEach(BarStyle.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            GridRow {
                Text("Color").foregroundStyle(.secondary)
                Picker("Color", selection: $store.options.color) { ForEach(BarColor.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            GridRow {
                Text("Graphs").foregroundStyle(.secondary)
                LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 4) {
                    ForEach(Graph.allCases) { g in
                        Toggle(isOn: has(\.graphs, g)) {
                            HStack(spacing: 4) {
                                if store.options.color == .graph { Circle().fill(Color(nsColor: g.color)).frame(width: 7, height: 7) }
                                Text(g.title)
                            }
                        }
                    }
                }
            }
            GridRow {
                Text("Alerts").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Toggle("Notify me when a machine goes offline", isOn: $alerts.enabled)
                        Button("Test") { alerts.sendTest() }.disabled(!alerts.enabled)
                    }
                    if alerts.enabled && alerts.blocked {
                        Text("Notifications are off for this app, so alerts stay in the corner of the screen until clicked. To change that: System Settings > Notifications.")
                            .foregroundStyle(.secondary).frame(width: 290, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                Text("Machines").foregroundStyle(.secondary)
                machines
            }
        }
        .toggleStyle(.checkbox).controlSize(.small).font(.system(size: 11)).padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.05)))
    }
}
