// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A reading that is saved every minute, and its column in the files.
enum Metric: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, cpuTemp = "cpu_temp", gpuTemp = "gpu_temp", diskBusy = "disk_busy", diskRead = "disk_read", diskWrite = "disk_write", netIn = "net_in", netOut = "net_out", vram = "gpu_memory"
    /// The order of the graphs. In the files, new columns come last, so lines still fit a file that another version started.
    static let shown: [Metric] = [.cpu, .memory, .gpu, .vram, .cpuTemp, .gpuTemp, .diskBusy, .diskRead, .diskWrite, .netIn, .netOut]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .cpu: "CPU"; case .memory: "Memory"; case .gpu: "GPU"; case .cpuTemp: "CPU temperature"; case .gpuTemp: "GPU temperature"
        case .diskBusy: "Busiest disk"; case .diskRead: "Disk read"; case .diskWrite: "Disk write"; case .netIn: "Network in"; case .netOut: "Network out"; case .vram: "GPU memory"
        }
    }
    enum Unit { case percent, celsius, bytesPerSecond }
    var unit: Unit {
        switch self { case .cpu, .memory, .gpu, .vram, .diskBusy: .percent; case .cpuTemp, .gpuTemp: .celsius; default: .bytesPerSecond }
    }
    /// Where the graph turns orange and red, or nil for speeds. Temperatures go by the machine's own limits.
    func levels(_ limits: (Limit) -> Int) -> (high: Double, critical: Double)? {
        func by(_ l: Limit) -> (Double, Double) { let at = limits(l), top = Double(at > 0 ? at : l.usual); return (top * 0.8, top) }
        switch self { case .cpuTemp: return by(.cpuTemp); case .gpuTemp: return by(.gpuTemp); default: return unit == .percent ? (75, 90) : nil }
    }
    /// Percent is 0-100.
    func value(_ s: Sample) -> Double? {
        let io = s.volumeIO.isEmpty ? s.driveIO : s.volumeIO
        func sum(_ v: [Double?]) -> Double? { let k = v.compactMap { $0 }; return k.isEmpty ? nil : k.reduce(0, +) }
        switch self {
        case .cpu: return s.cpu.map { $0 * 100 }
        case .memory: return s.memTotal > 0 ? s.memFraction * 100 : nil
        case .gpu: return s.gpus.map(\.util).max().map { $0 * 100 }
        case .cpuTemp: return s.temp
        case .gpuTemp: return s.gpus.map(\.temp).max()
        case .diskBusy: return s.busiest.map { $0 * 100 }
        case .diskRead: return sum(io.map(\.read))
        case .diskWrite: return sum(io.map(\.write))
        case .netIn: return s.rx
        case .netOut: return s.tx
        case .vram: return s.gpus.filter { $0.memTotal > 0 }.map { $0.memUsed / $0.memTotal * 100 }.max()
        }
    }
}

/// The time that the graphs show.
struct Period: Equatable {
    enum Choice: String, CaseIterable, Identifiable {
        case hour = "1 h", sixHours = "6 h", day = "24 h", week = "7 days", month = "30 days", custom = "Custom"
        var id: String { rawValue }
        var seconds: Double? { switch self { case .hour: 3600; case .sixHours: 6 * 3600; case .day: 86400; case .week: 7 * 86400; case .month: 30 * 86400; case .custom: nil } }
    }
    private(set) var choice = Choice.day
    private(set) var seconds = 86400.0
    /// Nil: up to now, and moving along with it.
    private(set) var end: Double?

    func range(_ now: Double) -> ClosedRange<Double> { let to = end ?? now; return to - seconds...to }
    /// A length starts at the latest readings. Custom starts with what is shown.
    mutating func choose(_ c: Choice, _ now: Double) {
        if let s = c.seconds { seconds = s; end = nil } else if choice != .custom { end = ((end ?? now) / 60).rounded(.down) * 60 }
        choice = c
    }
    mutating func earlier(_ now: Double) { end = (end ?? now) - seconds }
    mutating func later(_ now: Double) { if let e = end { end = e + seconds < now ? e + seconds : choice == .custom ? now : nil } }
    mutating func latest(_ now: Double) { end = choice == .custom ? now : nil }
    func isLatest(_ now: Double) -> Bool { end.map { $0 > now - 60 } ?? true }
    /// Moving one end past the other keeps the length, as calendars do.
    mutating func start(at t: Double, _ now: Double) {
        let to = range(now).upperBound, from = min(t, now - 60)
        end = from <= to - 60 ? to : min(now, from + seconds)
        seconds = end! - from
    }
    mutating func end(at t: Double, _ now: Double) {
        let from = range(now).lowerBound, to = min(t, now)
        if to >= from + 60 { seconds = to - from }
        end = to
    }
    /// Seconds for each point, for at most 300 points.
    var bucket: Double { [60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800].first { seconds / $0 <= 300 } ?? 86400 }
}

struct Reading { var time: Double; var values: [Double?] }
struct Point: Identifiable { var time: Date; var mean: Double, peak: Double; var part: Int; var id: Date { time } }
struct LogEvent: Identifiable { var time: Double; var machine: String, text: String; var id: String { "\(time) \(machine) \(text)" } }

/// Saves one line for each machine and minute, as plain CSV files that stay on this Mac:
/// `<root>/<machine>/2026-12-29.csv`, with days and times in UTC, and `<root>/events.csv`.
final class HistoryStore {
    let root: URL
    private let queue = DispatchQueue(label: "history", qos: .utility)
    private struct Minute { var index: Int; var sums: [Double]; var counts: [Int] }
    private var minutes: [String: Minute] = [:]
    private var checked = Set<String>()  // files whose columns are this version's
    static let header = "time," + Metric.allCases.map(\.rawValue).joined(separator: ",") + "\n"

    init(root: URL) { self.root = root }

    func folder(_ machine: String) -> URL {
        let safe = machine.map { "/:\0".contains($0) ? "-" : $0 }
        return root.appendingPathComponent((safe.first == "." ? "_" : "") + String(safe))
    }

    /// Adds a reading to its minute. The minute is written once the next one starts.
    func add(_ machine: String, _ s: Sample, at now: Double = Date().timeIntervalSince1970) {
        let index = Int(now / 60)
        if let m = minutes[machine], m.index != index { write(machine, m); minutes[machine] = nil }
        var m = minutes[machine] ?? Minute(index: index, sums: Metric.allCases.map { _ in 0 }, counts: Metric.allCases.map { _ in 0 })
        for (i, k) in Metric.allCases.enumerated() { if let v = k.value(s) { m.sums[i] += v; m.counts[i] += 1 } }
        minutes[machine] = m
    }

    private func write(_ machine: String, _ m: Minute) {
        let t = Double(m.index * 60), stamp = Self.utc(t)
        let cells = zip(m.sums, m.counts).map { s, n in n == 0 ? "" : String(format: "%.1f", s / Double(n)) }
        append(stamp + "," + cells.joined(separator: ",") + "\n", folder(machine).appendingPathComponent(stamp.prefix(10) + ".csv"), header: Self.header)
    }

    func log(_ machine: String, _ text: String, at now: Double = Date().timeIntervalSince1970) {
        append([Self.utc(now), Self.quoted(machine), Self.quoted(text)].joined(separator: ",") + "\n", root.appendingPathComponent("events.csv"), header: "time,machine,event\n")
    }

    private func append(_ line: String, _ file: URL, header: String) {
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: file.path) { try? Data(header.utf8).write(to: file) }
            else if header == Self.header, !self.checked.contains(file.path), let old = try? String(contentsOf: file, encoding: .utf8), !old.hasPrefix(header) {
                // Another version started this day, with other columns.
                try? Data(Self.merged(old, "").utf8).write(to: file, options: .atomic)
            }
            self.checked.insert(file.path)
            guard let h = try? FileHandle(forWritingTo: file) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(line.utf8))
        }
    }

    /// Moves a machine's readings and events to another name. If there are readings under that name already, both are kept.
    func rename(_ old: String, _ new: String) {
        if minutes[old] != nil, let m = minutes[new] { write(new, m) }
        minutes.rename(old, new)
        let from = folder(old), to = folder(new)
        queue.async { [root] in
            let fm = FileManager.default
            if from.path != to.path, fm.fileExists(atPath: from.path) {
                // Names that differ only in capitals are the same folder on most Macs.
                if from.path.lowercased() == to.path.lowercased() || !fm.fileExists(atPath: to.path) { Foundation.rename(from.path, to.path) } else {
                    for f in (try? fm.contentsOfDirectory(at: from, includingPropertiesForKeys: nil)) ?? [] {
                        let t = to.appendingPathComponent(f.lastPathComponent)
                        if !fm.fileExists(atPath: t.path) { try? fm.moveItem(at: f, to: t) }
                        else if Self.isDay(f), let a = try? String(contentsOf: f, encoding: .utf8), let b = try? String(contentsOf: t, encoding: .utf8),
                                (try? Data(Self.merged(a, b).utf8).write(to: t, options: .atomic)) != nil { try? fm.removeItem(at: f) }
                    }
                    if (try? fm.contentsOfDirectory(atPath: from.path))?.isEmpty == true { try? fm.removeItem(at: from) }
                }
            }
            let events = root.appendingPathComponent("events.csv")
            guard let text = try? String(contentsOf: events, encoding: .utf8) else { return }
            let lines = text.split(separator: "\n").enumerated().map { i, l -> String in
                let c = Self.cells(String(l))
                return i > 0 && c.count == 3 && c[1] == old ? [c[0], Self.quoted(new), Self.quoted(c[2])].joined(separator: ",") : String(l)
            }
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: events, options: .atomic)
        }
    }
    private static func isDay(_ f: URL) -> Bool { f.lastPathComponent.range(of: #"^\d{4}-\d\d-\d\d\.csv$"#, options: .regularExpression) != nil }

    /// Two files of the same day as one, in order of time. Columns are matched by name.
    static func merged(_ a: String, _ b: String) -> String {
        var rows: [String: String] = [:]
        for text in [a, b] {
            var lines = text.split(separator: "\n"); guard !lines.isEmpty else { continue }
            let names = lines.removeFirst().split(separator: ",").map(String.init), columns = Metric.allCases.map { names.firstIndex(of: $0.rawValue) }
            for l in lines {
                let c = l.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard time(c[0]) != nil else { continue }
                rows[c[0]] = ([c[0]] + columns.map { i in i.flatMap { $0 < c.count ? c[$0] : nil } ?? "" }).joined(separator: ",")
            }
        }
        return header + rows.sorted { $0.key < $1.key }.map { $0.value + "\n" }.joined()
    }

    /// Deletes readings and events older than `days`. Only files this app named are touched.
    func prune(days: Int, now: Double = Date().timeIntervalSince1970) {
        guard days > 0 else { return }
        queue.async { [root] in
            let fm = FileManager.default, oldest = Self.utc(now - Double(days) * 86400)
            for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                where Self.isDay(f) && f.lastPathComponent.prefix(10) < oldest.prefix(10) {
                    try? fm.removeItem(at: f)
                }
            }
            let events = root.appendingPathComponent("events.csv")
            guard let text = try? String(contentsOf: events, encoding: .utf8) else { return }
            let lines = text.split(separator: "\n"), kept = lines.enumerated().filter { $0.offset == 0 || $0.element.prefix(20) >= oldest }.map(\.element)
            if kept.count < lines.count { try? Data((kept.joined(separator: "\n") + "\n").utf8).write(to: events, options: .atomic) }
        }
    }

    // MARK: Reading back. These wait for pending writes, so call them off the main thread.

    func readings(_ machine: String, from: Double, to: Double) -> [Reading] {
        queue.sync {
            var out: [Reading] = [], day = Double(Int(from / 86400)) * 86400
            while day <= to {
                let f = folder(machine).appendingPathComponent(Self.utc(day).prefix(10) + ".csv")
                if let text = try? String(contentsOf: f, encoding: .utf8) {
                    var lines = text.split(separator: "\n")
                    guard !lines.isEmpty else { day += 86400; continue }
                    // Columns are found by name, so files from other versions still work.
                    let names = lines.removeFirst().split(separator: ",").map(String.init), columns = Metric.allCases.map { names.firstIndex(of: $0.rawValue) }
                    for l in lines {
                        let c = l.split(separator: ",", omittingEmptySubsequences: false)
                        guard let t = c.first.flatMap({ Self.time(String($0)) }), t >= from, t <= to else { continue }
                        out.append(Reading(time: t, values: columns.map { i in i.flatMap { $0 < c.count ? Double(c[$0]) : nil } }))
                    }
                }
                day += 86400
            }
            return out
        }
    }

    /// The start of the first day with readings.
    func oldest(_ machine: String) -> Double? {
        queue.sync {
            ((try? FileManager.default.contentsOfDirectory(at: folder(machine), includingPropertiesForKeys: nil)) ?? []).filter(Self.isDay)
                .map { $0.lastPathComponent.prefix(10) }.min().flatMap { Self.time($0 + "T00:00:00Z") }
        }
    }

    func events(_ machine: String? = nil, from: Double = 0) -> [LogEvent] {
        queue.sync {
            guard let text = try? String(contentsOf: root.appendingPathComponent("events.csv"), encoding: .utf8) else { return [] }
            return text.split(separator: "\n").dropFirst().compactMap { l in
                let c = Self.cells(String(l))
                guard c.count == 3, let t = Self.time(c[0]), t >= from, machine == nil || c[1] == machine else { return nil }
                return LogEvent(time: t, machine: c[1], text: c[2])
            }
        }
    }

    /// The readings as one CSV text, with times in this Mac's time zone.
    func export(_ machine: String, from: Double, to: Double) -> String {
        let f = ISO8601DateFormatter(); f.timeZone = .current
        return Self.header + readings(machine, from: from, to: to).map { r in
            f.string(from: Date(timeIntervalSince1970: r.time)) + "," + r.values.map { $0.map { String(format: "%.1f", $0) } ?? "" }.joined(separator: ",") + "\n"
        }.joined()
    }

    /// Averages and peaks for a chart. A gap in the readings starts a new `part`, so no line is drawn across it.
    static func points(_ r: [Reading], _ m: Metric, bucket: Double) -> [Point] {
        let i = Metric.allCases.firstIndex(of: m)!
        var out: [Point] = [], part = 0, start = -1.0, sum = 0.0, n = 0.0, peak = 0.0
        func close() {
            guard n > 0 else { return }
            if let l = out.last, start - l.time.timeIntervalSince1970 > max(bucket * 1.5, 180) { part += 1 }
            out.append(Point(time: Date(timeIntervalSince1970: start), mean: sum / n, peak: peak, part: part))
        }
        for x in r {
            guard let v = x.values[i] else { continue }
            let b = (x.time / bucket).rounded(.down) * bucket
            if b != start { close(); start = b; sum = 0; n = 0; peak = v }
            sum += v; n += 1; peak = max(peak, v)
        }
        close()
        return out
    }

    /// The next round number above `v` for the top of a chart: 1, 2, 4, 10, 20… of a unit.
    static func roundTop(_ v: Double) -> Double {
        var unit = 1.0
        while v >= unit * 1000, unit < 1e15 { unit *= 1024 }
        return ([1, 2, 4, 10, 20, 40, 100, 200, 400, 1000].first { $0 * unit >= v } ?? 1000) * unit
    }

    // MARK: Text

    /// "2026-12-29T19:40:00Z"
    static func utc(_ t: Double) -> String {
        var s = time_t(t), c = tm(); gmtime_r(&s, &c)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", c.tm_year + 1900, c.tm_mon + 1, c.tm_mday, c.tm_hour, c.tm_min, c.tm_sec)
    }
    static func time(_ s: String) -> Double? {
        let p = s.split(whereSeparator: { "-T:Z".contains($0) }).compactMap { Int32($0) }
        guard p.count == 6 else { return nil }
        var c = tm(); c.tm_year = p[0] - 1900; c.tm_mon = p[1] - 1; c.tm_mday = p[2]; c.tm_hour = p[3]; c.tm_min = p[4]; c.tm_sec = p[5]
        return Double(timegm(&c))
    }
    static func quoted(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.contains(where: { ",\"".contains($0) }) ? "\"" + one.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : one
    }
    static func cells(_ line: String) -> [String] {
        var out = [""], inside = false, i = line.startIndex
        while i < line.endIndex {
            let c = line[i], next = line.index(after: i)
            if c == "\"" {
                if inside, next < line.endIndex, line[next] == "\"" { out[out.count - 1].append(c); i = line.index(after: next); continue }
                inside.toggle()
            } else if c == ",", !inside { out.append("") } else { out[out.count - 1].append(c) }
            i = next
        }
        return out
    }
}
