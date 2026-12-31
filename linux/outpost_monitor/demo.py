# SPDX-License-Identifier: GPL-3.0-or-later
"""Made-up machines for pictures: `outpost-monitor --snapshot <folder> 1 --demo`. The same ones as in Demo.swift."""
import time
from math import sin

from .model import GPU, Container, Disk, DiskArray, DiskIO, Drive, FailedService, HostConfig, Message, Program, Sample, Upkeep
from .monitor import HostMonitor

MB, GB, TB, DAY = 2**20, 2**30, 2**40, 86400


def wave(i, seed):
    """A smooth, repeatable curve between 0 and 1."""
    return 0.5 + 0.28 * sin(i / 9 + seed) + 0.14 * sin(i / 3.1 + seed * 2) + 0.08 * sin(i * 1.7 + seed * 3)


def disk(mount, total, used):
    return Disk(mount, total, total * used, total * (1 - used))


def desktop(i):
    return Sample(cpu=0.35 + 0.5 * wave(i, 1), cores=24, temp=67, mem_total=128 * GB, mem_avail=74 * GB, uptime=9 * DAY + 4 * 3600,
                  load="14.20  12.85  11.40", gpus=[GPU(0.6 + 0.35 * wave(i, 4), 17.2 * GB, 24 * GB, 88)],
                  disks=[disk("/", 1.8 * TB, 0.46), disk("/data", 7.3 * TB, 0.78)], rx=3.4 * MB, tx=820 * 1024,
                  drive_io=[DiskIO("nvme0n1", 610 * MB * wave(i, 2.2), 120 * MB * wave(i, 2.2), 0.6 * wave(i, 2.2)),
                            DiskIO("nvme1n1", 2 * MB, 14 * MB * wave(i, 2.2), 0.04)],
                  programs=[Program(n, cpu, memory * GB, count) for n, cpu, memory, count in (
                      ("python", 0.21, 18.4, 12), ("ffmpeg", 0.11, 1.9, 1), ("postgres", 0.03, 6.2, 9), ("node", 0.012, 2.1, 4),
                      ("dockerd", 0.004, 0.4, 1), ("jupyter-lab", 0.001, 3.3, 1))],
                  gpu_programs=[Program("python", None, 16.8 * GB, 2)],
                  containers=[Container(n, "running", "Up 9 days", cpu, memory * GB) for n, cpu, memory in (
                      ("database", 0.031, 2.4), ("photos", 0.118, 1.7), ("proxy", 0.002, 0.06), ("wiki", 0.006, 0.41))]
                  + [Container("old-import", "exited", "Exited (0) 3 weeks ago")],
                  upkeep=Upkeep(updates=3, failed=[]))


def web_server(i):
    return Sample(cpu=0.05 + 0.3 * wave(i, 2.5), cores=4, mem_total=8 * GB, mem_avail=4.9 * GB, uptime=63 * DAY + 11 * 3600,
                  load="0.42  0.38  0.35", disks=[disk("/", 150 * GB, 0.31)], rx=240 * 1024, tx=1.9 * MB,
                  upkeep=Upkeep(["linux-image-generic", "openssl"], 14, 5, [FailedService("nightly-backup.service", None, time.time() - 31 * 3600)]))


def nas(i):
    w = wave(i, 3.3)
    return Sample(cpu=0.08 + 0.2 * wave(i, 0.4), cores=4, temp=43, mem_total=16 * GB, mem_avail=11.3 * GB, uptime=41 * DAY + 7 * 3600,
                  load="1.10  0.94  0.88", disks=[disk("Volume 1", 28 * TB, 0.62)], rx=35 * MB, tx=182 * MB,
                  volume_io=[DiskIO("Volume 1", 180 * MB * w, 34 * MB * w, 0.7 * w)],
                  drive_io=[DiskIO(f"sata{d}", 45 * MB * w, 9 * MB * w, min(1, (0.5 + 0.08 * d) * w)) for d in range(1, 5)],
                  drives=[Drive(f"Drive {d}", "8 TB hard drive", None, 35 + d, 0) for d in range(1, 5)],
                  arrays=[DiskArray("Volume 1"), DiskArray("Storage Pool 1")], upkeep=Upkeep())


def laptop(i):
    return Sample(cpu=0.04 + 0.25 * wave(i, 5.2), cores=8, mem_total=16 * GB, mem_avail=6.1 * GB, uptime=2 * DAY + 5 * 3600,
                  load="1.82  1.95  2.10", disks=[disk("/", 460 * GB, 0.55)], rx=12 * 1024, tx=4 * 1024)


class DemoHost(HostMonitor):
    def __init__(self, name, make):
        super().__init__(HostConfig(name, **{"snmp": "demo"} if name == "NAS" else {"ssh": ["demo"]}), None, b"", None)
        for i in range(self.history_length()):
            self._accept(make(i))

    def start(self):
        pass


def history(store):
    """A month of made-up readings for the first machine, and a few events."""
    now = time.time()
    start = now - 30 * DAY
    for m in range(30 * 1440):
        t = start + m * 60
        if now - 9 * 3600 < t < now - 8 * 3600:
            continue  # switched off for an hour
        x = m / 60
        job, r = 1.0 if sin(x / 5.3) > 0.1 else 0.0, sin(m / 77) * sin(m / 311)
        store.add("Desktop", Sample(
            cpu=0.08 + 0.72 * job + 0.08 * r, mem_total=100, mem_avail=72 - 34 * job - 4 * r, temp=48 + 27 * job + 4 * r,
            gpus=[GPU(max(0, 0.02 + 0.9 * job + 0.06 * r), 8 + 74 * job + 5 * r, 100, 41 + 30 * job + 3 * r)],
            drive_io=[DiskIO("nvme0n1", 3e8 * max(0, 0.1 + 0.6 * job * abs(r)), 9e7 * max(0.02, abs(r)), 0.05 + 0.4 * job * abs(r))],
            rx=4e6 * (0.2 + abs(r)), tx=9e5 * (0.3 + abs(sin(m / 190)))), t)
    for hours, text in ((200, "/data is 90% full"), (31, "CPU is at 96°C"), (30.6, "CPU is back to 88°C"), (9, "Offline"), (8, "Back online"),
                        (2, "container photos is unhealthy"), (1.9, "container photos is running again")):
        store.log("Desktop", text, now - hours * 3600)


def machines():
    all_ = [DemoHost("Desktop", desktop), DemoHost("Web server", web_server), DemoHost("NAS", nas), DemoHost("Laptop", laptop)]
    all_[0].problems = [Message(["gpuTemp GPU"], "GPU is at 88°C", True)]
    return all_
