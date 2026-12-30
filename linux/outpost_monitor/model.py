# SPDX-License-Identifier: GPL-3.0-or-later
"""Readings, the machine list, and the parser for collector.sh. Mirrors Model.swift and Parser."""
import json
import re
from dataclasses import dataclass, field, replace


@dataclass
class HostConfig:
    """Read over SSH (`ssh`: arguments for the ssh command) or, for a Synology NAS,
    over SNMPv3 (`snmp`: address, optionally with ":port"). One of `ssh`, `snmp` or `local` is set."""
    name: str
    ssh: list | None = None
    snmp: str | None = None
    local: bool | None = None  # this computer, without SSH


@dataclass
class Disk:
    mount: str
    total: float
    used: float
    avail: float

    @property
    def fraction(self):
        return self.used / (self.used + self.avail) if self.used + self.avail > 0 else 0.0


@dataclass
class GPU:
    util: float
    mem_used: float
    mem_total: float
    temp: float


@dataclass
class DiskIO:
    """Read and write speed, and how busy the device is, for one volume or drive."""
    name: str
    read: float | None = None
    write: float | None = None
    busy: float | None = None


@dataclass
class DiskArray:
    """A RAID volume or pool. `state` is None when all is well; a parity check is a state, but not a fault."""
    name: str
    state: str | None = None
    fault: bool = False


@dataclass
class Program:
    """Programs with the same name, added up. CPU is a share of the whole machine; for graphics memory it is None."""
    name: str
    cpu: float | None
    memory: float
    count: int = 1


@dataclass
class Container:
    name: str
    state: str
    status: str
    cpu: float | None = None     # a share of the whole machine; None when it can't be read, or is not running
    memory: float | None = None

    @property
    def trouble(self):
        if self.state in ("restarting", "dead"):
            return self.state
        return "unhealthy" if "(unhealthy)" in self.status else None


@dataclass
class Drive:
    """A drive in a NAS. `trouble` is None when the NAS calls it healthy."""
    name: str
    model: str = ""
    trouble: str | None = None
    temp: float | None = None
    bad_sectors: int | None = None
    life: int | None = None      # percent; only SSDs have it


def drive_summary(drives):
    """"5 drives healthy". Unhealthy ones are among the warnings."""
    if not drives:
        return None
    ok = sum(d.trouble is None for d in drives)
    return f"{ok} drive{'' if ok == 1 else 's'} healthy" if ok == len(drives) else f"{ok} of {len(drives)} drives healthy"


def drive_temps(drives):
    """The coolest and the hottest drive, or one temperature if they are the same."""
    temps = [int(d.temp) for d in drives if d.temp is not None]
    return sorted({min(temps), max(temps)}) if temps else []


@dataclass
class FailedService:
    """A service or job that ended with an error. `program` is for jobs without a name of their own."""
    name: str
    program: str | None = None
    since: float | None = None

    @property
    def key(self):
        # With its time, so that a service that fails once more counts again.
        return f"{self.name} {self.since or 0:.0f}"


@dataclass
class Message:
    """Something the panel says about a machine. `keys` name what it is about and its state, so that a
    message that was dismissed comes back when that changes."""
    keys: list
    text: str
    urgent: bool = False


@dataclass
class Upkeep:
    """What the machine itself says needs doing. Nothing here is urgent enough for an alert, except a service that fails."""
    restart: list | None = None  # the packages that ask for a restart; None when none is needed
    updates: int | None = None
    security: int = 0
    failed: list | None = None
    system: bool = False         # a new version of the NAS's own system

    def messages(self, dismissed=()):
        def count(n, what):
            return f"{n} {what}{'' if n == 1 else 's'}"
        out = []
        if self.restart is not None:
            out.append(Message(["restart " + " ".join(self.restart)], "Restart needed"))
        if self.security > 0:
            out.append(Message([f"security {self.security}"], count(self.security, "security update")))
        # Each has a key of its own, so that one more failure does not bring back the others.
        failed = [k for k in (f"failed {f.key}" for f in self.failed or []) if k not in dismissed]
        if failed:
            out.append(Message(failed, count(len(failed), "failed service")))
        if self.system:
            out.append(Message(["dsm"], "DSM update ready"))
        return [m for m in out if not set(m.keys) <= set(dismissed)]


@dataclass
class Sample:
    """One reading. CPU and network need two readings, so they are None in the first."""
    cpu: float | None = None
    cores: int = 0
    mem_total: float = 0.0
    mem_avail: float = 0.0
    swap_total: float = 0.0
    swap_free: float = 0.0
    load: str = ""
    uptime: float = 0.0
    rx: float | None = None
    tx: float | None = None
    temp: float | None = None
    gpus: list = field(default_factory=list)
    disks: list = field(default_factory=list)
    volume_io: list = field(default_factory=list)
    drive_io: list = field(default_factory=list)
    arrays: list = field(default_factory=list)
    containers: list = field(default_factory=list)
    programs: list = field(default_factory=list)
    gpu_programs: list = field(default_factory=list)
    drives: list = field(default_factory=list)
    upkeep: Upkeep | None = None

    @property
    def warnings(self):
        return ([f"{a.name}: {a.state}" for a in self.arrays if a.state] + [f"{d.name}: {d.trouble}" for d in self.drives if d.trouble]
                + [f"Container {c.name}: {c.trouble}" for c in self.containers if c.trouble])

    def messages(self, problems=(), dismissed=()):
        """Everything there is to say, without what was dismissed. `problems` are those the alerts found."""
        urgent = [Message([w], w, True) for w in self.warnings] + list(problems)
        return [m for m in urgent if not set(m.keys) <= set(dismissed)] + (self.upkeep.messages(dismissed) if self.upkeep else [])

    @property
    def io_total(self):
        known = [v.read + v.write for v in self.volume_io or self.drive_io if v.read is not None and v.write is not None]
        return sum(known) if known else None

    @property
    def busiest(self):
        return max((d.busy for d in self.volume_io + self.drive_io if d.busy is not None), default=None)

    @property
    def mem_fraction(self):
        return (self.mem_total - self.mem_avail) / self.mem_total if self.mem_total > 0 else 0.0


# The machine list

def parse_hosts(text):
    """The machines in hosts.json. Raises ValueError when the file is not usable."""
    entries = json.loads(text)
    if not isinstance(entries, list):
        raise ValueError("the file must hold a list of machines")
    hosts = []
    for i, e in enumerate(entries, 1):
        if not isinstance(e, dict) or not isinstance(e.get("name"), str):
            raise ValueError(f"machine {i} needs a \"name\"")
        ssh, snmp, local = e.get("ssh"), e.get("snmp"), e.get("local")
        if ssh is not None and not (isinstance(ssh, list) and all(isinstance(a, str) for a in ssh)):
            raise ValueError(f"\"ssh\" of {e['name']} must be a list of texts")
        if snmp is not None and not isinstance(snmp, str):
            raise ValueError(f"\"snmp\" of {e['name']} must be a text")
        if local is not None and not isinstance(local, bool):
            raise ValueError(f"\"local\" of {e['name']} must be true or false")
        hosts.append(HostConfig(e["name"], ssh, snmp, local))
    return hosts


def reordered(text, names):
    """The machine list file with its entries in the order of `names`. Entries that are not
    named keep their order at the end, and settings this version does not know are kept."""
    rest, done = _entries(text), []
    for n in names:
        i = next((i for i, e in enumerate(rest) if e.get("name") == n), None)
        if i is not None:
            done.append(rest.pop(i))
    return _text(done + rest)


def adding(text, config):
    return _text(_entries(text) + [{k: v for k, v in vars(config).items() if v is not None}])


def renaming(text, old, new):
    return _text([{**e, "name": new} if e.get("name") == old else e for e in _entries(text)])


def removing(text, name):
    return _text([e for e in _entries(text) if e.get("name") != name])


def _entries(text):
    entries = json.loads(text)
    if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
        raise ValueError("the file must hold a list of machines")
    return entries


def _text(entries):
    def dump(v):
        return json.dumps(v, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    lines = []
    for e in entries:
        keys = sorted(e, key=lambda k: "" if k == "name" else k)
        lines.append("  { " + ", ".join(f"{dump(k)}: {dump(e[k])}" for k in keys) + " }")
    return "[\n" + ",\n".join(lines) + "\n]\n"


# The collector's output

def _clamp(v):
    return min(1.0, max(0.0, v))


def natural(s):
    """Sort key that puts sata2 before sata10."""
    return [(0, int(p), "") if p.isdigit() else (1, 0, p.casefold()) for p in re.split(r"(\d+)", s) if p]


class Parser:
    """Turns the collector's output lines into samples."""

    def __init__(self):
        self.cur = Sample()
        self.cpu_now = self.cpu_prev = None    # busy, total
        self.net_now, self.net_prev = (0.0, 0.0), None
        self.disks, self.new_disks = [], []
        self.io_now, self.io_prev = {}, {}     # drive: bytes read, bytes written, busy milliseconds
        # Listed less often than the rest, so the last list is kept.
        self.containers, self.new_containers = [], None
        self.programs, self.new_programs, self.gpu_programs, self.new_gpu_programs = [], [], [], []
        self.use = {}                          # container: uptime, CPU time, memory, share of the CPU
        self.upkeep = self.new_upkeep = None

    def feed(self, line):
        """Returns a Sample when `line` completes one, otherwise None."""
        f = line.split()

        def num(i):
            try:
                return float(f[i])
            except (IndexError, ValueError):
                return 0.0
        cur = self.cur
        match f[0] if f else "":
            case "@begin":
                self.cur, self.net_now, self.new_disks, self.cpu_now = Sample(), (0.0, 0.0), [], None
                self.io_now, self.new_containers, self.new_programs, self.new_gpu_programs = {}, None, [], []
                self.new_upkeep = None
            case "cpu":
                # user nice system idle iowait irq softirq steal; guest time is already in user.
                v = [num(i) for i in range(1, 9)]
                self.cpu_now = (sum(v) - v[3] - v[4], sum(v))
            case "cpupct":
                cur.cpu = _clamp(num(1) / 100)
            case "cores":
                cur.cores = int(num(1))
            case "mem":
                name = {"MemTotal:": "mem_total", "MemAvailable:": "mem_avail",
                        "SwapTotal:": "swap_total", "SwapFree:": "swap_free"}.get(f[1] if len(f) > 1 else "")
                if name:
                    setattr(cur, name, num(2) * 1024)
            case "load":
                cur.load = "  ".join(f[1:4])
            case "uptime":
                cur.uptime = num(1)
            case "net":
                self.net_now = (self.net_now[0] + num(1), self.net_now[1] + num(2))
            case "temp" if num(1) > 0:
                cur.temp = max(cur.temp or 0, num(1) / 1000)
            case "gpu" if len(f) >= 5:
                cur.gpus.append(GPU(num(1) / 100, num(2) * 1048576, num(3) * 1048576, num(4)))
            case "disk" if len(f) >= 5:
                self.new_disks.append(Disk(" ".join(f[4:]), num(1) * 1024, num(2) * 1024, num(3) * 1024))
            case "io" if len(f) >= 5:
                self.io_now[f[1]] = (num(2), num(3), num(4))
            case "array" if len(f) >= 3:
                cur.arrays.append(DiskArray(f[1], None if f[2] == "ok" else f[2], f[2] != "ok"))
            case "proc" if len(f) >= 5:
                self.new_programs.append(Program(" ".join(f[4:]), num(1) / 100 / max(1, cur.cores), num(2) * 1024, int(num(3))))
            case "gproc" if len(f) >= 3:
                name, memory = " ".join(f[2:]), num(1) * 1048576
                same = next((p for p in self.new_gpu_programs if p.name == name), None)
                if same:
                    same.memory, same.count = same.memory + memory, same.count + 1
                else:
                    self.new_gpu_programs.append(Program(name, None, memory))
            case "containers":
                self.new_containers = []
            case "container" if self.new_containers is not None:
                p = line.rstrip("\r\n").removeprefix("container ").split("|", 2)
                if len(p) == 3:
                    self.new_containers.append(Container(p[2], p[0], p[1]))
            case "cuse" if len(f) >= 5:
                # CPU time in millionths of a second; a container that restarted counts from zero again.
                old = self.use.get(f[4], (num(1), 0.0))
                passed, time = num(1) - old[0], num(2) - old[1]
                share = min(1.0, time / 1e6 / passed / max(1, cur.cores)) if passed > 0 and time >= 0 else None
                self.use[f[4]] = num(1), num(2), max(0.0, num(3)), share
            case "upkeep":
                self.new_upkeep = Upkeep()
            case "restart" if self.new_upkeep:
                self.new_upkeep.restart = f[1:]
            case "updates" if self.new_upkeep:
                self.new_upkeep.updates, self.new_upkeep.security = int(num(1)), int(num(2))
            case "services" if self.new_upkeep:
                self.new_upkeep.failed = []
            case "failed" if self.new_upkeep and len(f) >= 3:
                self.new_upkeep.failed = (self.new_upkeep.failed or []) + [FailedService(f[2], f[3] if len(f) > 3 else None, num(1) if num(1) > 0 else None)]
            case "@end":
                now, prev = self.cpu_now, self.cpu_prev
                if now and prev and now[1] > prev[1]:
                    cur.cpu = _clamp((now[0] - prev[0]) / (now[1] - prev[1]))
                self.cpu_prev = now
                p = self.net_prev
                if p and cur.uptime > p[2]:
                    cur.rx = max(0.0, self.net_now[0] - p[0]) / (cur.uptime - p[2])
                    cur.tx = max(0.0, self.net_now[1] - p[1]) / (cur.uptime - p[2])
                    cur.drive_io = [self._drive(name, cur.uptime - p[2]) for name in sorted(self.io_now, key=natural)]
                self.net_prev, self.io_prev = (*self.net_now, cur.uptime), self.io_now
                if self.new_disks:
                    self.disks = self.new_disks
                # None when they were not listed this time, or could not be.
                if self.new_containers is not None:
                    self.containers = self.new_containers
                if self.new_programs:
                    self.programs, self.gpu_programs = self.new_programs, self.new_gpu_programs
                if self.new_upkeep:
                    # Services that could not be listed this time stay as they were.
                    if self.new_upkeep.failed is None and self.upkeep:
                        self.new_upkeep.failed = self.upkeep.failed
                    self.upkeep = self.new_upkeep
                cur.upkeep = self.upkeep
                self.containers = [self._used(c, cur.uptime) for c in self.containers]
                cur.disks, cur.containers, cur.programs, cur.gpu_programs = self.disks, self.containers, self.programs, self.gpu_programs
                return cur
        return None

    def _used(self, c, uptime):
        u = self.use.get(c.name)
        # A reading that has stopped coming is not shown as if it were live.
        live = u and c.state == "running" and uptime - u[0] < 20
        return replace(c, cpu=u[3] if live else None, memory=u[2] if live else None)

    def _drive(self, name, seconds):
        old = self.io_prev.get(name)
        if old is None:
            return DiskIO(name)
        read, write, busy = (max(0.0, n - o) / seconds for n, o in zip(self.io_now[name], old))
        return DiskIO(name, read, write, min(1.0, busy / 1000))
