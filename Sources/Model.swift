// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A machine is read over SSH (`ssh`: arguments for the ssh command) or, for a
/// Synology NAS, over SNMPv3 (`snmp`: address, optionally with ":port").
/// One of `ssh`, `snmp` or `local` is set.
struct HostConfig: Codable, Equatable { var name: String; var ssh: [String]?; var snmp: String?; var local: Bool? }
struct Disk: Identifiable { var mount: String; var total, used, avail: Double; var id: String { mount }
    var fraction: Double { used + avail > 0 ? used / (used + avail) : 0 } }
struct GPU { var util, memUsed, memTotal, temp: Double }

/// Programs with the same name, added up. CPU is a share of the whole machine; for graphics memory it is nil.
struct Program: Identifiable, Equatable { var name: String; var cpu: Double?; var memory: Double; var count = 1; var id: String { name } }
struct Container: Identifiable, Equatable {
    var name: String, state: String, status: String
    /// CPU is a share of the whole machine. Nil when it can't be read, or is not running.
    var cpu: Double?, memory: Double?
    var id: String { name }
    var trouble: String? { state == "restarting" ? "restarting" : state == "dead" ? "dead" : status.contains("(unhealthy)") ? "unhealthy" : nil }
}
/// A RAID volume or pool. `state` is nil when all is well; a parity check is a state, but not a fault.
struct DiskArray: Equatable { var name: String; var state: String?; var fault = false }

/// A drive in a NAS. `trouble` is nil when the NAS calls it healthy.
struct Drive: Identifiable, Equatable {
    var name: String, model = ""
    var trouble: String?
    var temp: Double?, badSectors: Int?
    /// Percent; only SSDs have it.
    var life: Int?
    var id: String { name }
}
/// "5 drives healthy". Unhealthy ones are among the warnings.
func driveSummary(_ d: [Drive]) -> String? {
    let ok = d.filter { $0.trouble == nil }.count
    return d.isEmpty ? nil : ok == d.count ? "\(ok) drive\(ok == 1 ? "" : "s") healthy" : "\(ok) of \(d.count) drives healthy"
}
/// The coolest and the hottest drive, or one temperature if they are the same.
func driveTemps(_ d: [Drive]) -> [Double] {
    let t = d.compactMap(\.temp).map { $0.rounded(.down) }
    return Array(Set([t.min(), t.max()].compactMap { $0 })).sorted()
}
/// A service or job that ended with an error. `program` is for jobs without a name of their own.
struct FailedService: Identifiable, Equatable { var name: String; var program: String?; var since: Double?; var id: String { name } }
/// Something the panel says about a machine. `keys` name what it is about and its state, so that a
/// message that was dismissed comes back when that changes.
struct Message: Equatable, Identifiable { var keys: [String]; var text: String; var urgent = false; var id: String { text } }

/// What the machine itself says needs doing. Nothing here is urgent enough for an alert, except a service that fails.
struct Upkeep: Equatable {
    /// The packages that ask for a restart; nil when none is needed.
    var restart: [String]?
    var updates: Int?, security = 0
    var failed: [FailedService]?
    /// A new version of the NAS's own system.
    var system = false
    var notes: [String] { messages([]).map(\.text) }
    func messages(_ dismissed: Set<String>) -> [Message] {
        func count(_ n: Int, _ s: String) -> String { "\(n) \(s)\(n == 1 ? "" : "s")" }
        var out: [Message] = []
        if let restart { out.append(Message(keys: ["restart " + restart.joined(separator: " ")], text: "Restart needed")) }
        if security > 0 { out.append(Message(keys: ["security \(security)"], text: count(security, "security update"))) }
        // Each has a key of its own, so that one more failure does not bring back the others.
        let f = (failed ?? []).map { "failed \($0.name) \($0.since ?? 0)" }.filter { !dismissed.contains($0) }
        if !f.isEmpty { out.append(Message(keys: f, text: count(f.count, "failed service"))) }
        if system { out.append(Message(keys: ["dsm"], text: "DSM update ready")) }
        return out.filter { !dismissed.isSuperset(of: $0.keys) }
    }
}

/// One reading. CPU and network need two readings, so they are nil in the first.
struct Sample {
    var cpu: Double?
    var cores = 0
    var memTotal = 0.0, memAvail = 0.0, swapTotal = 0.0, swapFree = 0.0
    var load = "", uptime = 0.0
    var rx: Double?, tx: Double?
    var temp: Double?
    var gpus: [GPU] = []
    var disks: [Disk] = []
    var volumeIO: [DiskIO] = [], driveIO: [DiskIO] = [], arrays: [DiskArray] = []
    var programs: [Program] = [], gpuPrograms: [Program] = [], containers: [Container] = []
    var drives: [Drive] = [], upkeep: Upkeep?
    var warnings: [String] { alarms.map(\.text) }
    var alarms: [Message] {
        arrays.compactMap { a in a.state.map { Self.alarm("\(a.name): \($0)") } } + drives.compactMap { d in d.trouble.map { Self.alarm("\(d.name): \($0)") } } + containers.compactMap { c in c.trouble.map { Self.alarm("Container \(c.name): \($0)") } }
    }
    private static func alarm(_ s: String) -> Message { Message(keys: [s], text: s, urgent: true) }
    /// Everything there is to say, without what was dismissed.
    func messages(_ problems: [Message], dismissed: Set<String> = []) -> [Message] {
        (alarms + problems).filter { !dismissed.isSuperset(of: $0.keys) } + (upkeep?.messages(dismissed) ?? [])
    }
    var ioTotal: Double? { let v = (volumeIO.isEmpty ? driveIO : volumeIO).compactMap { i in i.read.flatMap { r in i.write.map { r + $0 } } }; return v.isEmpty ? nil : v.reduce(0, +) }
    var busiest: Double? { (volumeIO + driveIO).compactMap(\.busy).max() }
    var memFraction: Double { memTotal > 0 ? (memTotal - memAvail) / memTotal : 0 }
}

/// The column for each card: the emptiest one, the leftmost if several are. Only collapsed cards count
/// as small, so that cards do not change columns when their contents do.
func cardColumns(collapsed: [Bool], count: Int) -> [Int] {
    var filled = Array(repeating: 0, count: max(1, count))
    return collapsed.map { c in
        let i = filled.indices.min { filled[$0] < filled[$1] }!
        filled[i] += c ? 1 : 7
        return i
    }
}

enum MachineList {
    /// The machine list file with its entries in the order of `names`. Entries that are not
    /// named keep their order at the end, and settings this version does not know are kept.
    static func reordered(_ file: Data, _ names: [String]) throws -> Data {
        var rest = try entries(file)
        var sorted: [[String: Any]] = []
        for n in names {
            if let i = rest.firstIndex(where: { $0["name"] as? String == n }) { sorted.append(rest.remove(at: i)) }
        }
        return try text(sorted + rest)
    }

    static func adding(_ file: Data, _ c: HostConfig) throws -> Data {
        guard let e = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any] else { throw CocoaError(.coderInvalidValue) }
        return try text(entries(file) + [e])
    }

    static func renaming(_ file: Data, _ old: String, _ new: String) throws -> Data {
        try text(entries(file).map { e in
            guard e["name"] as? String == old else { return e }
            var e = e; e["name"] = new; return e
        })
    }

    static func removing(_ file: Data, _ name: String) throws -> Data { try text(entries(file).filter { $0["name"] as? String != name }) }

    private static func entries(_ file: Data) throws -> [[String: Any]] {
        guard let e = try JSONSerialization.jsonObject(with: file) as? [[String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        return e
    }

    private static func text(_ entries: [[String: Any]]) throws -> Data {
        func json(_ v: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]), as: UTF8.self)
        }
        let lines = try entries.map { e -> String in
            let keys = e.keys.sorted { ($0 == "name" ? "" : $0) < ($1 == "name" ? "" : $1) }
            return "  { " + (try keys.map { "\(try json($0)): \(try json(e[$0]!))" }.joined(separator: ", ")) + " }"
        }
        return Data(("[\n" + lines.joined(separator: ",\n") + "\n]\n").utf8)
    }
}

extension Dictionary where Key == String {
    mutating func rename(_ old: String, _ new: String) { if let v = removeValue(forKey: old) { self[new] = v } }
}
extension Set where Element == String {
    mutating func rename(_ old: String, _ new: String) { if remove(old) != nil { insert(new) } }
}
