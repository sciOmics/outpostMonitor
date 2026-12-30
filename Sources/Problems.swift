// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A limit that can be set for each machine. 0 switches it off.
enum Limit: String, CaseIterable, Identifiable {
    case cpuTemp, gpuTemp, driveTemp, memory, space
    var id: String { rawValue }
    var title: String { switch self { case .cpuTemp: "CPU temperature"; case .gpuTemp: "GPU temperature"; case .driveTemp: "Drive temperature"; case .memory: "Memory use"; case .space: "Disk space used" } }
    var short: String { switch self { case .cpuTemp: "CPU °C"; case .gpuTemp: "GPU °C"; case .driveTemp: "DRV °C"; case .memory: "MEM %"; case .space: "DSK %" } }
    var unit: String { self == .cpuTemp || self == .gpuTemp || self == .driveTemp ? "°C" : "%" }
    var usual: Int { switch self { case .cpuTemp: 95; case .gpuTemp: 87; case .driveTemp: 60; case .memory: 95; case .space: 90 } }
    /// How long it must last. Heat and memory come in short spikes; a full disk does not.
    var hold: Double { self == .space ? 60 : 180 }
    /// How far below the limit it must fall to count as over, so it cannot flicker around the limit.
    var margin: Double { unit == "%" ? 2 : 5 }

    /// Every reading this limit applies to, with a name for it. Percentages are 0-100.
    func values(_ s: Sample) -> [(String, Double)] {
        switch self {
        case .cpuTemp: s.temp.map { [("CPU", $0)] } ?? []
        case .gpuTemp: s.gpus.enumerated().map { (s.gpus.count > 1 ? "GPU \($0 + 1)" : "GPU", $1.temp) }.filter { $0.1 > 0 }
        case .driveTemp: s.drives.compactMap { d in d.temp.map { (d.name, $0) } }
        case .memory: s.memTotal > 0 ? [("Memory", s.memFraction * 100)] : []
        case .space: s.disks.map { ($0.mount, $0.fraction * 100) }
        }
    }
}

/// How warm a temperature is for the part it is from: warm from 80% of the limit, hot at the limit, where alerts start.
enum Heat: Int { case cool, warm, hot }
extension Limit {
    /// A limit that is switched off still says what is hot, by its usual value.
    func heat(_ t: Double, limit: Int) -> Heat {
        let top = Double(limit > 0 ? limit : usual)
        return t >= top ? .hot : t >= top * 0.8 ? .warm : .cool
    }
    /// The part closest to its own limit, and how close: 1 is at the limit. Nil when it reports no temperature.
    static func hottestPart(_ s: Sample, limits: (Limit) -> Int) -> (degrees: Double, share: Double, heat: Heat)? {
        [cpuTemp, gpuTemp, driveTemp].flatMap { l in
            let limit = limits(l), top = Double(limit > 0 ? limit : l.usual)
            return l.values(s).map { (degrees: $0.1, share: $0.1 / top, heat: l.heat($0.1, limit: limit)) }
        }.max { $0.share < $1.share }
    }
    /// The worst of a machine's CPU, GPU and drives, each by its own limit. Nil when it reports no temperature.
    static func hottest(_ s: Sample, limits: (Limit) -> Int) -> Heat? {
        hottestPart(s, limits: limits)?.heat
    }
}

/// Whether temperatures color the names in the menu bar.
enum NameHeat: String, CaseIterable, Identifiable {
    case off, always, warm
    var id: String { rawValue }
    var title: String { switch self { case .off: "Off"; case .always: "Always"; case .warm: "Only when warm or hot" } }
    func shows(_ h: Heat?) -> Heat? { self == .off || self == .warm && h == .cool ? nil : h }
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
    /// Conditions of a machine that were announced and are not over.
    func going(_ machine: String) -> Set<String> { Set((states[machine] ?? [:]).filter(\.value.alerted).keys) }
    mutating func forget(_ machine: String) { states[machine] = nil }
    mutating func rename(_ old: String, _ new: String) { states.rename(old, new) }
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

/// Remembers which services had already failed when watching began, so only new failures are a problem.
struct ServiceWatch {
    private var known: Set<String>?
    mutating func conditions(_ list: [FailedService]) -> [Condition] {
        // With its time, so that a service that fails once more counts again.
        func key(_ s: FailedService) -> String { "\(s.name) \(s.since ?? 0)" }
        guard let known else { self.known = Set(list.map(key)); return [] }
        return list.filter { !known.contains(key($0)) }.map { s in
            Condition(key: "service \(key(s))", wrong: true, hold: 0, title: "\(s.program ?? s.name) failed", detail: s.program == nil ? "A service or job ended with an error." : "The job \(s.name) ended with an error.", over: "")
        }
    }
}

enum Problems {
    /// What the panel should say besides `Sample.warnings` and the upkeep notes: limits, and containers that stopped.
    static func toShow(_ conditions: [Condition], going: Set<String>) -> [Message] {
        conditions.filter { c in going.contains(c.key) && (Limit.allCases.contains { c.key.hasPrefix($0.rawValue + " ") } || c.key.hasPrefix("container ") && c.title.hasSuffix(" stopped")) }
            .map { Message(keys: [$0.key], text: $0.title.prefix(1).uppercased() + $0.title.dropFirst(), urgent: true) }
    }
    static func conditions(_ s: Sample, limits: (Limit) -> Int, health: Bool, containers: inout ContainerWatch, services: inout ServiceWatch) -> [Condition] {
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
            out += s.drives.map { d in Condition(key: "drive \(d.name)", wrong: d.trouble != nil, hold: 60, title: "\(d.name): \(d.trouble ?? "")", detail: "Check it in DSM's Storage Manager, and that your backups are up to date.", over: "\(d.name) is healthy again") }
            out += containers.conditions(s.containers)
            if let f = s.upkeep?.failed { out += services.conditions(f) }
        }
        return out
    }
}
