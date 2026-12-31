# SPDX-License-Identifier: GPL-3.0-or-later
"""Saved readings and events. Mirrors History.swift.

One line for each machine and minute, as plain CSV files that stay on this computer:
<root>/<machine>/2026-12-29.csv, with days and times in UTC, and <root>/events.csv."""
import calendar
import csv
import io
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timedelta

from .problems import LIMITS

DAY = 86400
# The periods to choose from: title and seconds.
CHOICES = {"hour": ("1 h", 3600), "six_hours": ("6 h", 6 * 3600), "day": ("24 h", DAY), "week": ("7 days", 7 * DAY), "month": ("30 days", 30 * DAY),
           "custom": ("Custom", None)}


@dataclass(frozen=True)
class Metric:
    """A reading that is saved every minute. `key` is its column in the files; percent is 0-100."""
    key: str
    title: str
    unit: str
    value: object

    def levels(self, limits):
        """Where the graph turns orange and red, or None for speeds. Temperatures go by the machine's own limits."""
        for limit in LIMITS:
            if limit.key == {"cpu_temp": "cpuTemp", "gpu_temp": "gpuTemp"}.get(self.key):
                top = limits(limit) or limit.usual
                return top * 0.8, top
        return (75, 90) if self.unit == "%" else None


def _percent(v):
    return None if v is None else v * 100


def _io(s, what):
    known = [v for d in s.volume_io or s.drive_io if (v := getattr(d, what)) is not None]
    return sum(known) if known else None


METRICS = [
    Metric("cpu", "CPU", "%", lambda s: _percent(s.cpu)),
    Metric("memory", "Memory", "%", lambda s: s.mem_fraction * 100 if s.mem_total > 0 else None),
    Metric("gpu", "GPU", "%", lambda s: _percent(max((g.util for g in s.gpus), default=None))),
    Metric("cpu_temp", "CPU temperature", "°C", lambda s: s.temp),
    Metric("gpu_temp", "GPU temperature", "°C", lambda s: max((g.temp for g in s.gpus), default=None)),
    Metric("disk_busy", "Busiest disk", "%", lambda s: _percent(s.busiest)),
    Metric("disk_read", "Disk read", "B/s", lambda s: _io(s, "read")),
    Metric("disk_write", "Disk write", "B/s", lambda s: _io(s, "write")),
    Metric("net_in", "Network in", "B/s", lambda s: s.rx),
    Metric("net_out", "Network out", "B/s", lambda s: s.tx),
    Metric("gpu_memory", "GPU memory", "%", lambda s: _percent(max((g.mem_used / g.mem_total for g in s.gpus if g.mem_total > 0), default=None)))]
# The order of the graphs. In the files, new columns come last, so lines still fit a file that another version started.
SHOWN = METRICS[:3] + METRICS[-1:] + METRICS[3:-1]
DAY_FILE = re.compile(r"\d{4}-\d\d-\d\d\.csv")
HEADER = "time," + ",".join(m.key for m in METRICS) + "\n"


class Period:
    """The time that the graphs show."""

    def __init__(self):
        self.choice, self.seconds = "day", DAY
        self.end = None  # up to now, and moving along with it

    def range(self, now):
        end = now if self.end is None else self.end
        return end - self.seconds, end

    def choose(self, choice, now):
        """A length starts at the latest readings. Custom starts with what is shown."""
        if CHOICES[choice][1]:
            self.seconds, self.end = CHOICES[choice][1], None
        elif self.choice != "custom":
            self.end = self.range(now)[1] // 60 * 60
        self.choice = choice

    def earlier(self, now):
        self.end = self.range(now)[1] - self.seconds

    def later(self, now):
        if self.end is not None:
            self.end += self.seconds
            if self.end >= now:
                self.latest(now)

    def latest(self, now):
        self.end = now if self.choice == "custom" else None

    def is_latest(self, now):
        return self.end is None or self.end > now - 60

    # Moving one end past the other keeps the length, as calendars do.

    def set_start(self, t, now):
        end, start = self.range(now)[1], min(t, now - 60)
        self.end = end if start <= end - 60 else min(now, start + self.seconds)
        self.seconds = self.end - start

    def set_end(self, t, now):
        start, end = self.range(now)[0], min(t, now)
        if end >= start + 60:
            self.seconds = end - start
        self.end = end

    @property
    def bucket(self):
        """Seconds for each point, for at most 300 points."""
        return next((b for b in (60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 28800) if self.seconds / b <= 300), DAY)


@dataclass
class Reading:
    time: float
    values: list


@dataclass
class Point:
    time: float
    mean: float
    peak: float
    part: int


@dataclass
class LogEvent:
    time: float
    machine: str
    text: str


def utc(t):
    """"2026-12-29T19:40:00Z" """
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))


def parse_time(s):
    try:
        return float(calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ")))
    except ValueError:
        return None


def _numbers(values):
    return ",".join("" if v is None else f"{v:.1f}" for v in values)


def _line(cells):
    out = io.StringIO()
    csv.writer(out, lineterminator="\n").writerow([re.sub(r"[\r\n]+", " ", c) for c in cells])
    return out.getvalue()


def _replace(path, text):
    with open(path + ".new", "w", encoding="utf-8", newline="") as f:
        f.write(text)
    os.replace(path + ".new", path)


def merged(*texts):
    """Files of the same day as one, in order of time. Columns are matched by name."""
    rows = {}
    for text in texts:
        lines = text.splitlines()
        names = lines[0].split(",") if lines else []
        columns = [names.index(m.key) if m.key in names else None for m in METRICS]
        for line in lines[1:]:
            c = line.split(",")
            if parse_time(c[0]) is not None:
                rows[c[0]] = ",".join([c[0]] + [c[i] if i is not None and i < len(c) else "" for i in columns]) + "\n"
    return HEADER + "".join(rows[t] for t in sorted(rows))


def _move_folder(old, new):
    # Where capitals do not matter, two names can be the same folder.
    if not os.path.exists(new) or os.path.samefile(old, new):
        os.rename(old, new)
        return
    for name in os.listdir(old):
        a, b = os.path.join(old, name), os.path.join(new, name)
        if not os.path.exists(b):
            os.rename(a, b)
        elif DAY_FILE.fullmatch(name):
            texts = []
            for path in a, b:
                with open(path, encoding="utf-8", errors="replace") as f:
                    texts.append(f.read())
            _replace(b, merged(*texts))
            os.unlink(a)
    if not os.listdir(old):
        os.rmdir(old)


class HistoryStore:
    def __init__(self, root):
        self.root, self.minutes = root, {}  # machine -> minute, sums, counts
        self.checked = set()  # files whose columns are this version's
        # All files are read and written by one thread, in order.
        self.work = ThreadPoolExecutor(1, "history")

    def folder(self, machine):
        safe = re.sub(r"[/:\0]", "-", machine) or "-"
        return os.path.join(self.root, "_" + safe if safe.startswith(".") else safe)

    def add(self, machine, s, now=None):
        """Adds a reading to its minute. The minute is written once the next one starts."""
        index = int((time.time() if now is None else now) // 60)
        m = self.minutes.get(machine)
        if m and m[0] != index:
            self._write(machine, m)
            m = None
        if not m:
            m = self.minutes[machine] = index, [0.0] * len(METRICS), [0] * len(METRICS)
        for i, metric in enumerate(METRICS):
            v = metric.value(s)
            if v is not None:
                m[1][i] += v
                m[2][i] += 1

    def _write(self, machine, minute):
        stamp = utc(minute[0] * 60)
        means = [total / n if n else None for total, n in zip(minute[1], minute[2])]
        self._append(os.path.join(self.folder(machine), stamp[:10] + ".csv"), f"{stamp},{_numbers(means)}\n", HEADER)

    def log(self, machine, text, now=None):
        self._append(os.path.join(self.root, "events.csv"), _line([utc(time.time() if now is None else now), machine, text]), "time,machine,event\n")

    def _append(self, path, line, header):
        def write():
            try:
                os.makedirs(os.path.dirname(path), exist_ok=True)
                if header == HEADER and path not in self.checked:
                    self._update_columns(path)
                    self.checked.add(path)
                with open(path, "a", encoding="utf-8") as f:
                    f.write(line if f.tell() else header + line)
            except OSError:
                pass  # a full disk must not stop the app
        self.work.submit(write)

    def _update_columns(self, path):
        """Another version may have started this day, with other columns."""
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                old = f.read()
        except FileNotFoundError:
            return
        if old and not old.startswith(HEADER):
            _replace(path, merged(old))

    def rename(self, old, new):
        """Moves a machine's readings and events to another name. If there are readings under that name already, both are kept."""
        if old in self.minutes:
            if new in self.minutes:
                self._write(new, self.minutes[new])
            self.minutes[new] = self.minutes.pop(old)
        a, b = self.folder(old), self.folder(new)

        def move():
            for step in (lambda: _move_folder(a, b)) if a != b else (lambda: None), lambda: self._rename_events(old, new):
                try:
                    step()
                except OSError:
                    pass  # nothing saved yet, or not writable: what is left stays under the old name
        self.work.submit(move)

    def _rename_events(self, old, new):
        path = os.path.join(self.root, "events.csv")
        with open(path, encoding="utf-8", errors="replace", newline="") as f:
            lines = f.readlines()
        out = lines[:1]
        for line in lines[1:]:
            c = next(csv.reader([line]), [])
            out.append(_line([c[0], new, c[2]]) if len(c) == 3 and c[1] == old else line)
        if out != lines:
            _replace(path, "".join(out))

    def prune(self, days, now=None):
        """Deletes readings and events older than `days`. Only files this app named are touched."""
        if days <= 0:
            return
        oldest = utc((time.time() if now is None else now) - days * DAY)

        def clean():
            try:
                with os.scandir(self.root) as folders:
                    for d in [f for f in folders if f.is_dir(follow_symlinks=False)]:
                        for f in os.listdir(d.path):
                            if DAY_FILE.fullmatch(f) and f[:10] < oldest[:10]:
                                os.unlink(os.path.join(d.path, f))
                path = os.path.join(self.root, "events.csv")
                with open(path, encoding="utf-8") as f:
                    lines = f.readlines()
                kept = lines[:1] + [x for x in lines[1:] if x[:20] >= oldest]
                if len(kept) < len(lines):
                    _replace(path, "".join(kept))
            except OSError:
                pass  # nothing saved yet, or not readable: try again tomorrow
        self.work.submit(clean)

    # Reading back. These wait for pending writes, so call them from a thread of their own.

    def readings(self, machine, start, end):
        return self.work.submit(self._readings, machine, start, end).result()

    def _readings(self, machine, start, end):
        out = []
        for day in range(int(start // DAY), int(end // DAY) + 1):
            try:
                with open(os.path.join(self.folder(machine), utc(day * DAY)[:10] + ".csv"), encoding="utf-8", errors="replace") as f:
                    lines = f.read().splitlines()
            except OSError:
                continue
            # Columns are found by name, so files from other versions still work.
            names = lines[0].split(",") if lines else []
            columns = [names.index(m.key) if m.key in names else None for m in METRICS]
            for line in lines[1:]:
                c = line.split(",")
                # Much faster than parse_time, and the day is known from the file's name.
                try:
                    t = day * DAY + int(c[0][11:13]) * 3600 + int(c[0][14:16]) * 60 + int(c[0][17:19])
                    values = [float(c[i]) if i is not None and i < len(c) and c[i] else None for i in columns]
                except ValueError:
                    continue
                if start <= t <= end:
                    out.append(Reading(float(t), values))
        return out

    def oldest(self, machine):
        """The start of the first day with readings, or None."""
        return self.work.submit(self._oldest, machine).result()

    def _oldest(self, machine):
        try:
            days = [f for f in os.listdir(self.folder(machine)) if DAY_FILE.fullmatch(f)]
        except OSError:
            return None
        return parse_time(min(days)[:10] + "T00:00:00Z") if days else None

    def events(self, machine=None, start=0):
        return self.work.submit(self._events, machine, start).result()

    def _events(self, machine, start):
        try:
            with open(os.path.join(self.root, "events.csv"), encoding="utf-8", errors="replace", newline="") as f:
                lines = [c for c in csv.reader(f) if len(c) == 3]
        except (OSError, csv.Error):
            return []
        found = [LogEvent(parse_time(t), m, text) for t, m, text in lines]
        return [e for e in found if e.time is not None and e.time >= start and machine in (None, e.machine)]

    def export(self, machine, start, end):
        """The readings as one CSV text, with times in this computer's time zone."""
        return HEADER + "".join(f"{datetime.fromtimestamp(r.time).astimezone().isoformat()},{_numbers(r.values)}\n"
                                for r in self.readings(machine, start, end))


# Charts

def points(readings, metric, bucket):
    """Averages and peaks for a chart. A gap in the readings starts a new `part`, so no line is drawn across it."""
    i, out, part = METRICS.index(metric), [], 0
    start, values = None, []

    def close():
        nonlocal part
        if values:
            if out and start - out[-1].time > max(bucket * 1.5, 180):
                part += 1
            out.append(Point(start, sum(values) / len(values), max(values), part))
    for r in readings:
        v = r.values[i]
        if v is None:
            continue
        b = r.time // bucket * bucket
        if b != start:
            close()
            start, values = b, []
        values.append(v)
    close()
    return out


def round_top(v):
    """The next round number above `v` for the top of a chart: 1, 2, 4, 10, 20... of a unit."""
    unit = 1.0
    while v >= unit * 1000 and unit < 1e15:
        unit *= 1024
    return next((n for n in (1, 2, 4, 10, 20, 40, 100, 200, 400) if n * unit >= v), 1000) * unit


def ticks(start, end):
    """Local times to mark below a chart, with their texts: at most 5."""
    minutes = next((m for m in (1, 2, 5, 10, 15, 30, 60, 120, 180, 360, 720, 1440, 2880, 10080, 20160, 43200) if (end - start) / 60 / m <= 4.5), 129600)
    step = timedelta(minutes=minutes)
    t, out = datetime.fromtimestamp(start).replace(hour=0, minute=0, second=0, microsecond=0), []
    while (at := t.timestamp()) <= end:
        if at >= start:
            out.append((at, f"{t:%H:%M}" if end - start <= DAY else f"{t:%b} {t.day}"))
        t += step
    return out
