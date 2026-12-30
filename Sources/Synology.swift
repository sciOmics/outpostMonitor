// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Read and write speed, and how busy the device is, for one volume or drive.
struct DiskIO: Identifiable { var name: String; var read: Double?, write: Double?, busy: Double?; var id: String { name } }

/// Turns growing counters into rates. SNMP devices refresh their counters only every
/// few seconds, so time is measured between refreshes, not between our requests.
struct RateGroup {
    private var last: [String: [Double]] = [:], lastAt = 0.0, primed = false
    private var seen: [String: [Double]] = [:], seenAt = 0.0
    private var rates: [String: [Double]] = [:]

    /// - Parameters:
    ///   - over: rates are averaged over at least this many seconds, so that readings far apart miss nothing.
    ///   - wraps: counters are 32-bit and restart from zero at 4 GB.
    mutating func update(_ now: [String: [Double]], at t: Double, over: Double = 0, wraps: Bool = false) -> [String: [Double]] {
        if now == seen {
            // A long time without any change means the devices are idle.
            if primed, t - seenAt > 20 { rates = now.mapValues { $0.map { _ in 0 } } }
            return rates
        }
        seen = now; seenAt = t
        if !rates.isEmpty, t - lastAt < over { return rates }
        // The first refresh seen only starts the clock: its true start time is unknown.
        if primed, t > lastAt {
            rates = Dictionary(uniqueKeysWithValues: now.compactMap { k, v in
                guard let old = last[k], old.count == v.count else { return nil }
                return (k, zip(v, old).map { n, o in
                    let d = n - o
                    return max(0, d < 0 && wraps ? d + 4_294_967_296 : d) / (t - lastAt)
                })
            })
        } else if !last.isEmpty { primed = true }
        last = now; lastAt = t
        return rates
    }
}

/// Reads one Synology NAS. OIDs are from Synology's DiskStation MIB Guide.
final class SynologyReader {
    private let client: SNMPClient
    private var cpu = RateGroup(), net = RateGroup(), volumeRates = RateGroup(), driveRates = RateGroup()
    private var refreshAt = 0.0
    /// Seconds between the readings that are shown.
    var every = 2 { didSet { over = every > 2 ? Double(every - Self.step(every)) : 0 } }
    private var over = 0.0
    /// Seconds between questions. Asking more often than readings are shown times the counters' refreshes closely.
    static func step(_ every: Int) -> Int { max(1, every / 5) }
    private var cores = 0, ports: [Int: String] = [:], volumeNames: [Int: String] = [:], driveNames: [Int: String] = [:]
    private var volumes: [Disk] = [], arrays: [DiskArray] = [], drives: [Drive] = [], upkeep: Upkeep?
    private var updateAskedAt: Double?

    private static let ucd = "1.3.6.1.4.1.2021", syno = "1.3.6.1.4.1.6574"
    private static let volumeIO = syno + ".102.1.1", driveIO = syno + ".101.1.1", ifX = "1.3.6.1.2.1.31.1.1.1"
    private static let raidStates = [2: "repairing", 3: "migrating", 4: "expanding", 5: "being deleted", 6: "being created", 7: "syncing",
                                     8: "checking parity", 9: "assembling", 10: "canceling", 11: "DEGRADED", 12: "CRASHED"]

    init(host: String, port: UInt16, credentials: SNMPCredentials) {
        client = SNMPClient(host: host, port: port, credentials: credentials)
    }

    func poll() throws -> Sample {
        if SNMPClient.now >= refreshAt { try refreshLayout(); refreshAt = SNMPClient.now + 60 }
        var s = Sample()
        let u = Self.ucd
        let cpuOIDs = [50, 51, 52, 53, 54].map { "\(u).11.\($0).0" }  // user nice system idle wait
        let v = try client.get(cpuOIDs + [3, 4, 5, 6, 14, 15].map { "\(u).4.\($0).0" }
            + [1, 2, 3].map { "\(u).10.1.5.\($0)" } + ["1.3.6.1.2.1.25.1.1.0", Self.syno + ".1.2.0"])
        func n(_ oid: String) -> Double { v[oid]?.double ?? 0 }
        let t = SNMPClient.now

        let ticks = cpuOIDs.map(n)
        if let r = cpu.update(["cpu": ticks], at: t, over: over, wraps: true)["cpu"] {
            let total = r.reduce(0, +)
            if total > 0 { s.cpu = (total - r[3] - r[4]) / total }
        }
        s.cores = cores
        s.swapTotal = n("\(u).4.3.0") * 1024; s.swapFree = n("\(u).4.4.0") * 1024
        s.memTotal = n("\(u).4.5.0") * 1024
        s.memAvail = (n("\(u).4.6.0") + n("\(u).4.14.0") + n("\(u).4.15.0")) * 1024
        s.load = [1, 2, 3].map { String(format: "%.2f", n("\(u).10.1.5.\($0)") / 100) }.joined(separator: "  ")
        s.uptime = n("1.3.6.1.2.1.25.1.1.0") / 100
        s.temp = v[Self.syno + ".1.2.0"]?.double
        s.disks = volumes; s.arrays = arrays; s.drives = drives; s.upkeep = upkeep

        let rx = try client.column(Self.ifX + ".6"), tx = try client.column(Self.ifX + ".10")
        let counters = Dictionary(uniqueKeysWithValues: ports.map { ($1, [rx[$0]?.double ?? 0, tx[$0]?.double ?? 0]) })
        let nr = net.update(counters, at: SNMPClient.now, over: over)
        if !nr.isEmpty { s.rx = nr.values.reduce(0) { $0 + $1[0] }; s.tx = nr.values.reduce(0) { $0 + $1[1] } }

        s.volumeIO = try readIO(Self.volumeIO, volumeNames, &volumeRates)
        s.driveIO = try readIO(Self.driveIO, driveNames, &driveRates)
        return s
    }

    private func readIO(_ base: String, _ names: [Int: String], _ rates: inout RateGroup) throws -> [DiskIO] {
        var r = try client.column(base + ".12"), w = try client.column(base + ".13")
        // Some DSM versions offer only the 32-bit counters for volumes.
        let wraps = r.isEmpty || w.isEmpty
        if wraps { r = try client.column(base + ".3"); w = try client.column(base + ".4") }
        let busy = try client.column(base + ".8")
        let now = Dictionary(names.compactMap { i, name in
            r[i]?.double.flatMap { a in w[i]?.double.map { (name, [a, $0]) } }
        }, uniquingKeysWith: { a, _ in a })
        let out = rates.update(now, at: SNMPClient.now, over: over, wraps: wraps)
        return names.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }.map { i, name in
            DiskIO(name: name, read: out[name]?[0], write: out[name]?[1], busy: busy[i]?.double.map { min(1, $0 / 100) })
        }
    }

    /// Names and sizes, which rarely change.
    private func refreshLayout() throws {
        cores = try client.column("1.3.6.1.2.1.25.3.3.1.2").count
        ports = try client.column(Self.ifX + ".1").compactMapValues { v in
            v.string.flatMap { $0.hasPrefix("eth") ? $0 : nil }  // physical ports only; bonds and bridges count twice
        }
        driveNames = try client.column(Self.driveIO + ".2").compactMapValues { v in
            v.string.flatMap { n in ["synoboot", "loop", "md", "dm-", "ram", "zram"].contains { n.hasPrefix($0) } ? nil : n }
        }
        drives = try readDrives()
        // The NAS may ask Synology's server for this, so once an hour is enough.
        if updateAskedAt.map({ SNMPClient.now - $0 > 3600 }) ?? true {
            updateAskedAt = SNMPClient.now
            let state = try client.get([Self.syno + ".1.5.4.0"]).values.first?.double
            upkeep = state.map { Upkeep(system: $0 == 1) }
        }
        let raid = Self.syno + ".3.1.1"
        let names = try client.column(raid + ".2"), status = try client.column(raid + ".3")
        let free = try client.column(raid + ".4"), total = try client.column(raid + ".5")
        volumeNames = Self.nameVolumes(try client.column(Self.volumeIO + ".2").compactMapValues(\.string), names.compactMapValues(\.string))
        volumes = []; arrays = []
        for (i, v) in names.sorted(by: { $0.key < $1.key }) {
            guard let name = v.string else { continue }
            if let st = status[i]?.double {
                // 2 to 10 are routine work, such as a parity check.
                arrays.append(DiskArray(name: name, state: st == 1 ? nil : Self.raidStates[Int(st)] ?? "status \(Int(st))", fault: !(1...10).contains(st)))
            }
            if name.hasPrefix("Volume"), let t = total[i]?.double, let f = free[i]?.double, t > 0 {
                volumes.append(Disk(mount: name, total: t, used: t - f, avail: f))
            }
        }
    }

    /// Health as DSM's Storage Manager shows it. Models and versions differ in what they offer.
    private func readDrives() throws -> [Drive] {
        let t = Self.syno + ".2.1.1"
        let ids = try client.column(t + ".2"), names = try client.column(t + ".12"), models = try client.column(t + ".3")
        let status = try client.column(t + ".5"), health = try client.column(t + ".13")
        let temps = try client.column(t + ".6"), bad = try client.column(t + ".9"), life = try client.column(t + ".11")
        return ids.compactMap { i, id in
            let name = [names[i]?.string, id.string].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            guard let name else { return nil }
            func number(_ c: [Int: SNMPValue]) -> Int? { c[i]?.double.map { Int($0) } }
            return Drive(name: name, model: (models[i]?.string ?? "").trimmingCharacters(in: .whitespaces), trouble: Self.driveTrouble(status: number(status), health: number(health)),
                         temp: temps[i]?.double.flatMap { $0 > 0 ? $0 : nil }, badSectors: number(bad).flatMap { $0 >= 0 ? $0 : nil }, life: number(life).flatMap { (0...100).contains($0) ? $0 : nil })
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func driveTrouble(status: Int?, health: Int?) -> String? {
        switch health { case 4: return "FAILING"; case 3: return "CRITICAL"; case 2: return "health warning"; default: break }
        switch status { case 5: return "CRASHED"; case 4: return "system partition failed"; default: return nil }
    }

    /// Some models call their volumes "dm-1" or "md3". Both tables list the volumes in the same
    /// order, so those are matched by position, unless the numbers of volumes differ.
    static func nameVolumes(_ io: [Int: String], _ raid: [Int: String]) -> [Int: String] {
        var out = io.mapValues(volumeName)
        let unnamed = out.filter { !$0.value.hasPrefix("Volume ") }.keys.sorted()
        let left = raid.sorted { $0.key < $1.key }.map(\.value).filter { $0.hasPrefix("Volume ") && !out.values.contains($0) }
        if unnamed.count == left.count { for (i, name) in zip(unnamed, left) { out[i] = name } }
        return out
    }

    /// "/dev/vg1/volume_1" or "volume1" -> "Volume 1"; anything else is shown as it is.
    static func volumeName(_ s: String) -> String {
        guard let r = s.range(of: #"volume_?\d+$"#, options: .regularExpression) else { return s }
        return "Volume " + s[r].filter(\.isNumber)
    }
}
