// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A machine is read over SSH (`ssh`: arguments for the ssh command) or, for a
/// Synology NAS, over SNMPv3 (`snmp`: address, optionally with ":port").
struct HostConfig: Codable { var name: String; var ssh: [String]?; var snmp: String? }
struct Disk: Identifiable { var mount: String; var total, used, avail: Double; var id: String { mount }
    var fraction: Double { used + avail > 0 ? used / (used + avail) : 0 } }
struct GPU { var util, memUsed, memTotal, temp: Double }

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
    var volumeIO: [DiskIO] = [], driveIO: [DiskIO] = [], warnings: [String] = []
    var ioTotal: Double? { let v = volumeIO.compactMap { i in i.read.flatMap { r in i.write.map { r + $0 } } }; return v.isEmpty ? nil : v.reduce(0, +) }
    var busiest: Double? { (volumeIO + driveIO).compactMap(\.busy).max() }
    var memFraction: Double { memTotal > 0 ? (memTotal - memAvail) / memTotal : 0 }
}
