# SPDX-License-Identifier: GPL-3.0-or-later
"""Reads one Synology NAS. Mirrors Synology.swift. OIDs are from Synology's DiskStation MIB Guide."""
import re
import time

from .model import Disk, DiskArray, DiskIO, Drive, Sample, Upkeep, natural
from .snmp import Client

UCD, SYNO = "1.3.6.1.4.1.2021", "1.3.6.1.4.1.6574"
VOLUME_IO, DRIVE_IO, IFX = SYNO + ".102.1.1", SYNO + ".101.1.1", "1.3.6.1.2.1.31.1.1.1"
UPTIME = "1.3.6.1.2.1.25.1.1.0"
RAID_STATES = {2: "repairing", 3: "migrating", 4: "expanding", 5: "being deleted", 6: "being created", 7: "syncing",
               8: "checking parity", 9: "assembling", 10: "canceling", 11: "DEGRADED", 12: "CRASHED"}
NOT_DRIVES = ("synoboot", "loop", "md", "dm-", "ram", "zram")


class RateGroup:
    """Turns growing counters into rates. SNMP devices refresh their counters only every
    few seconds, so time is measured between refreshes, not between our requests."""

    def __init__(self):
        self.last, self.last_at, self.primed, self.rates = {}, 0.0, False, {}
        self.seen, self.seen_at = {}, 0.0

    def update(self, now, at, over=0, wraps=False):
        """`over`: rates are averaged over at least this many seconds, so that readings far apart miss nothing.
        `wraps`: counters are 32-bit and restart from zero at 4 GB."""
        if now == self.seen:
            # A long time without any change means the devices are idle.
            if self.primed and at - self.seen_at > 20:
                self.rates = {k: [0.0] * len(v) for k, v in now.items()}
            return self.rates
        self.seen, self.seen_at = now, at
        if self.rates and at - self.last_at < over:
            return self.rates
        # The first refresh seen only starts the clock: its true start time is unknown.
        if self.primed and at > self.last_at:
            self.rates = {
                k: [max(0.0, n - o + (2**32 if n < o and wraps else 0)) / (at - self.last_at)
                    for n, o in zip(v, self.last[k])]
                for k, v in now.items() if len(self.last.get(k, ())) == len(v)}
        elif self.last:
            self.primed = True
        self.last, self.last_at = now, at
        return self.rates


def volume_name(s):
    """"/dev/vg1/volume_1" or "volume1" -> "Volume 1"; anything else is shown as it is."""
    m = re.search(r"volume_?(\d+)$", s)
    return f"Volume {m[1]}" if m else s


def name_volumes(io, raid):
    """Some models call their volumes "dm-1" or "md3". Both tables list the volumes in the same
    order, so those are matched by position, unless the numbers of volumes differ."""
    out = {i: volume_name(n) for i, n in io.items()}
    unnamed = sorted(i for i, n in out.items() if not n.startswith("Volume "))
    left = [n for _, n in sorted(raid.items()) if n.startswith("Volume ") and n not in out.values()]
    if len(unnamed) == len(left):
        out.update(zip(unnamed, left))
    return out


def drive_trouble(status, health):
    """What DSM's Storage Manager says is wrong with a drive, or None."""
    return {4: "FAILING", 3: "CRITICAL", 2: "health warning"}.get(health) or {5: "CRASHED", 4: "system partition failed"}.get(status)


def _numbers(column):
    return {i: v for i, v in column.items() if isinstance(v, float)}


def _texts(column):
    return {i: v for i, v in column.items() if isinstance(v, str)}


class SynologyReader:
    step, over = 1, 0

    def set_pace(self, every):
        """`every`: seconds between the readings that are shown. Asking more often (`step`) times the counters' refreshes closely."""
        self.step = max(1, every // 5)
        self.over = every - self.step if every > 2 else 0

    def __init__(self, host, port, credentials):
        self.client = Client(host, port, credentials)
        self.cpu, self.net, self.volume_rates, self.drive_rates = (RateGroup() for _ in range(4))
        self.refresh_at = 0.0
        self.cores, self.ports, self.volume_names, self.drive_names = 0, {}, {}, {}
        self.volumes, self.arrays, self.drives, self.upkeep = [], [], [], None
        self.update_asked_at = None

    def poll(self):
        if time.monotonic() >= self.refresh_at:
            self._refresh_layout()
            self.refresh_at = time.monotonic() + 60
        s = Sample()
        cpu_oids = [f"{UCD}.11.{i}.0" for i in (50, 51, 52, 53, 54)]  # user nice system idle wait
        v = self.client.get(cpu_oids + [f"{UCD}.4.{i}.0" for i in (3, 4, 5, 6, 14, 15)]
                            + [f"{UCD}.10.1.5.{i}" for i in (1, 2, 3)] + [UPTIME, SYNO + ".1.2.0"])

        def n(oid):
            return v[oid] if isinstance(v.get(oid), float) else 0.0
        r = self.cpu.update({"cpu": [n(o) for o in cpu_oids]}, time.monotonic(), self.over, wraps=True).get("cpu")
        if r and sum(r) > 0:
            s.cpu = (sum(r) - r[3] - r[4]) / sum(r)
        s.cores = self.cores
        s.swap_total, s.swap_free, s.mem_total = (n(f"{UCD}.4.{i}.0") * 1024 for i in (3, 4, 5))
        s.mem_avail = sum(n(f"{UCD}.4.{i}.0") for i in (6, 14, 15)) * 1024
        s.load = "  ".join(f"{n(f'{UCD}.10.1.5.{i}') / 100:.2f}" for i in (1, 2, 3))
        s.uptime = n(UPTIME) / 100
        s.temp = v[SYNO + ".1.2.0"] if isinstance(v.get(SYNO + ".1.2.0"), float) else None
        s.disks, s.arrays, s.drives, s.upkeep = self.volumes, self.arrays, self.drives, self.upkeep

        rx, tx = _numbers(self.client.column(IFX + ".6")), _numbers(self.client.column(IFX + ".10"))
        rates = self.net.update({name: [rx.get(i, 0.0), tx.get(i, 0.0)] for i, name in self.ports.items()}, time.monotonic(), self.over)
        if rates:
            s.rx, s.tx = sum(r[0] for r in rates.values()), sum(r[1] for r in rates.values())
        s.volume_io = self._read_io(VOLUME_IO, self.volume_names, self.volume_rates)
        s.drive_io = self._read_io(DRIVE_IO, self.drive_names, self.drive_rates)
        return s

    def _read_io(self, base, names, rates):
        r, w = self.client.column(base + ".12"), self.client.column(base + ".13")
        # Some DSM versions offer only the 32-bit counters for volumes.
        wraps = not r or not w
        if wraps:
            r, w = self.client.column(base + ".3"), self.client.column(base + ".4")
        r, w, busy = _numbers(r), _numbers(w), _numbers(self.client.column(base + ".8"))
        now = {name: [r[i], w[i]] for i, name in names.items() if i in r and i in w}
        out = rates.update(now, time.monotonic(), self.over, wraps)
        return [DiskIO(name, *out.get(name, (None, None)), min(1.0, busy[i] / 100) if i in busy else None)
                for i, name in sorted(names.items(), key=lambda x: natural(x[1]))]

    def _read_drives(self):
        """Health as DSM's Storage Manager shows it. Models and versions differ in what they offer."""
        ids, names, models = (_texts(self.client.column(f"{SYNO}.2.1.1.{i}")) for i in (2, 12, 3))
        status, health, temps, bad, life = (_numbers(self.client.column(f"{SYNO}.2.1.1.{i}")) for i in (5, 13, 6, 9, 11))
        out = []
        for i, disk in ids.items():
            name = names.get(i, "").strip() or disk.strip()
            if name:
                out.append(Drive(name, models.get(i, "").strip(), drive_trouble(status.get(i), health.get(i)),
                                 temps[i] if temps.get(i, 0) > 0 else None, int(bad[i]) if bad.get(i, -1) >= 0 else None,
                                 int(life[i]) if 0 <= life.get(i, -1) <= 100 else None))
        return sorted(out, key=lambda d: natural(d.name))

    def _refresh_layout(self):
        """Names and sizes, which rarely change."""
        c = self.client.column
        self.cores = len(c("1.3.6.1.2.1.25.3.3.1.2"))
        # Physical ports only; bonds and bridges count twice.
        self.ports = {i: n for i, n in _texts(c(IFX + ".1")).items() if n.startswith("eth")}
        self.drive_names = {i: n for i, n in _texts(c(DRIVE_IO + ".2")).items() if not n.startswith(NOT_DRIVES)}
        self.drives = self._read_drives()
        # The NAS may ask Synology's server for this, so once an hour is enough.
        if self.update_asked_at is None or time.monotonic() - self.update_asked_at > 3600:
            self.update_asked_at = time.monotonic()
            state = self.client.get([SYNO + ".1.5.4.0"]).get(SYNO + ".1.5.4.0")
            self.upkeep = Upkeep(system=state == 1) if isinstance(state, float) else None
        raid = SYNO + ".3.1.1"
        names, status = _texts(c(raid + ".2")), _numbers(c(raid + ".3"))
        free, total = _numbers(c(raid + ".4")), _numbers(c(raid + ".5"))
        self.volume_names = name_volumes(_texts(c(VOLUME_IO + ".2")), names)
        self.volumes, self.arrays = [], []
        for i, name in sorted(names.items()):
            state = int(status.get(i, 1))
            # 2 to 10 are routine work, such as a parity check.
            self.arrays.append(DiskArray(name, None if state == 1 else RAID_STATES.get(state, f"status {state}"), not 1 <= state <= 10))
            if name.startswith("Volume") and total.get(i, 0) > 0 and i in free:
                self.volumes.append(Disk(name, total[i], total[i] - free[i], free[i]))
