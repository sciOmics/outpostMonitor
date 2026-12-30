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
    var id: String { name }
    var trouble: String? { state == "restarting" ? "restarting" : state == "dead" ? "dead" : status.contains("(unhealthy)") ? "unhealthy" : nil }
}
/// A RAID volume or pool. `state` is nil when all is well; a parity check is a state, but not a fault.
struct DiskArray: Equatable { var name: String; var state: String?; var fault = false }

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
    var warnings: [String] {
        arrays.compactMap { a in a.state.map { "\(a.name): \($0)" } } + containers.compactMap { c in c.trouble.map { "Container \(c.name): \($0)" } }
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
