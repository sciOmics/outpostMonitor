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
    var slot: ColorSlot { ColorSlot(rawValue: rawValue)! }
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

/// A part of a machine's card in the panel. Warnings, such as a degraded RAID, always show.
enum PanelItem: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, disk, space, network
    var id: String { rawValue }
    var title: String { self == .network ? "Network and load" : Graph(rawValue: rawValue)!.title }
    var short: String { self == .network ? "NET" : Graph(rawValue: rawValue)!.short }
    func available(_ s: Sample) -> Bool { self == .network || Graph(rawValue: rawValue)!.value(s) != nil }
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

/// What is shown where, remembered between launches.
struct MenuBarOptions {
    var color: BarColor { didSet { UserDefaults.standard.set(color.rawValue, forKey: "menuBarColor") } }
    var style: BarStyle { didSet { UserDefaults.standard.set(style.rawValue, forKey: "menuBarStyle") } }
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
        colors = d.dictionary(forKey: "menuBarColors") as? [String: String] ?? [:]
        graphs = Self.load("menuBarMachineGraphs")
        panelHidden = Self.load("panelHidden")
        hidden = Set(d.stringArray(forKey: "menuBarHidden") ?? [])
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

    private static func save<T: RawRepresentable>(_ v: [String: Set<T>], _ key: String) where T.RawValue == String {
        UserDefaults.standard.set(v.mapValues { $0.map(\.rawValue).sorted() }, forKey: key)
    }
    private static func load<T: RawRepresentable>(_ key: String) -> [String: Set<T>] where T.RawValue == String {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]).mapValues { Set($0.compactMap(T.init)) }
    }
}

/// Draws each shown machine's initial and its graphs. Faded when offline.
func menuBarIcon(_ hosts: [HostMonitor], _ options: MenuBarOptions, dark: Bool) -> NSImage {
    let cells: [(letter: String, live: Bool, bars: [(Graph, Double, [Double])])] = hosts.filter { !options.hidden.contains($0.config.name) }.map { h in
        let live = h.status == .live
        let bars = Graph.allCases.filter { options.shows($0, h.config.name) }.compactMap { g -> (Graph, Double, [Double])? in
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
                case .graph: options.nsColor(graph.slot)
                case .load: options.nsColor(.level(v))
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
