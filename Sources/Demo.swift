// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Made-up machines for pictures: `OutpostMonitor --snapshot <folder> 1 --demo`.
enum Demo {
    /// A month of made-up readings for the first machine, and a few events.
    static func history(_ h: HistoryStore) {
        let now = Date().timeIntervalSince1970, start = now - 30 * 86400
        for m in stride(from: start, to: now, by: 60) {
            if m > now - 9 * 3600, m < now - 8 * 3600 { continue }  // switched off for an hour
            let x = (m - start) / 3600, job = sin(x / 5.3) > 0.1 ? 1.0 : 0.0, r = sin(m / 77) * sin(m / 311)
            var s = Sample()
            s.cpu = 0.08 + 0.72 * job + 0.08 * r; s.memTotal = 100; s.memAvail = 72 - 34 * job - 4 * r; s.temp = 48 + 27 * job + 4 * r
            s.gpus = [GPU(util: max(0, 0.02 + 0.9 * job + 0.06 * r), memUsed: 8 + 74 * job + 5 * r, memTotal: 100, temp: 41 + 30 * job + 3 * r)]
            s.driveIO = [DiskIO(name: "nvme0n1", read: 3e8 * max(0, 0.1 + 0.6 * job * abs(r)), write: 9e7 * max(0.02, abs(r)), busy: 0.05 + 0.4 * job * abs(r))]
            s.rx = 4e6 * (0.2 + abs(r)); s.tx = 9e5 * (0.3 + abs(sin(m / 190)))
            h.add("Desktop", s, at: m)
        }
        for (ago, text) in [(200.0, "/data is 90% full"), (31, "CPU is at 96°C"), (30.6, "CPU is back to 88°C"), (9, "Offline"), (8, "Back online"), (2, "container photos is unhealthy"), (1.9, "container photos is running again")] {
            h.log("Desktop", text, at: now - ago * 3600)
        }
    }

    static func machines() -> [HostMonitor] {
        let gb = 1_073_741_824.0, tb = 1024 * gb, mb = 1_048_576.0
        /// A smooth, repeatable curve between 0 and 1.
        func wave(_ i: Int, _ seed: Double) -> Double {
            let x = Double(i)
            return 0.5 + 0.28 * sin(x / 9 + seed) + 0.14 * sin(x / 3.1 + seed * 2) + 0.08 * sin(x * 1.7 + seed * 3)
        }
        func disk(_ m: String, _ total: Double, _ f: Double) -> Disk { Disk(mount: m, total: total, used: total * f, avail: total * (1 - f)) }
        func machine(_ name: String, _ make: (Int) -> Sample) -> HostMonitor {
            let h = HostMonitor(HostConfig(name: name, ssh: name == "NAS" ? nil : ["demo"], snmp: name == "NAS" ? "demo" : nil))
            h.show((0..<HostMonitor.historyLength).map(make))
            return h
        }
        let all = [
            machine("Desktop") { i in
                var s = Sample(); s.cpu = 0.35 + 0.5 * wave(i, 1); s.cores = 24; s.temp = 67
                s.memTotal = 128 * gb; s.memAvail = 74 * gb; s.uptime = 9 * 86400 + 4 * 3600; s.load = "14.20  12.85  11.40"
                s.gpus = [GPU(util: 0.6 + 0.35 * wave(i, 4), memUsed: 17.2 * gb, memTotal: 24 * gb, temp: 88)]
                s.disks = [disk("/", 1.8 * tb, 0.46), disk("/data", 7.3 * tb, 0.78)]
                s.rx = 3.4 * mb; s.tx = 820 * 1024
                let d = wave(i, 2.2)
                s.driveIO = [DiskIO(name: "nvme0n1", read: 610 * mb * d, write: 120 * mb * d, busy: 0.6 * d), DiskIO(name: "nvme1n1", read: 2 * mb, write: 14 * mb * d, busy: 0.04)]
                s.programs = [("python", 0.21, 18.4, 12), ("ffmpeg", 0.11, 1.9, 1), ("postgres", 0.03, 6.2, 9), ("node", 0.012, 2.1, 4), ("dockerd", 0.004, 0.4, 1), ("jupyter-lab", 0.001, 3.3, 1)]
                    .map { Program(name: $0.0, cpu: $0.1, memory: $0.2 * gb, count: $0.3) }
                s.gpuPrograms = [Program(name: "python", memory: 16.8 * gb, count: 2)]
                s.containers = [("database", 0.031, 2.4), ("photos", 0.118, 1.7), ("proxy", 0.002, 0.06), ("wiki", 0.006, 0.41)].map { Container(name: $0.0, state: "running", status: "Up 9 days", cpu: $0.1, memory: $0.2 * gb) } + [Container(name: "old-import", state: "exited", status: "Exited (0) 3 weeks ago")]
                s.upkeep = Upkeep(updates: 3, failed: [])
                return s
            },
            machine("Web server") { i in
                var s = Sample(); s.cpu = 0.05 + 0.3 * wave(i, 2.5); s.cores = 4
                s.memTotal = 8 * gb; s.memAvail = 4.9 * gb; s.uptime = 63 * 86400 + 11 * 3600; s.load = "0.42  0.38  0.35"
                s.disks = [disk("/", 150 * gb, 0.31)]
                s.rx = 240 * 1024; s.tx = 1.9 * mb
                s.upkeep = Upkeep(restart: ["linux-image-generic", "openssl"], updates: 14, security: 5, failed: [FailedService(name: "nightly-backup.service", since: Date().timeIntervalSince1970 - 31 * 3600)])
                return s
            },
            machine("NAS") { i in
                var s = Sample(); s.cpu = 0.08 + 0.2 * wave(i, 0.4); s.cores = 4; s.temp = 43
                s.memTotal = 16 * gb; s.memAvail = 11.3 * gb; s.uptime = 41 * 86400 + 7 * 3600; s.load = "1.10  0.94  0.88"
                s.disks = [disk("Volume 1", 28 * tb, 0.62)]
                let w = wave(i, 3.3)
                s.volumeIO = [DiskIO(name: "Volume 1", read: 180 * mb * w, write: 34 * mb * w, busy: 0.7 * w)]
                s.driveIO = (1...4).map { DiskIO(name: "sata\($0)", read: 45 * mb * w, write: 9 * mb * w, busy: min(1, (0.5 + 0.08 * Double($0)) * w)) }
                s.rx = 35 * mb; s.tx = 182 * mb
                s.drives = (1...4).map { Drive(name: "Drive \($0)", model: "8 TB hard drive", temp: 35 + Double($0), badSectors: 0) }
                s.arrays = [DiskArray(name: "Volume 1"), DiskArray(name: "Storage Pool 1")]
                s.upkeep = Upkeep()
                return s
            },
            machine("Laptop") { i in
                var s = Sample(); s.cpu = 0.04 + 0.25 * wave(i, 5.2); s.cores = 8
                s.memTotal = 16 * gb; s.memAvail = 6.1 * gb; s.uptime = 2 * 86400 + 5 * 3600; s.load = "1.82  1.95  2.10"
                s.disks = [disk("/", 460 * gb, 0.55)]
                s.rx = 12 * 1024; s.tx = 4 * 1024
                return s
            },
        ]
        all[0].problems = [Message(keys: ["gpuTemp GPU"], text: "GPU is at 88°C", urgent: true)]
        return all
    }
}
