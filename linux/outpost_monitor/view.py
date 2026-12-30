# SPDX-License-Identifier: GPL-3.0-or-later
"""What the panel and the top bar show, as plain data. Mirrors HostCard in App.swift and MenuBar.swift."""
import math
import re

from .monitor import CONNECTING, LIVE, NEEDS_SETUP, OFFLINE

GRAPHS = {  # key: title, short name, color
    "cpu": ("CPU", "CPU", "#3584e4"), "memory": ("Memory", "MEM", "#33d17a"), "gpu": ("GPU", "GPU", "#b45bd9"),
    "disk": ("Disk activity", "I/O", "#ff7800"), "space": ("Disk space", "DSK", "#2bb5b8")}
# Parts of a card: title, short name. Warnings, such as a degraded RAID, always show.
PARTS = {**{k: g[:2] for k, g in GRAPHS.items()}, "network": ("Network and load", "NET")}
STYLES = {"bars": ("Bars", 5), "lines": ("Lines", 25), "numbers": ("Numbers", 27)}  # title, width of each graph
PLACES = {"beside": "Beside graphs", "under": "Under graphs"}
CLICKS = {"window": "Opens its window", "expand": "Expands its card"}
COLORS = {"mono": "None", "graph": "By graph", "load": "By level"}
LEVELS = {"normal": "#33d17a", "high": "#ff7800", "critical": "#ed333b"}


def bytes_text(v):
    if v is None:
        return "–"
    units, i = ["B", "KB", "MB", "GB", "TB"], 0
    while v >= 1000 and i < len(units) - 1:
        v /= 1024
        i += 1
    return f"{v:.1f} {units[i]}" if v < 10 and i > 0 else f"{v:.0f} {units[i]}"


def percent(v):
    return "–" if v is None else f"{math.floor(v * 100 + 0.5)}%"


def duration(seconds):
    m = int(seconds) // 60
    return f"{m // 1440}d {m % 1440 // 60}h" if m >= 1440 else f"{m // 60}h {m % 60}m"


def level(v):
    return "critical" if v >= 0.9 else "high" if v >= 0.75 else "normal"


def usual_color(slot):
    """`slot` is a graph or a level."""
    return LEVELS[slot] if slot in LEVELS else GRAPHS[slot][2]


def color(slot, settings):
    """The color chosen in Settings for the top bar, or the usual one."""
    own = settings["menuBarColors"].get(slot)
    return own if isinstance(own, str) and re.fullmatch("#[0-9A-Fa-f]{6}", own) else usual_color(slot)


def columns(count, settings):
    """How many columns of machines the panel has. Automatic is two from four machines up, so it fits a laptop screen."""
    return max(1, min(count, settings["panelColumns"] or (2 if count > 3 else 1)))


def summary(host):
    """The first line of a machine's window."""
    s = host.sample
    if host.status != LIVE or not s:
        return {CONNECTING: "Connecting…", LIVE: "Connected", NEEDS_SETUP: "Needs its SNMP login",
                OFFLINE: f"Offline: {host.message}"}.get(host.status, host.message)
    parts = [f"{s.cores} cores", f"CPU {percent(s.cpu)}", f"memory {bytes_text(s.mem_total - s.mem_avail)} of {bytes_text(s.mem_total)}",
             None if s.temp is None else f"{int(s.temp)}°C", f"up {duration(s.uptime)}"]
    return " · ".join(p for p in parts if p)


def programs(s, order):
    """The biggest users of "cpu", "memory" or "gpu", biggest first. Those that use none are left out."""
    if order == "gpu":
        return sorted(s.gpu_programs, key=lambda p: -p.memory)
    if order == "cpu":
        return sorted((p for p in s.programs if (p.cpu or 0) >= 0.0005), key=lambda p: -p.cpu)
    return sorted((p for p in s.programs if p.memory > 0), key=lambda p: -p.memory)


def containers(s):
    """(rank, container): 0 in trouble, 1 running, 2 not running. Trouble first."""
    ranked = ((0 if c.trouble else 1 if c.state == "running" else 2, c) for c in s.containers)
    return sorted(ranked, key=lambda r: (r[0], r[1].name))


def _details(s):
    """The short version of the machine's window, for an expanded card."""
    def top(order, text):
        return [(p.name if p.count == 1 else f"{p.name} ×{p.count}", text(p)) for p in programs(s, order)[:5]]
    out = [("line", "")]
    if s.programs:
        out.append(("lists", ("Most CPU", "Most memory"), [top("cpu", lambda p: f"{p.cpu * 100:.1f}%"), top("memory", lambda p: bytes_text(p.memory))]))
        if s.gpu_programs:
            out.append(("lists", ("GPU memory",), [top("gpu", lambda p: bytes_text(p.memory))]))
    running = sum(c.state == "running" for c in s.containers)
    out.append(("more", "", f"Containers: {running} running, {len(s.containers) - running} not" if s.containers else ""))
    return out


def rows(host, settings, expanded=False):
    """The lines of a live machine's card. The first two entries of each identify it, the rest changes:
    ("warning", text) ("spark", name, values, top) ("meter", name, value, detail, warns)
    ("header", name, detail) ("drives", names, [(busy, tooltip)]) ("footer", "", left, right)
    and in an expanded card ("line", "") ("lists", titles, [[(name, value)]]) ("more", "", text)"""
    s = host.sample

    def shows(part):
        return settings.shows_part(part, host.config.name)
    out = [("warning", w) for w in s.warnings]
    if shows("cpu"):
        temp = "" if s.temp is None else f" · {int(s.temp)}°C"
        out.append(("spark", "CPU", host.cpu_history, 1.0))
        out.append(("meter", "CPU", s.cpu, f"{s.cores} cores{temp}", True))
    if shows("memory"):
        out.append(("meter", "Memory", s.mem_fraction,
                    f"{bytes_text(s.mem_total - s.mem_avail)} / {bytes_text(s.mem_total)}", True))
    for g in s.gpus if shows("gpu") else []:
        out.append(("meter", "GPU", g.util, f"{int(g.temp)}°C", False))
        out.append(("meter", "GPU mem", g.mem_used / g.mem_total if g.mem_total > 0 else 0.0,
                    f"{bytes_text(g.mem_used)} / {bytes_text(g.mem_total)}", True))
    for d in s.disks if shows("space") else []:
        out.append(("meter", d.mount, d.fraction, f"{bytes_text(d.avail)} free", True))
    if shows("disk") and (s.volume_io or s.drive_io):
        peak = max(host.io_history, default=0)
        out.append(("header", "Disk I/O", f"peak {bytes_text(peak)}/s"))
        out.append(("spark", "Disk I/O", host.io_history, max(1048576, peak)))
        # Without volumes, as on Linux, a few drives fit with their speeds.
        few = not s.volume_io and len(s.drive_io) <= 3
        for v in s.drive_io if few else s.volume_io:
            out.append(("meter", v.name, v.busy, f"R {bytes_text(v.read)}  W {bytes_text(v.write)}", True))
        if s.drive_io and not few:
            out.append(("drives", tuple(d.name for d in s.drive_io), [
                (d.busy, f"{d.name}: read {bytes_text(d.read)}/s, write {bytes_text(d.write)}/s") for d in s.drive_io]))
    if shows("network"):
        out.append(("footer", "", f"↓ {bytes_text(s.rx)}/s   ↑ {bytes_text(s.tx)}/s", f"load {s.load}"))
    return out + (_details(s) if expanded else [])


def graph_value(graph, s):
    """None when the machine has no such reading, for example no GPU."""
    match graph:
        case "cpu":
            return s.cpu or 0.0
        case "memory":
            return s.mem_fraction
        case "gpu":
            return max((g.util for g in s.gpus), default=None)
        case "disk":
            return s.busiest
        case "space":
            return max((d.fraction for d in s.disks), default=None)


def available(part, s):
    return part == "network" or graph_value(part, s) is not None


def _clamp(v):
    return min(1.0, max(0.0, v))


def cells(hosts, settings):
    """The top bar: each shown machine as (name, live, [(graph, value, past values)])."""
    out = []
    for h in hosts:
        if h.config.name in settings["menuBarHidden"]:
            continue
        live, bars = h.status == LIVE, []
        for g in GRAPHS:
            if not settings.shows_graph(g, h.config.name):
                continue
            # Offline machines keep the bars they had, so the icon does not change width.
            if h.sample is None:
                if g in ("cpu", "memory"):
                    bars.append((g, 0.0, []))
                continue
            v = graph_value(g, h.sample)
            if v is None:
                continue
            past = []
            if settings["menuBarStyle"] == "lines" and live:
                past = [_clamp(p) for p in (graph_value(g, s) for s in h.recent) if p is not None]
            bars.append((g, _clamp(v), past))
        out.append((settings.label(h.config.name), live, bars))
    return out


def points(values, top, slots, width, height, inset=1.0):
    """A line graph's points, newest at the right edge, for `slots` readings across `width`."""
    step = width / (slots - 1)
    return [(width - step * (len(values) - 1 - i), inset + (height - 2 * inset) * (1 - min(1.0, v / top)))
            for i, v in enumerate(values)]


