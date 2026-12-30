# SPDX-License-Identifier: GPL-3.0-or-later
"""Limits, and rules for RAID, drives, containers and services. Mirrors Problems.swift. Kept free of clocks and
system calls so it can be tested."""
import math
from dataclasses import dataclass

from .model import Message


@dataclass(frozen=True)
class Limit:
    """A limit that can be set for each machine. 0 switches it off."""
    key: str
    title: str
    short: str
    unit: str
    usual: int
    hold: int       # seconds it must last: heat and memory come in short spikes, a full disk does not
    margin: int     # how far below the limit it must fall to count as over, so it cannot flicker

    def heat(self, t, limit):
        """How warm a temperature is, as the style for its text: "warning" from 80% of the limit, "error" at the
        limit, where alerts start. A limit that is switched off still says what is hot, by its usual value."""
        top = limit if limit > 0 else self.usual
        return "error" if t >= top else "warning" if t >= top * 0.8 else "success"

    def values(self, s):
        """Every reading this limit applies to, with a name for it. Percentages are 0-100."""
        match self.key:
            case "cpuTemp":
                return [] if s.temp is None else [("CPU", s.temp)]
            case "gpuTemp":
                many = len(s.gpus) > 1
                return [(f"GPU {i}" if many else "GPU", g.temp) for i, g in enumerate(s.gpus, 1) if g.temp > 0]
            case "driveTemp":
                return [(d.name, d.temp) for d in s.drives if d.temp is not None]
            case "memory":
                return [("Memory", s.mem_fraction * 100)] if s.mem_total > 0 else []
            case "space":
                return [(d.mount, d.fraction * 100) for d in s.disks]


LIMITS = [Limit("cpuTemp", "CPU temperature", "CPU °C", "°C", 95, 180, 5),
          Limit("gpuTemp", "GPU temperature", "GPU °C", "°C", 87, 180, 5),
          Limit("driveTemp", "Drive temperature", "DRV °C", "°C", 60, 180, 5),
          Limit("memory", "Memory use", "MEM %", "%", 95, 180, 2),
          Limit("space", "Disk space used", "DSK %", "%", 90, 60, 2)]


@dataclass
class Condition:
    """Something that is wrong with a machine, or could be. `wrong` is True or False, or None between
    a limit and its margin, where nothing changes. `title`, `detail` and `over` are for the alerts."""
    key: str
    wrong: bool | None
    hold: float
    title: str
    detail: str
    over: str


@dataclass
class Event:
    machine: str
    text: str
    detail: str

    @property
    def title(self):
        return f"{self.machine}: {self.text}"


class ProblemTracker:
    """Decides when a condition has lasted long enough to announce, and when it is over."""

    def __init__(self):
        self.states, self.last_tick = {}, None  # machine -> condition key -> (alerted, since)

    def tick(self, now, machines):
        """`machines`: the conditions of every machine that is answering. One that is not keeps its state."""
        # Readings from before a sleep say nothing about how long something lasted.
        slept = self.last_tick is not None and now - self.last_tick > 30
        self.last_tick = now
        out = []
        for name, conditions in sorted(machines.items()):
            known, new = self.states.get(name, {}), {}
            for c in conditions:
                alerted, since = known.get(c.key, (False, None))
                if c.wrong is None or c.wrong == alerted:
                    since = None
                else:
                    since = now if since is None or slept else since
                    if now - since >= c.hold:
                        alerted, since = c.wrong, None
                        out.append(Event(name, c.title if c.wrong else c.over, c.detail if c.wrong else ""))
                new[c.key] = alerted, since
            # A limit that was switched off, or a disk or container that is gone, is forgotten.
            self.states[name] = new
        return out

    def going(self, machine):
        """Conditions of a machine that were announced and are not over."""
        return {key for key, (alerted, _) in self.states.get(machine, {}).items() if alerted}


class ContainerWatch:
    """Remembers which containers were seen running, so only those that stop are a problem."""

    def __init__(self):
        self.ran = set()

    def conditions(self, containers):
        for c in containers:
            if c.state == "running":
                self.ran.add(c.name)
            # A job that is done, or a container stopped in an orderly way.
            if c.state == "exited" and c.status.startswith("Exited (0)"):
                self.ran.discard(c.name)
        self.ran &= {c.name for c in containers}  # removed on purpose
        out = []
        for c in containers:
            what = c.trouble or ("stopped" if c.state != "running" and c.name in self.ran else None)
            if what or c.name in self.ran:
                # Listed every 30 seconds; an update or a restart is usually over by the second look.
                out.append(Condition(f"container {c.name}", bool(what), 60, f"container {c.name} {'' if what == 'stopped' else 'is '}{what}",
                                     c.status, f"container {c.name} is running again"))
        return out


class ServiceWatch:
    """Remembers which services had already failed when watching began, so only new failures are a problem."""

    def __init__(self):
        self.known = None

    def conditions(self, failed):
        if self.known is None:
            self.known = {f.key for f in failed}
        return [Condition(f"service {f.key}", True, 0, f"{f.program or f.name} failed",
                          f"The job {f.name} ended with an error." if f.program else "A service or job ended with an error.", "")
                for f in failed if f.key not in self.known]


def to_show(conditions, going):
    """What the panel should say besides `Sample.warnings` and the upkeep: limits, and containers that stopped."""
    limits = tuple(limit.key + " " for limit in LIMITS)
    return [Message([c.key], c.title[:1].upper() + c.title[1:], True) for c in conditions if c.key in going
            and (c.key.startswith(limits) or c.key.startswith("container ") and c.title.endswith(" stopped"))]


def conditions(s, limits, health, watch, services):
    """`limits(limit)` gives the value to use; `health`: whether RAID, drives, containers and services are watched."""
    out = []
    for limit in LIMITS:
        at = limits(limit)
        for name, v in limit.values(s) if at > 0 else []:
            now, minutes = f"{math.floor(v + 0.5)}{limit.unit}", limit.hold // 60
            out.append(Condition(
                f"{limit.key} {name}", True if v >= at else False if v < at - limit.margin else None, limit.hold,
                f"{name} is {now} full" if limit.key == "space" else f"{name} is at {now}",
                f"At or over your limit of {at}{limit.unit} for {'a minute' if minutes == 1 else f'{minutes} minutes'}.",
                f"{name} is back to {now}"))
    if health:
        # An array that is being repaired is not healthy yet, so it stays as it was.
        out += [Condition(f"array {a.name}", True if a.fault else False if a.state is None else None, 10,
                          f"{a.name} is {a.state}", "Check its drives.", f"{a.name} is healthy again") for a in s.arrays]
        out += [Condition(f"drive {d.name}", d.trouble is not None, 60, f"{d.name}: {d.trouble}",
                          "Check it in DSM's Storage Manager, and that your backups are up to date.", f"{d.name} is healthy again") for d in s.drives]
        out += watch.conditions(s.containers)
        if s.upkeep and s.upkeep.failed is not None:
            out += services.conditions(s.upkeep.failed)
    return out
