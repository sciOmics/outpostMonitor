// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Made-up machines for pictures: `OutpostMonitor --snapshot <folder> 1 --demo`.
enum Demo {
    static func machines() -> [HostMonitor] {
        let gb = 1_073_741_824.0, tb = 1024 * gb, mb = 1_048_576.0
        /// A smooth, repeatable curve between 0 and 1.
        func wave(_ i: Int, _ seed: Double) -> Double {
            let x = Double(i)
            return 0.5 + 0.28 * sin(x / 9 + seed) + 0.14 * sin(x / 3.1 + seed * 2) + 0.08 * sin(x * 1.7 + seed * 3)
        }
        func disk(_ m: String, _ total: Double, _ f: Double) -> Disk { Disk(mount: m, total: total, used: total * f, avail: total * (1 - f)) }
        func machine(_ name: String, _ make: (Int) -> Sample) -> HostMonitor {
            let h = HostMonitor(HostConfig(name: name, ssh: nil, snmp: nil))
            h.show((0..<HostMonitor.historyLength).map(make))
            return h
        }
        return [
            machine("Desktop") { i in
                var s = Sample(); s.cpu = 0.35 + 0.5 * wave(i, 1); s.cores = 24; s.temp = 67
                s.memTotal = 128 * gb; s.memAvail = 74 * gb; s.uptime = 9 * 86400 + 4 * 3600; s.load = "14.20  12.85  11.40"
                s.gpus = [GPU(util: 0.6 + 0.35 * wave(i, 4), memUsed: 17.2 * gb, memTotal: 24 * gb, temp: 71)]
                s.disks = [disk("/", 1.8 * tb, 0.46), disk("/data", 7.3 * tb, 0.78)]
                s.rx = 3.4 * mb; s.tx = 820 * 1024
                return s
            },
            machine("Web server") { i in
                var s = Sample(); s.cpu = 0.05 + 0.3 * wave(i, 2.5); s.cores = 4
                s.memTotal = 8 * gb; s.memAvail = 4.9 * gb; s.uptime = 63 * 86400 + 11 * 3600; s.load = "0.42  0.38  0.35"
                s.disks = [disk("/", 150 * gb, 0.31)]
                s.rx = 240 * 1024; s.tx = 1.9 * mb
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
    }
}
