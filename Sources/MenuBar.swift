// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// A bar that can be shown for each machine in the menu bar.
enum Graph: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, vram, temperature, disk, space
    var id: String { rawValue }
    var title: String {
        switch self { case .cpu: "CPU"; case .memory: "Memory"; case .gpu: "GPU"; case .vram: "GPU memory"; case .temperature: "Temperature"; case .disk: "Disk activity"; case .space: "Disk space" }
    }
    var short: String {
        switch self { case .cpu: "CPU"; case .memory: "MEM"; case .gpu: "GPU"; case .vram: "VRAM"; case .temperature: "TEMP"; case .disk: "I/O"; case .space: "DSK" }
    }
    var slot: ColorSlot { ColorSlot(rawValue: rawValue)! }
    /// Nil when the machine has no such reading, for example no GPU. A temperature is full at the limit
    /// of the part it is from.
    func value(_ s: Sample, limits: (Limit) -> Int = { $0.usual }) -> Double? {
        switch self {
        case .cpu: s.cpu ?? 0
        case .memory: s.memFraction
        case .gpu: s.gpus.map(\.util).max()
        case .vram: s.gpus.filter { $0.memTotal > 0 }.map { $0.memUsed / $0.memTotal }.max()
        case .temperature: Limit.hottestPart(s, limits: limits)?.share
        case .disk: s.busiest
        case .space: s.disks.map(\.fraction).max()
        }
    }
}

extension Graph {
    /// How high this reading is, for the color of a machine's name. Nil when the machine has no such reading.
    func heat(_ s: Sample, limits: (Limit) -> Int) -> Heat? {
        if self == .temperature { return Limit.hottestPart(s, limits: limits)?.heat }
        return value(s).map(Heat.init(share:))
    }
}

/// A part of a machine's card in the panel. Warnings, such as a degraded RAID, always show.
enum PanelItem: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, disk, space, network, upkeep
    var id: String { rawValue }
    var title: String { self == .network ? "Network and load" : self == .upkeep ? "Health and upkeep" : Graph(rawValue: rawValue)!.title }
    var short: String { self == .network ? "NET" : self == .upkeep ? "HLT" : Graph(rawValue: rawValue)!.short }
    func available(_ s: Sample) -> Bool { self == .upkeep ? s.upkeep != nil || !s.drives.isEmpty : self == .network || Graph(rawValue: rawValue)!.value(s) != nil }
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

enum NamePlace: String, CaseIterable, Identifiable {
    case beside, under
    var id: String { rawValue }
    var title: String { self == .beside ? "Beside graphs" : "Under graphs" }
}

/// What clicking a machine in the panel does.
enum ClickAction: String, CaseIterable, Identifiable {
    case window, expand
    var id: String { rawValue }
    var title: String { self == .window ? "Opens its window" : "Expands its card" }
}

/// What is shown where, remembered between launches.
struct MenuBarOptions {
    var color: BarColor { didSet { UserDefaults.standard.set(color.rawValue, forKey: "menuBarColor") } }
    var style: BarStyle { didSet { UserDefaults.standard.set(style.rawValue, forKey: "menuBarStyle") } }
    var click: ClickAction { didSet { UserDefaults.standard.set(click.rawValue, forKey: "panelClick") } }
    /// Machines of which the panel shows only the name.
    var collapsed: Set<String> { didSet { UserDefaults.standard.set(collapsed.sorted(), forKey: "panelCollapsed") } }
    /// Columns of machines in the panel; 0 is automatic.
    var columns: Int { didSet { UserDefaults.standard.set(columns, forKey: "panelColumns") } }
    var place: NamePlace { didSet { UserDefaults.standard.set(place.rawValue, forKey: "menuBarNamePlace") } }
    var nameHeat: NameHeat { didSet { UserDefaults.standard.set(nameHeat.rawValue, forKey: "menuBarNameHeat") } }
    /// The reading that colors the names.
    var nameMetric: Graph { didSet { UserDefaults.standard.set(nameMetric.rawValue, forKey: "menuBarNameMetric") } }
    /// How many machines the menu bar shows; 0 is all of them.
    var most: Int { didSet { UserDefaults.standard.set(most, forKey: "menuBarMost") } }
    static let mostChoices = Array(0...10)
    /// Names shown in the menu bar instead of a machine's initial.
    var labels: [String: String] { didSet { UserDefaults.standard.set(labels, forKey: "menuBarLabels") } }
    /// Colors chosen in place of the usual ones, as "#RRGGBB".
    var colors: [String: String] { didSet { UserDefaults.standard.set(colors, forKey: "menuBarColors") } }
    /// Graphs of machines that have no choice of their own yet.
    let usualGraphs: Set<Graph>
    var graphs: [String: Set<Graph>] { didSet { Self.save(graphs, "menuBarMachineGraphs") } }
    /// Parts left out of each machine's card; anything new is shown.
    var panelHidden: [String: Set<PanelItem>] { didSet { Self.save(panelHidden, "panelHidden") } }
    /// Names of machines left out of the menu bar; new machines are shown.
    var hidden: Set<String> { didSet { UserDefaults.standard.set(Array(hidden), forKey: "menuBarHidden") } }

    init() {
        let d = UserDefaults.standard
        color = d.string(forKey: "menuBarColor").flatMap(BarColor.init) ?? .mono
        style = d.string(forKey: "menuBarStyle").flatMap(BarStyle.init) ?? .bars
        usualGraphs = d.stringArray(forKey: "menuBarGraphs").map { Set($0.compactMap(Graph.init)) } ?? [.cpu, .memory, .disk]
        click = d.string(forKey: "panelClick").flatMap(ClickAction.init) ?? .window
        collapsed = Set(d.stringArray(forKey: "panelCollapsed") ?? [])
        columns = min(3, max(0, d.integer(forKey: "panelColumns")))
        place = d.string(forKey: "menuBarNamePlace").flatMap(NamePlace.init) ?? .beside
        nameHeat = d.string(forKey: "menuBarNameHeat").flatMap(NameHeat.init) ?? .off
        nameMetric = d.string(forKey: "menuBarNameMetric").flatMap(Graph.init) ?? .temperature
        most = min(10, max(0, d.integer(forKey: "menuBarMost")))
        labels = d.dictionary(forKey: "menuBarLabels") as? [String: String] ?? [:]
        colors = d.dictionary(forKey: "menuBarColors") as? [String: String] ?? [:]
        graphs = Self.load("menuBarMachineGraphs")
        panelHidden = Self.load("panelHidden")
        hidden = Set(d.stringArray(forKey: "menuBarHidden") ?? [])
    }

    static let longestLabel = 12
    func label(_ machine: String) -> String {
        let l = (labels[machine] ?? "").trimmingCharacters(in: .whitespaces)
        return l.isEmpty ? String(machine.prefix(1)) : String(l.prefix(Self.longestLabel))
    }
    func nsColor(_ s: ColorSlot) -> NSColor { colors[s.rawValue].flatMap(NSColor.init(hex:)) ?? s.usual }
    func shows(_ g: Graph, _ machine: String) -> Bool { (graphs[machine] ?? usualGraphs).contains(g) }
    mutating func set(_ g: Graph, _ machine: String, _ on: Bool) {
        var now = graphs[machine] ?? usualGraphs
        if on { now.insert(g) } else { now.remove(g) }
        graphs[machine] = now
    }
    func shows(_ i: PanelItem, _ machine: String) -> Bool { !(panelHidden[machine] ?? []).contains(i) }
    mutating func set(_ i: PanelItem, _ machine: String, _ on: Bool) {
        if on { panelHidden[machine]?.remove(i) } else { panelHidden[machine, default: []].insert(i) }
    }

    /// Gives one machine's choices to another name. What was chosen earlier for a machine of that
    /// name is kept where this one has no choice of its own.
    mutating func rename(_ old: String, _ new: String) {
        hidden.rename(old, new); collapsed.rename(old, new); labels.rename(old, new); graphs.rename(old, new); panelHidden.rename(old, new)
    }

    private static func save<T: RawRepresentable>(_ v: [String: Set<T>], _ key: String) where T.RawValue == String {
        UserDefaults.standard.set(v.mapValues { $0.map(\.rawValue).sorted() }, forKey: key)
    }
    private static func load<T: RawRepresentable>(_ key: String) -> [String: Set<T>] where T.RawValue == String {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]).mapValues { Set($0.compactMap(T.init)) }
    }
}

/// Draws each shown machine's name and its graphs. Faded when offline.
/// - Parameter limit: a machine's alert limit; 0 is off.
/// - Parameters:
///   - first: how far it is scrolled, when not all machines fit.
///   - trouble: what a machine that does not fit has to say.
func menuBarIcon(_ hosts: [HostMonitor], _ options: MenuBarOptions, limit: (Limit, String) -> Int, dark: Bool, first: Int = 0, trouble: (HostMonitor) -> Heat? = { _ in nil }) -> NSImage {
    struct Bar { var graph: Graph, value = 0.0, past: [Double] = [], text = "", level = ColorSlot.normal }
    let all = hosts.filter { !options.hidden.contains($0.config.name) }, range = shownRange(count: all.count, most: options.most, first: first)
    var cells: [(letter: String, live: Bool, heat: Heat?, bars: [Bar])] = all.map { h in
        let live = h.status == .live
        func limits(_ l: Limit) -> Int { limit(l, h.config.name) }
        let bars = Graph.allCases.filter { options.shows($0, h.config.name) }.compactMap { g -> Bar? in
            // Offline machines keep the bars they had, so the icon does not change width.
            guard let s = h.sample else { return g == .cpu || g == .memory ? Bar(graph: g) : nil }
            let past = options.style == .lines && live ? h.recent.compactMap { g.value($0, limits: limits) }.map { min(1, max(0, $0)) } : []
            guard let v = g.value(s, limits: limits).map({ min(1, max(0, $0)) }) else { return nil }
            var b = Bar(graph: g, value: v, past: past, text: "\(Int((v * 100).rounded()))%", level: .level(v))
            if g == .temperature, let p = Limit.hottestPart(s, limits: limits) { b.text = "\(Int(p.degrees))°"; b.level = p.heat.level }
            return b
        }
        return (options.label(h.config.name), live, live ? options.nameHeat.shows(h.sample.flatMap { options.nameMetric.heat($0, limits: limits) }) : nil, bars)
    }
    if range.count < cells.count {
        // The number of the others, in the color of the worst of them.
        let rest = all.indices.filter { !range.contains($0) }
        let worst = rest.flatMap { [cells[$0].heat, trouble(all[$0])] }.compactMap { $0 }.max { $0.rawValue < $1.rawValue }
        cells = cells[range] + [(letter: "+\(rest.count)", live: true, heat: worst == .cool ? nil : worst, bars: [])]
    }
    // Always leave something to click.
    guard !cells.isEmpty else {
        let i = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "svg").flatMap(NSImage.init(contentsOf:)) ?? NSImage()
        i.isTemplate = true
        return i
    }
    let mono = options.color == .mono && cells.allSatisfy { $0.heat == nil }
    // Template images are tinted by macOS; colored ones must pick a readable text color here.
    let ink: NSColor = mono ? .black : dark ? .white : .black
    // Numbers fill the height, so there is no room for a name under them.
    let under = options.place == .under && options.style != .numbers
    // Without graphs there is nothing to be under.
    let small = cells.map { under && !$0.bars.isEmpty }, fonts = small.map { NSFont.systemFont(ofSize: $0 ? 7.5 : 10, weight: .semibold) }
    // The last graph's gap is left out: the space between machines is the same for all.
    let graphs = cells.map { max(0, Double($0.bars.count) * options.style.width - (options.style == .bars ? 1 : 3)) }
    let names = zip(cells, fonts).map { ceil(($0.letter as NSString).size(withAttributes: [.font: $1]).width) }
    let widths = zip(names, graphs).map { n, g in under ? max(n, g) : n + (g > 0 ? 2 + g : 0) }
    let gap = 5.0, bottom = under ? 8.5 : 2.0, height = under ? 9.5 : 14.0
    let img = NSImage(size: NSSize(width: widths.reduce(0, +) + gap * Double(cells.count), height: 18), flipped: false) { _ in
        var x = gap / 2
        for (i, c) in cells.enumerated() {
            (c.letter as NSString).draw(at: NSPoint(x: under ? x + (widths[i] - names[i]) / 2 : x, y: small[i] ? -0.25 : under ? 3 : 2), withAttributes: [
                .font: fonts[i], .foregroundColor: c.heat?.nsColor(dark: dark) ?? ink.withAlphaComponent(c.live ? 1 : 0.4)])
            let start = under ? x + (widths[i] - graphs[i]) / 2 : x + names[i] + 2
            for (j, b) in c.bars.enumerated() {
                let v = b.value, past = b.past
                let left = start + Double(j) * options.style.width
                let color: NSColor = switch options.color {
                case .mono: ink
                case .graph: options.nsColor(b.graph.slot)
                case .load: options.nsColor(b.level)
                }
                let track = ink.withAlphaComponent(c.live ? 0.28 : 0.15)
                switch options.style {
                case .bars:
                    let r = NSRect(x: left, y: bottom, width: 4, height: height)
                    track.setFill()
                    NSBezierPath(roundedRect: r, xRadius: 1, yRadius: 1).fill()
                    if c.live { color.setFill(); NSRect(x: r.minX, y: r.minY, width: r.width, height: max(1, r.height * v)).fill() }
                case .lines:
                    let r = NSRect(x: left, y: bottom, width: 22, height: height)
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
                    (b.graph.short as NSString).draw(at: NSPoint(x: left, y: 9), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 6.5, weight: .medium), .foregroundColor: ink.withAlphaComponent(0.7 * faded)])
                    ((c.live ? b.text : "–") as NSString).draw(at: NSPoint(x: left, y: -1), withAttributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: color.withAlphaComponent(faded)])
                }
            }
            x += widths[i] + gap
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
