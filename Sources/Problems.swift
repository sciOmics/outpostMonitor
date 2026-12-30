// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A limit that can be set for each machine. 0 switches it off.
enum Limit: String, CaseIterable, Identifiable {
    case cpuTemp, gpuTemp, memory, space
    var id: String { rawValue }
    var title: String { switch self { case .cpuTemp: "CPU temperature"; case .gpuTemp: "GPU temperature"; case .memory: "Memory use"; case .space: "Disk space used" } }
    var short: String { switch self { case .cpuTemp: "CPU °C"; case .gpuTemp: "GPU °C"; case .memory: "MEM %"; case .space: "DSK %" } }
    var unit: String { self == .cpuTemp || self == .gpuTemp ? "°C" : "%" }
    var usual: Int { switch self { case .cpuTemp: 95; case .gpuTemp: 87; case .memory: 95; case .space: 90 } }
    /// How long it must last. Heat and memory come in short spikes; a full disk does not.
    var hold: Double { self == .space ? 60 : 180 }
    /// How far below the limit it must fall to count as over, so it cannot flicker around the limit.
    var margin: Double { unit == "%" ? 2 : 5 }

    /// Every reading this limit applies to, with a name for it. Percentages are 0-100.
    func values(_ s: Sample) -> [(String, Double)] {
        switch self {
        case .cpuTemp: s.temp.map { [("CPU", $0)] } ?? []
        case .gpuTemp: s.gpus.enumerated().map { (s.gpus.count > 1 ? "GPU \($0 + 1)" : "GPU", $1.temp) }.filter { $0.1 > 0 }
        case .memory: s.memTotal > 0 ? [("Memory", s.memFraction * 100)] : []
        case .space: s.disks.map { ($0.mount, $0.fraction * 100) }
        }
    }
}

/// Something that is wrong with a machine, or could be. Kept free of clocks and system calls so it can be tested.
struct Condition: Equatable {
    var key: String
    /// True: wrong now. False: fine now. Nil: between the limit and its margin, so nothing changes.
    var wrong: Bool?
    var hold: Double
    /// For the alert when it starts and when it is over.
    var title: String, detail: String, over: String
}

/// Decides when a condition has lasted long enough to announce, and when it is over.
struct ProblemTracker {
    struct Event: Equatable { var key: String, machine: String, title: String, detail: String, isOver: Bool }
    private struct State { var alerted = false, since: Double? }
    private var states: [String: [String: State]] = [:]
    private var lastTick: Double?

    /// - Parameter machines: the conditions of every machine that is answering. One that is not keeps its state.
    mutating func tick(_ now: Double, _ machines: [String: [Condition]]) -> [Event] {
        // Readings from before a sleep say nothing about how long something lasted.
        let slept = lastTick.map { now - $0 > 30 } ?? false
        lastTick = now
        var out: [Event] = []
        for (name, conditions) in machines.sorted(by: { $0.key < $1.key }) {
            var known = states[name] ?? [:]
            for c in conditions {
                var s = known[c.key] ?? State()
                if slept { s.since = nil }
                if let wrong = c.wrong, wrong != s.alerted {
                    let since = s.since ?? now
                    s.since = since
                    if now - since >= c.hold {
                        s = State(alerted: wrong)
                        out.append(Event(key: c.key, machine: name, title: "\(name): \(wrong ? c.title : c.over)", detail: wrong ? c.detail : "", isOver: !wrong))
                    }
                } else { s.since = nil }
                known[c.key] = s
            }
            // A limit that was switched off, or a disk or container that is gone, is forgotten.
            let keys = Set(conditions.map(\.key))
            states[name] = known.filter { keys.contains($0.key) }
        }
        return out
    }
    mutating func forget(_ machine: String) { states[machine] = nil }
}

/// Remembers which containers were seen running, so only those that stop are a problem.
struct ContainerWatch {
    private var ran: Set<String> = []
    mutating func conditions(_ list: [Container]) -> [Condition] {
        for c in list {
            if c.state == "running" { ran.insert(c.name) }
            // A job that is done, or a container stopped in an orderly way.
            if c.state == "exited", c.status.hasPrefix("Exited (0)") { ran.remove(c.name) }
        }
        ran.formIntersection(list.map(\.name))  // removed on purpose
        return list.compactMap { c in
            let what = c.trouble ?? (c.state != "running" && ran.contains(c.name) ? "stopped" : nil)
            guard what != nil || ran.contains(c.name) else { return nil }
            // Listed every 30 seconds; an update or a restart is usually over by the second look.
            return Condition(key: "container \(c.name)", wrong: what != nil, hold: 60, title: "container \(c.name) \(what == "stopped" ? "stopped" : "is \(what ?? "")")",
                             detail: c.status, over: "container \(c.name) is running again")
        }
    }
}

enum Problems {
    static func conditions(_ s: Sample, limits: (Limit) -> Int, health: Bool, containers: inout ContainerWatch) -> [Condition] {
        var out = Limit.allCases.flatMap { l -> [Condition] in
            let limit = Double(limits(l))
            guard limit > 0 else { return [] }
            return l.values(s).map { name, v in
                let now = "\(Int(v.rounded()))\(l.unit)", minutes = Int(l.hold / 60)
                return Condition(key: "\(l.rawValue) \(name)", wrong: v >= limit ? true : v < limit - l.margin ? false : nil, hold: l.hold,
                                 title: l == .space ? "\(name) is \(now) full" : "\(name) is at \(now)",
                                 detail: "At or over your limit of \(Int(limit))\(l.unit) for \(minutes == 1 ? "a minute" : "\(minutes) minutes").",
                                 over: "\(name) is back to \(now)")
            }
        }
        if health {
            // An array that is being repaired is not healthy yet, so it stays as it was.
            out += s.arrays.map { a in Condition(key: "array \(a.name)", wrong: a.fault ? true : a.state == nil ? false : nil, hold: 10, title: "\(a.name) is \(a.state ?? "")", detail: "Check its drives.", over: "\(a.name) is healthy again") }
            out += containers.conditions(s.containers)
        }
        return out
    }
}
