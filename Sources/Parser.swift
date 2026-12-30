// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Turns the collector's output lines into samples.
struct Parser {
    private var cur = Sample()
    private var cpuNow: (busy: Double, total: Double)?, cpuPrev: (busy: Double, total: Double)?
    private var netNow = (rx: 0.0, tx: 0.0), netPrev: (rx: Double, tx: Double, up: Double)?
    private var disks: [Disk] = [], newDisks: [Disk] = []
    private var ioNow: [String: [Double]] = [:], ioPrev: [String: [Double]] = [:]
    // Listed less often than the rest, so the last list is kept.
    private var programs: [Program] = [], newPrograms: [Program] = [], gpuPrograms: [Program] = [], newGPUPrograms: [Program] = []
    private var containers: [Container] = [], newContainers: [Container]?
    private struct Use { var at: Double, cpu: Double, memory: Double, share: Double? }
    private var use: [String: Use] = [:]
    private var upkeep: Upkeep?, newUpkeep: Upkeep?

    mutating func feed(_ line: String) -> Sample? {
        let f = line.split(separator: " ").map(String.init)
        func num(_ i: Int) -> Double { i < f.count ? Double(f[i]) ?? 0 : 0 }
        switch f.first {
        case "@begin":
            cur = Sample(); netNow = (0, 0); newDisks = []; cpuNow = nil; ioNow = [:]; newPrograms = []; newGPUPrograms = []; newContainers = nil; newUpkeep = nil
        case "cpu":
            // user nice system idle iowait irq softirq steal; guest time is already in user.
            let v = (1...8).map(num), total = v.reduce(0, +)
            cpuNow = (total - v[3] - v[4], total)
        case "cpupct": cur.cpu = min(1, max(0, num(1) / 100))
        case "cores": cur.cores = Int(num(1))
        case "mem":
            let bytes = num(2) * 1024
            switch f.count > 1 ? f[1] : "" {
            case "MemTotal:": cur.memTotal = bytes
            case "MemAvailable:": cur.memAvail = bytes
            case "SwapTotal:": cur.swapTotal = bytes
            case "SwapFree:": cur.swapFree = bytes
            default: break
            }
        case "load": cur.load = f.dropFirst().prefix(3).joined(separator: "  ")
        case "uptime": cur.uptime = num(1)
        case "net": netNow.rx += num(1); netNow.tx += num(2)
        case "temp": if num(1) > 0 { cur.temp = max(cur.temp ?? 0, num(1) / 1000) }
        case "gpu" where f.count >= 5:
            cur.gpus.append(GPU(util: num(1) / 100, memUsed: num(2) * 1_048_576, memTotal: num(3) * 1_048_576, temp: num(4)))
        case "disk" where f.count >= 5:
            newDisks.append(Disk(mount: f[4...].joined(separator: " "), total: num(1) * 1024, used: num(2) * 1024, avail: num(3) * 1024))
        case "io" where f.count >= 5: ioNow[f[1]] = [num(2), num(3), num(4)]
        case "proc" where f.count >= 5:
            newPrograms.append(Program(name: f[4...].joined(separator: " "), cpu: num(1) / 100 / Double(max(1, cur.cores)), memory: num(2) * 1024, count: Int(num(3))))
        case "gproc" where f.count >= 3:
            let name = f[2...].joined(separator: " "), memory = num(1) * 1_048_576
            if let i = newGPUPrograms.firstIndex(where: { $0.name == name }) { newGPUPrograms[i].memory += memory; newGPUPrograms[i].count += 1 }
            else { newGPUPrograms.append(Program(name: name, memory: memory)) }
        case "array" where f.count >= 3: cur.arrays.append(DiskArray(name: f[1], state: f[2] == "ok" ? nil : f[2], fault: f[2] != "ok"))
        case "containers": newContainers = []
        case "container":
            let p = line.dropFirst("container ".count).split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            if p.count == 3 { newContainers?.append(Container(name: p[2], state: p[0], status: p[1])) }
        case "cuse" where f.count >= 5:
            // CPU time in millionths of a second; a container that restarted counts from zero again.
            let name = f[4], old = use[name], at = num(1), time = num(2) - (old?.cpu ?? 0), passed = at - (old?.at ?? at)
            use[name] = Use(at: at, cpu: num(2), memory: max(0, num(3)), share: passed > 0 && time >= 0 ? min(1, time / 1e6 / passed / Double(max(1, cur.cores))) : nil)
        case "upkeep": newUpkeep = Upkeep()
        case "restart": newUpkeep?.restart = Array(f.dropFirst())
        case "updates": newUpkeep?.updates = Int(num(1)); newUpkeep?.security = Int(num(2))
        case "services": newUpkeep?.failed = []
        case "failed" where f.count >= 3:
            let s = FailedService(name: f[2], program: f.count > 3 ? f[3] : nil, since: num(1) > 0 ? num(1) : nil), listed = newUpkeep?.failed ?? []
            newUpkeep?.failed = listed + [s]
        case "@end":
            if let n = cpuNow, let p = cpuPrev, n.total > p.total {
                cur.cpu = min(1, max(0, (n.busy - p.busy) / (n.total - p.total)))
            }
            cpuPrev = cpuNow
            if let p = netPrev, cur.uptime > p.up {
                cur.rx = max(0, netNow.rx - p.rx) / (cur.uptime - p.up)
                cur.tx = max(0, netNow.tx - p.tx) / (cur.uptime - p.up)
                let s = cur.uptime - p.up
                cur.driveIO = ioNow.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { name, now in
                    guard let old = ioPrev[name] else { return DiskIO(name: name) }
                    return DiskIO(name: name, read: max(0, now[0] - old[0]) / s, write: max(0, now[1] - old[1]) / s, busy: min(1, max(0, now[2] - old[2]) / 1000 / s))
                }
            }
            netPrev = (netNow.rx, netNow.tx, cur.uptime); ioPrev = ioNow
            if !newDisks.isEmpty { disks = newDisks }
            // Nil when they were not listed this time, or could not be.
            if let c = newContainers { containers = c }
            if !newPrograms.isEmpty { programs = newPrograms; gpuPrograms = newGPUPrograms }
            if var u = newUpkeep { u.failed = u.failed ?? upkeep?.failed; upkeep = u }
            cur.upkeep = upkeep
            // A reading that has stopped coming is not shown as if it were live.
            containers = containers.map { c in
                let u = c.state == "running" ? use[c.name].flatMap { cur.uptime - $0.at < 20 ? $0 : nil } : nil
                var c = c; c.cpu = u?.share; c.memory = u?.memory; return c
            }
            cur.disks = disks; cur.containers = containers; cur.programs = programs; cur.gpuPrograms = gpuPrograms
            return cur
        default: break
        }
        return nil
    }
}
