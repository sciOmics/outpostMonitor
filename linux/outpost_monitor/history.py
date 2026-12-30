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

DAY = 86400


@dataclass(frozen=True)
class Metric:
    """A reading that is saved every minute. `key` is its column in the files; percent is 0-100."""
    key: str
    title: str
    unit: str
    value: object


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
    Metric("net_out", "Network out", "B/s", lambda s: s.tx)]
HEADER = "time," + ",".join(m.key for m in METRICS) + "\n"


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


class HistoryStore:
    def __init__(self, root):
        self.root, self.minutes = root, {}  # machine -> minute, sums, counts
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
            stamp = utc(m[0] * 60)
            means = [total / n if n else None for total, n in zip(m[1], m[2])]
            self._append(os.path.join(self.folder(machine), stamp[:10] + ".csv"), f"{stamp},{_numbers(means)}\n", HEADER)
            m = None
        if not m:
            m = self.minutes[machine] = index, [0.0] * len(METRICS), [0] * len(METRICS)
        for i, metric in enumerate(METRICS):
            v = metric.value(s)
            if v is not None:
                m[1][i] += v
                m[2][i] += 1

    def log(self, machine, text, now=None):
        self._append(os.path.join(self.root, "events.csv"), _line([utc(time.time() if now is None else now), machine, text]), "time,machine,event\n")

    def _append(self, path, line, header):
        def write():
            try:
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "a", encoding="utf-8") as f:
                    f.write(line if f.tell() else header + line)
            except OSError:
                pass  # a full disk must not stop the app
        self.work.submit(write)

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
                            if re.fullmatch(r"\d{4}-\d\d-\d\d\.csv", f) and f[:10] < oldest[:10]:
                                os.unlink(os.path.join(d.path, f))
                path = os.path.join(self.root, "events.csv")
                with open(path, encoding="utf-8") as f:
                    lines = f.readlines()
                kept = lines[:1] + [x for x in lines[1:] if x[:20] >= oldest]
                if len(kept) < len(lines):
                    with open(path + ".new", "w", encoding="utf-8") as f:
                        f.writelines(kept)
                    os.replace(path + ".new", path)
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
    """Local times to mark below a chart, with their texts: every 6 hours, 2 days or 7 days."""
    span = end - start
    step = timedelta(hours=6) if span <= DAY else timedelta(days=2) if span <= 7 * DAY else timedelta(days=7)
    t, out = datetime.fromtimestamp(start).replace(hour=0, minute=0, second=0, microsecond=0), []
    while (at := t.timestamp()) <= end:
        if at >= start:
            out.append((at, f"{t:%H:%M}" if span <= DAY else f"{t:%b} {t.day}"))
        t += step
    return out
