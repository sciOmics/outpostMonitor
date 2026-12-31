# SPDX-License-Identifier: GPL-3.0-or-later
"""What the panel and the top bar show, as plain data. Mirrors HostCard in App.swift and MenuBar.swift."""
import math
import re

from .model import drive_summary, drive_temps
from .monitor import CONNECTING, DENIED, LIVE, NEEDS_SETUP, OFFLINE
from .problems import LIMITS

GRAPHS = {  # key: title, short name, color
    "cpu": ("CPU", "CPU", "#3584e4"), "memory": ("Memory", "MEM", "#33d17a"), "gpu": ("GPU", "GPU", "#b45bd9"),
    "vram": ("GPU memory", "VRAM", "#ff6fb5"), "temperature": ("Temperature", "TEMP", "#ed333b"),
    "disk": ("Disk activity", "I/O", "#ff7800"), "space": ("Disk space", "DSK", "#2bb5b8")}
# Parts of a card: title, short name. Urgent messages, such as a degraded RAID, always show.
PARTS = {**{k: GRAPHS[k][:2] for k in ("cpu", "memory", "gpu", "disk", "space")}, "network": ("Network and load", "NET"), "upkeep": ("Health and upkeep", "HLT")}
STYLES = {"bars": ("Bars", 5), "lines": ("Lines", 25), "numbers": ("Numbers", 27)}  # title, width of each graph
PLACES = {"beside": "Beside graphs", "under": "Under graphs"}
NAME_HEAT = {"off": "Off", "always": "Always", "warm": "Only when high"}  # names colored by a reading
CLICKS = {"window": "Opens its window", "expand": "Expands its card"}
COLORS = {"mono": "None", "graph": "By graph", "load": "By level"}
HEAT = {"success": ("#1b7a38", "#33d17a"), "warning": ("#b25000", "#ff9f0a"), "error": ("#c9201a", "#ff6961")}  # on light, on dark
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


def heat(key, t, host, settings):
    """A temperature and the style for it, by how close it is to this machine's limit. See Limit.heat."""
    limit = next(x for x in LIMITS if x.key == key)
    return f"{int(t)}°C", limit.heat(t, settings.limit(limit, host.config.name))


def _limits(host, settings):
    return lambda limit: settings.limit(limit, host.config.name)


def hottest_part(s, limits=lambda limit: limit.usual):
    """(degrees, share, style) of the part closest to its own limit; a share of 1 is at the limit. None without temperatures."""
    parts = [(t, t / (limits(x) or x.usual), x.heat(t, limits(x))) for x in LIMITS if x.unit == "°C" for _, t in x.values(s)]
    return max(parts, key=lambda p: p[1], default=None)


def name_heat(host, settings):
    """The style of a machine's name in the top bar, or None: by how high the chosen reading is. See Graph.heat."""
    choice, metric = settings["menuBarNameHeat"], settings["menuBarNameMetric"]
    if choice not in ("always", "warm") or host.status != LIVE or not host.sample:
        return None
    if metric in GRAPHS and metric != "temperature":
        v = graph_value(metric, host.sample)
        style = None if v is None else {"normal": "success", "high": "warning", "critical": "error"}[level(v)]
    else:
        part = hottest_part(host.sample, _limits(host, settings))
        style = part and part[2]
    return None if style == "success" and choice == "warm" else style


def plain(text):
    """Text is a string, or a list of strings and (string, style)."""
    return text if isinstance(text, str) else "".join(t if isinstance(t, str) else t[0] for t in text)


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


def card_columns(collapsed, count):
    """The column for each card: the emptiest one, the leftmost if several are. Only collapsed cards count
    as small, so that cards do not change columns when their contents do."""
    filled, out = [0] * max(1, count), []
    for c in collapsed:
        out.append(filled.index(min(filled)))
        filled[out[-1]] += 1 if c else 7
    return out


def messages(host, settings):
    """What a card says about a live machine."""
    return [m for m in host.messages(settings.dismissed(host.config.name)) if m.urgent or settings.shows_part("upkeep", host.config.name)]


def trouble(host, settings):
    """What a collapsed machine still says when something is wrong, or ""."""
    if host.status == LIVE:
        return next((m.text for m in messages(host, settings) if m.urgent), "")
    return {OFFLINE: "Offline", DENIED: "Can't connect", NEEDS_SETUP: "Needs its login"}.get(host.status, "")


def summary(host, settings):
    """The first line of a machine's window, as text for `plain`."""
    s = host.sample
    if host.status != LIVE or not s:
        return {CONNECTING: "Connecting…", LIVE: "Connected", NEEDS_SETUP: "Needs its SNMP login",
                OFFLINE: f"Offline: {host.message}"}.get(host.status, host.message)
    start = [f"{s.cores} cores", f"CPU {percent(s.cpu)}", f"memory {bytes_text(s.mem_total - s.mem_avail)} of {bytes_text(s.mem_total)}"]
    return [" · ".join(start), *([] if s.temp is None else [" · ", heat("cpuTemp", s.temp, host, settings)]), f" · up {duration(s.uptime)}"]


def programs(s, order):
    """The biggest users of "cpu", "memory" or "gpu", biggest first. Those that use none are left out."""
    if order == "gpu":
        return sorted(s.gpu_programs, key=lambda p: -p.memory)
    if order == "cpu":
        return sorted((p for p in s.programs if (p.cpu or 0) >= 0.0005), key=lambda p: -p.cpu)
    return sorted((p for p in s.programs if p.memory > 0), key=lambda p: -p.memory)


def containers(s, order="state"):
    """(rank, container): 0 in trouble, 1 running, 2 not running. By "state", trouble comes first; otherwise the biggest user of "cpu" or "memory"."""
    ranked = ((0 if c.trouble else 1 if c.state == "running" else 2, c) for c in s.containers)

    def key(r):
        v = None if order == "state" else getattr(r[1], order)
        return (r[0] if order == "state" else 1 if v is None else -v), r[1].name
    return sorted(ranked, key=key)


def health(host, settings):
    """The Health tab: (title, lines, note, table). A line is (is it well? or None, text, since when or None);
    a table has a row of titles first, and marks its cells as "error", "warning", "success" or ""."""
    s, out = host.sample, []
    u = s.upkeep
    if u and host.config.snmp is not None:
        out.append(("DSM", [(not u.system, "An update is ready. Install it in DSM: Control Panel → Update & Restore." if u.system
                             else "Up to date, or DSM has not checked.", None)], "", []))
    elif u:
        packages = f", for {', '.join(u.restart)}" if u.restart else ""
        out.append(("Restart", [(u.restart is None, "Not needed" if u.restart is None else "Needed" + packages, None)], "", []))
        out.append(("Updates", [(None, "This machine does not say. Only Ubuntu does.", None) if u.updates is None else
                                (u.security == 0, f"{u.updates} waiting, {u.security} of them for security" if u.updates else "None waiting", None)], "", []))
        if u.failed is not None:
            failed = [(False, f"{f.name} ({f.program})" if f.program else f.name, f.since) for f in sorted(u.failed, key=lambda f: -(f.since or 0))]
            note = "The machine keeps these until it restarts, or until you run systemctl reset-failed there. For your own jobs, add --user."
            out.append(("Failed services and jobs", failed or [(True, "None", None)], note if failed else "", []))
    if s.drives:
        life = any(d.life is not None for d in s.drives)
        table = [[(t, "") for t in ["Drive", "Health", "Temperature", "Bad sectors"] + ["Life left"] * life]]
        for d in s.drives:
            table.append([(f"{d.name}  {d.model}".strip(), ""), (d.trouble or "Healthy", "error" if d.trouble else ""),
                          ("–", "") if d.temp is None else heat("driveTemp", d.temp, host, settings),
                          ("–" if d.bad_sectors is None else str(d.bad_sectors), "warning" if d.bad_sectors else "")]
                         + [("–" if d.life is None else f"{d.life}%", "")] * life)
        out.append(("Drives", [], "", table))
    if s.arrays:
        out.append(("RAID", [(not a.fault, f"{a.name}: {a.state or 'healthy'}", None) for a in s.arrays], "", []))
    return out


def _details(host, settings, said, upkeep):
    """The short version of the machine's window, for an expanded card."""
    s = host.sample

    def top(order, text):
        return [(p.name if p.count == 1 else f"{p.name} ×{p.count}", text(p)) for p in programs(s, order)[:5]]
    out = [("line", "")] + [("message", (m.text, m.urgent, tuple(m.keys))) for m in said]
    if upkeep and s.drives:
        temps = [heat("driveTemp", t, host, settings) for t in drive_temps(s.drives)]
        out.append(("note", "", [drive_summary(s.drives), *[x for t, before in zip(temps, (" · ", " to ")) for x in (before, t)]]))
    if s.programs:
        out.append(("lists", ("Most CPU", "Most memory"), [top("cpu", lambda p: f"{p.cpu * 100:.1f}%"), top("memory", lambda p: bytes_text(p.memory))]))
        if s.gpu_programs:
            out.append(("lists", ("GPU memory",), [top("gpu", lambda p: bytes_text(p.memory))]))
    running = sum(c.state == "running" for c in s.containers)
    out.append(("more", "", f"Containers: {running} running, {len(s.containers) - running} not" if s.containers else ""))
    return out


def rows(host, settings, expanded=False):
    """The lines of a live machine's card. The first two entries of each identify it, the rest changes:
    ("spark", name, values, top) ("meter", name, value, detail, warns)
    ("header", name, detail) ("drives", names, [(busy, tooltip)]) ("footer", "", left, right)
    and in an expanded card ("line", "") ("message", (text, urgent, keys)) ("note", "", text) ("lists", titles, [[(name, value)]]) ("more", "", text)
    A detail or a note can be text for `plain`."""
    s = host.sample

    def shows(part):
        return settings.shows_part(part, host.config.name)
    out = []
    if shows("cpu"):
        temp = [] if s.temp is None else [" · ", heat("cpuTemp", s.temp, host, settings)]
        out.append(("spark", "CPU", host.cpu_history, 1.0))
        out.append(("meter", "CPU", s.cpu, [f"{s.cores} cores", *temp], True))
    if shows("memory"):
        out.append(("meter", "Memory", s.mem_fraction,
                    f"{bytes_text(s.mem_total - s.mem_avail)} / {bytes_text(s.mem_total)}", True))
    for g in s.gpus if shows("gpu") else []:
        out.append(("meter", "GPU", g.util, [heat("gpuTemp", g.temp, host, settings)], False))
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
    return out + (_details(host, settings, messages(host, settings), shows("upkeep")) if expanded else [])


def graph_value(graph, s, limits=lambda limit: limit.usual):
    """None when the machine has no such reading, for example no GPU. A temperature is full at the limit of the part it is from."""
    match graph:
        case "cpu":
            return s.cpu or 0.0
        case "memory":
            return s.mem_fraction
        case "gpu":
            return max((g.util for g in s.gpus), default=None)
        case "vram":
            return max((g.mem_used / g.mem_total for g in s.gpus if g.mem_total > 0), default=None)
        case "temperature":
            part = hottest_part(s, limits)
            return part and part[1]
        case "disk":
            return s.busiest
        case "space":
            return max((d.fraction for d in s.disks), default=None)


def available(part, s):
    if part == "upkeep":
        return s.upkeep is not None or bool(s.drives)
    return part == "network" or graph_value(part, s) is not None


def _clamp(v):
    return min(1.0, max(0.0, v))


def shown_range(count, most, first):
    """Which machines fit when the top bar shows at most `most` of them, 0 for all. Scrolling changes `first`."""
    if most <= 0 or count <= most:
        return range(count)
    start = min(max(0, first), count - most)
    return range(start, start + most)


def in_top_bar(hosts, settings):
    return [h for h in hosts if h.config.name not in settings["menuBarHidden"]]


def _hidden_style(host, settings):
    """For a machine that does not fit: "error" for something wrong, "warning" for something to do, like the marks in the panel."""
    if host.status in (OFFLINE, DENIED):
        return None if host.status == OFFLINE and host.config.name in settings["offlineAlertsMuted"] else "error"
    said = messages(host, settings) if host.status == LIVE else []
    return "error" if any(m.urgent for m in said) else "warning" if said else None


def cells(hosts, settings, first=0):
    """The top bar: each shown machine as (name, live, [(graph, value, past values, text, level)], style of the name).
    When not all fit, the last one is the number of the others, in the color of the worst of them."""
    hosts = in_top_bar(hosts, settings)
    fit = shown_range(len(hosts), settings["menuBarMost"], first)
    rest = [h for i, h in enumerate(hosts) if i not in fit]
    out = []
    for h in hosts[fit.start:fit.stop]:
        live, bars, limits = h.status == LIVE, [], _limits(h, settings)
        for g in GRAPHS:
            if not settings.shows_graph(g, h.config.name):
                continue
            # Offline machines keep the bars they had, so the icon does not change width.
            if h.sample is None:
                if g in ("cpu", "memory"):
                    bars.append((g, 0.0, [], "", "normal"))
                continue
            v = graph_value(g, h.sample, limits)
            if v is None:
                continue
            past = []
            if settings["menuBarStyle"] == "lines" and live:
                past = [_clamp(p) for p in (graph_value(g, s, limits) for s in h.recent) if p is not None]
            text, grade = percent(_clamp(v)), level(v)
            if g == "temperature":
                degrees, _, style = hottest_part(h.sample, limits)
                text, grade = f"{int(degrees)}°", {"success": "normal", "warning": "high", "error": "critical"}[style]
            bars.append((g, _clamp(v), past, text, grade))
        out.append((settings.label(h.config.name), live, bars, name_heat(h, settings)))
    if rest:
        styles = [x for h in rest for x in (name_heat(h, settings), _hidden_style(h, settings))]
        out.append((f"+{len(rest)}", True, [], next((x for x in ("error", "warning") if x in styles), None)))
    return out


def points(values, top, slots, width, height, inset=1.0):
    """A line graph's points, newest at the right edge, for `slots` readings across `width`."""
    step = width / (slots - 1)
    return [(width - step * (len(values) - 1 - i), inset + (height - 2 * inset) * (1 - min(1.0, v / top)))
            for i, v in enumerate(values)]


