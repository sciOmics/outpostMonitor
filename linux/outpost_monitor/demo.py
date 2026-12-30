# SPDX-License-Identifier: GPL-3.0-or-later
"""Made-up machines for pictures: `outpost-monitor --snapshot <folder> 1 --demo`. The same ones as in Demo.swift."""
from math import sin

from .model import GPU, Disk, DiskIO, HostConfig, Sample
from .monitor import HISTORY, HostMonitor

MB, GB, TB, DAY = 2**20, 2**30, 2**40, 86400


def wave(i, seed):
    """A smooth, repeatable curve between 0 and 1."""
    return 0.5 + 0.28 * sin(i / 9 + seed) + 0.14 * sin(i / 3.1 + seed * 2) + 0.08 * sin(i * 1.7 + seed * 3)


def disk(mount, total, used):
    return Disk(mount, total, total * used, total * (1 - used))


def desktop(i):
    return Sample(cpu=0.35 + 0.5 * wave(i, 1), cores=24, temp=67, mem_total=128 * GB, mem_avail=74 * GB, uptime=9 * DAY + 4 * 3600,
                  load="14.20  12.85  11.40", gpus=[GPU(0.6 + 0.35 * wave(i, 4), 17.2 * GB, 24 * GB, 71)],
                  disks=[disk("/", 1.8 * TB, 0.46), disk("/data", 7.3 * TB, 0.78)], rx=3.4 * MB, tx=820 * 1024)


def web_server(i):
    return Sample(cpu=0.05 + 0.3 * wave(i, 2.5), cores=4, mem_total=8 * GB, mem_avail=4.9 * GB, uptime=63 * DAY + 11 * 3600,
                  load="0.42  0.38  0.35", disks=[disk("/", 150 * GB, 0.31)], rx=240 * 1024, tx=1.9 * MB)


def nas(i):
    w = wave(i, 3.3)
    return Sample(cpu=0.08 + 0.2 * wave(i, 0.4), cores=4, temp=43, mem_total=16 * GB, mem_avail=11.3 * GB, uptime=41 * DAY + 7 * 3600,
                  load="1.10  0.94  0.88", disks=[disk("Volume 1", 28 * TB, 0.62)], rx=35 * MB, tx=182 * MB,
                  volume_io=[DiskIO("Volume 1", 180 * MB * w, 34 * MB * w, 0.7 * w)],
                  drive_io=[DiskIO(f"sata{d}", 45 * MB * w, 9 * MB * w, min(1, (0.5 + 0.08 * d) * w)) for d in range(1, 5)])


def laptop(i):
    return Sample(cpu=0.04 + 0.25 * wave(i, 5.2), cores=8, mem_total=16 * GB, mem_avail=6.1 * GB, uptime=2 * DAY + 5 * 3600,
                  load="1.82  1.95  2.10", disks=[disk("/", 460 * GB, 0.55)], rx=12 * 1024, tx=4 * 1024)


class DemoHost(HostMonitor):
    def __init__(self, name, make):
        super().__init__(HostConfig(name), None, b"", None)
        for i in range(HISTORY):
            self._accept(make(i))

    def start(self):
        pass


def machines():
    return [DemoHost("Desktop", desktop), DemoHost("Web server", web_server), DemoHost("NAS", nas), DemoHost("Laptop", laptop)]
