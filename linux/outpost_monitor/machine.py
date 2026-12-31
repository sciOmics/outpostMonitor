# SPDX-License-Identifier: GPL-3.0-or-later
"""A machine's window: programs, containers, health, history and events. Mirrors Machine.swift."""
import threading
import time
from datetime import datetime

import cairo
from gi.repository import Adw, Gio, GLib, Gtk, Pango, PangoCairo

from .history import CHOICES, SHOWN, Period, points, round_top, ticks
from .icon import rgb, rounded
from .monitor import HostMonitor
from .panel import BLUE, DOTS, MessageRow, box, icon_button, label, set_text, switch
from .view import LEVELS, bytes_text, containers, health, percent, programs, summary

TABS = {"programs": "Programs", "containers": "Containers", "health": "Health", "history": "History", "events": "Events"}
ORDERS = {"cpu": "CPU", "memory": "Memory", "gpu": "GPU memory"}
CONTAINER_ORDERS = {"state": "Status", "cpu": "CPU", "memory": "Memory"}


def _when(t):
    d = time.localtime(t)
    return f"{time.strftime('%b', d)} {d.tm_mday}, {time.strftime('%H:%M', d)}"


def _text(metric, v):
    return f"{bytes_text(v)}/s" if metric.unit == "B/s" else f"{v:.0f}{metric.unit}"


def _scroll(child):
    return Gtk.ScrolledWindow(child=child, hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True)


class Table(Gtk.Grid):
    """Rows of texts. The labels are kept, so updating it does not move what the user is looking at."""

    def __init__(self, wide, left=()):
        """`wide`: the column that takes the room that is left, and is shortened when there is too little.
        Columns after it are aligned right, except those in `left`."""
        super().__init__(column_spacing=16, row_spacing=5, margin_end=12)
        self.wide, self.left, self.cells = wide, left, []

    def set_rows(self, rows):
        """`rows`: lists of (text, CSS classes)."""
        for y, row in enumerate(rows):
            if y == len(self.cells):
                self.cells.append([])
            for x, (text, *classes) in enumerate(row):
                if x == len(self.cells[y]):
                    w = Gtk.Label(xalign=0 if x <= self.wide or x in self.left else 1, hexpand=x == self.wide)
                    if x == self.wide:
                        w.set_ellipsize(Pango.EllipsizeMode.MIDDLE)
                    self.cells[y].append(w)
                    self.attach(w, x, y, 1, 1)
                w = self.cells[y][x]
                w.set_text(text)
                w.set_css_classes(classes)
        for y, widgets in enumerate(self.cells):
            for x, w in enumerate(widgets):
                w.set_visible(y < len(rows) and x < len(rows[y]))


class DateButton(Gtk.MenuButton):
    """A day and time, which open below it to be changed."""

    def __init__(self, title, chosen):
        super().__init__(valign=Gtk.Align.CENTER, tooltip_text=title)
        self.title, self.quiet = title, False
        self.day = Gtk.Calendar()
        self.hour, self.minute = (Gtk.SpinButton.new_with_range(0, top, step) for top, step in ((23, 1), (59, 5)))

        def changed(*_):
            if not self.quiet:
                d = self.day.get_date()
                chosen(datetime(d.get_year(), d.get_month(), d.get_day_of_month(), self.hour.get_value_as_int(), self.minute.get_value_as_int()).timestamp())
        for spin, name in ((self.hour, "Hour"), (self.minute, "Minute")):
            spin.set_wrap(True)
            spin.set_width_chars(2)
            spin.update_property([Gtk.AccessibleProperty.LABEL], [name])
            spin.connect("output", lambda b: b.set_text(f"{b.get_value_as_int():02d}") or True)
            spin.connect("value-changed", changed)
        self.day.connect("day-selected", changed)
        self.set_popover(Gtk.Popover(child=box(self.day, box(self.hour, label(":"), self.minute, halign=Gtk.Align.CENTER), vertical=True)))

    def set_time(self, t):
        d, self.quiet = datetime.fromtimestamp(t), True
        self.set_label(_when(t))
        self.update_property([Gtk.AccessibleProperty.LABEL], [f"{self.title} {_when(t)}"])
        self.day.select_day(GLib.DateTime.new_local(d.year, d.month, d.day, 0, 0, 0))
        self.hour.set_value(d.hour)
        self.minute.set_value(d.minute)
        self.quiet = False


class Chart(Gtk.Box):
    LEFT, BOTTOM = 58, 18  # room for the texts beside and below the graph

    def __init__(self, metric, found, start, end, bucket, levels, hover):
        """`levels`: where the line turns orange and red, or None. `hover(time)` is called with the time under the pointer, or None when it leaves."""
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=4, width_request=270)
        self.metric, self.points, self.start, self.end, self.bucket, self.at = metric, found, start, end, bucket, None
        self.levels, peak = levels, max(p.peak for p in found)
        self.top = round_top(peak) if metric.unit == "B/s" else max(100, peak)
        mean = sum(p.mean for p in found) / len(found)
        self.usual = f"average {_text(metric, mean)}, peak {_text(metric, peak)}"
        self.detail = label(self.usual, "dim-label", "numeric", x=1.0, hexpand=True, ellipsize=Pango.EllipsizeMode.END,
                            width_chars=1, max_width_chars=1)  # so that its length does not decide how many graphs fit side by side
        self.append(box(label(metric.title, "heading"), self.detail))
        self.area = Gtk.DrawingArea(content_height=111, hexpand=True, accessible_role=Gtk.AccessibleRole.IMG)
        self.area.update_property([Gtk.AccessibleProperty.LABEL], [f"{metric.title}: {self.usual}"])
        self.area.set_draw_func(self._draw)
        self.append(self.area)
        pointer = Gtk.EventControllerMotion()

        def moved(_, x, y):
            share = (x - self.LEFT) / max(1, self.area.get_width() - self.LEFT)
            hover(self.start + min(1, max(0, share)) * (self.end - self.start))
        pointer.connect("enter", moved)
        pointer.connect("motion", moved)
        pointer.connect("leave", lambda _: hover(None))
        self.area.add_controller(pointer)

    def set_hover(self, t):
        if t is None:
            self.at, text = None, self.usual
        else:
            near = min(self.points, key=lambda p: abs(p.time - t))
            self.at = near if abs(near.time - t) <= self.bucket * 2 else None
            text = f"{_text(self.metric, near.mean)}, peak {_text(self.metric, near.peak)}" if self.at else "no reading"
        self.detail.set_text(text)
        self.area.queue_draw()

    def _draw(self, area, c, width, height):
        w, h, ink = width - self.LEFT, height - self.BOTTOM, area.get_color()

        def x(t):
            return self.LEFT + w * (t - self.start) / (self.end - self.start)

        def y(v):
            return 9 + (h - 10) * (1 - min(1, v / self.top))

        def text(words, right=None, center=None, top=0):
            layout = area.create_pango_layout(words)
            size = layout.get_pixel_size()
            at = right - size[0] if right is not None else min(width - size[0], max(self.LEFT, center - size[0] / 2))
            c.move_to(at, top - (size[1] / 2 if right is not None else 0))
            c.set_source_rgba(ink.red, ink.green, ink.blue, 0.6)
            PangoCairo.show_layout(c, layout)
            c.new_path()  # or the next line would start here

        def rule(x1, y1, x2, y2, alpha):
            c.move_to(x1, y1)
            c.line_to(x2, y2)
            c.set_line_width(1)
            c.set_source_rgba(ink.red, ink.green, ink.blue, alpha)
            c.stroke()
        for v in (0, self.top / 2, self.top):
            rule(self.LEFT, y(v), width, y(v), 0.12)
            text("0" if v == 0 and self.metric.unit == "B/s" else _text(self.metric, v).removesuffix("/s"), right=self.LEFT - 6, top=y(v))
        for t, words in ticks(self.start, self.end):
            rule(x(t), y(self.top), x(t), y(0), 0.12)
            text(words, center=x(t), top=h + 1)
        def paint(normal=1.0, strong=1.0):
            """Blue, orange where it is high and red where it is critical, by height."""
            colors = cairo.LinearGradient(0, y(0), 0, y(self.top))
            at = [0, *(min(1, v / self.top) for v in self.levels or (self.top, self.top)), 1]
            for i, (color, alpha) in enumerate(((BLUE, normal), (rgb(LEVELS["high"]), strong), (rgb(LEVELS["critical"]), strong))):
                colors.add_color_stop_rgba(at[i], *color, alpha)
                colors.add_color_stop_rgba(at[i + 1], *color, alpha)
            c.set_source(colors)
        for part in sorted({p.part for p in self.points}):
            line = [p for p in self.points if p.part == part]
            if len(line) == 1:
                rounded(c, x(line[0].time) - 1, y(line[0].mean) - 1, 2, 2, 1)
                paint()
                c.fill()
                continue
            for p in line:
                c.line_to(x(p.time), y(p.peak))
            for p in reversed(line):
                c.line_to(x(p.time), y(p.mean))
            c.close_path()
            paint(0.2, 0.45)
            c.fill()
            for p in line:
                c.line_to(x(p.time), y(p.mean))
            c.set_line_width(1.5)
            paint()
            c.stroke()
        if self.at:
            rule(x(self.at.time), y(self.top), x(self.at.time), y(0), 0.5)


class MachineWindow(Adw.Window):
    def __init__(self, app, name, tab=None):
        super().__init__(application=app, title=name, default_width=680, default_height=600)
        self.app, self.name = app, name
        self.tab, self.order, self.container_order, self.period = tab, "cpu", "state", Period()
        self.shown = self.events = self.cancel = None  # what the page below was made for
        self.charts, self.found, self.range, self.bucket, self.oldest = [], [], (0, 1), 300, None
        self.loaded, self.asked = False, 0
        self.dot = Gtk.DrawingArea(content_width=8, content_height=8, valign=Gtk.Align.CENTER)
        self.dot.set_draw_func(self._draw_dot)
        self.summary = label("", "dim-label", "numeric", ellipsize=Pango.EllipsizeMode.END)
        self.summary.set_hexpand(True)
        self.terminal = Gtk.Button(label="Open terminal")
        self.terminal.connect("clicked", lambda _: app.open_terminal(self.host.config) if self.host else None)
        self.said, self.messages = None, box(vertical=True, spacing=4, css_classes=["messages"])
        self.tabs, self.page = box(), box(vertical=True, vexpand=True)
        self.toasts = Adw.ToastOverlay(child=box(box(self.dot, self.summary, self.terminal), self.messages, self.tabs, self.page, vertical=True, spacing=10,
                                                 margin_top=6, margin_bottom=16, margin_start=16, margin_end=16))
        view = Adw.ToolbarView(content=self.toasts)
        view.add_top_bar(Adw.HeaderBar())
        self.set_content(view)
        self.connect("close-request", self._closing)
        self.refresh()
        self.load()

    @property
    def host(self):
        return next((h for h in self.app.store.hosts if h.config.name == self.name), None)

    def rename(self, name):
        self.name = name
        self.set_title(name)
        self.load()

    def _closing(self, _):
        self.asked += 1  # drops what is still being loaded
        if self.cancel:
            self.cancel()
        self.app.machine_closed(self.name)
        return False

    def _draw_dot(self, _, c, w, h):
        if self.host:
            rounded(c, 0, 0, w, h, w / 2)
            c.set_source_rgb(*rgb(DOTS[self.host.status]))
            c.fill()

    def refresh(self):
        """Shows the latest reading."""
        h, s = self.host, self.host.sample if self.host else None
        self.dot.queue_draw()
        set_text(self.summary, summary(h, self.app.store.settings) if h else f"{self.name} is no longer in the machine list.")
        self.terminal.set_visible(bool(h and h.config.ssh))
        self._show_messages(h)
        has = {"programs": bool(s.programs) if s else bool(h and (h.config.ssh or h.config.local)), "containers": bool(s and s.containers),
               "health": bool(s and (s.upkeep or s.drives or s.arrays))}
        tabs = [t for t in TABS if has.get(t, True)]
        tab = self.tab if self.tab in tabs else tabs[0]
        layout = (tabs, tab, self.order, bool(s and s.gpu_programs), self.container_order)
        if layout != self.shown:
            self.shown = layout
            self._build(tabs, tab)
        if tab in ("programs", "containers") and s:
            self.table.set_rows(self._programs(s) if tab == "programs" else self._containers(s))
        elif tab == "health":
            self._show_health(health(h, self.app.store.settings))

    def _show_messages(self, h):
        dismissed = self.app.store.settings.dismissed(self.name)
        said = [(m.text, m.urgent, tuple(m.keys)) for m in h.messages(dismissed)] if h else []
        if (said, bool(dismissed)) == self.said:
            return
        self.said = said, bool(dismissed)
        while child := self.messages.get_first_child():
            self.messages.remove(child)
        for m in said:
            row = MessageRow(m)
            row.dismiss = lambda keys: self.app.dismiss(self.host, keys)
            self.messages.append(row)
        if dismissed:
            again = Gtk.Button(label="Show dismissed messages again", halign=Gtk.Align.START, css_classes=["flat", "caption"])
            again.connect("clicked", lambda _: self.app.dismiss(self.host, None))
            self.messages.append(again)
        self.messages.set_visible(bool(said or dismissed))

    def _build(self, tabs, tab):
        for b in (self.tabs, self.page):
            while child := b.get_first_child():
                b.remove(child)
        self.tabs.append(switch({t: TABS[t] for t in tabs}, tab, lambda t: self._choose(tab=t)))
        self.charts = []
        if tab == "programs":
            has_gpu = self.shown[3]
            if not has_gpu and self.order == "gpu":
                self.order = "cpu"
                self.shown = (*self.shown[:2], "cpu", False, self.container_order)
            self.page.append(box(label("Sort by", "dim-label"), switch({o: t for o, t in ORDERS.items() if o != "gpu" or has_gpu}, self.order, lambda o: self._choose(order=o))))
            self.table = Table(0)
            self.page.append(_scroll(self.table))
            self.page.append(label(f"Programs with the same name are added up. CPU is the share of the whole machine. Updated every {HostMonitor.lists_every()} seconds.", "dim-label", "caption", wrap=True))
        elif tab == "containers":
            self.page.append(box(label("Sort by", "dim-label"), switch(CONTAINER_ORDERS, self.container_order, lambda o: self._choose(container_order=o))))
            self.table = Table(1, left=(4,))
            self.page.append(_scroll(self.table))
            self.page.append(label(f"CPU is the share of the whole machine. Updated every {HostMonitor.lists_every()} seconds, status every 30.", "dim-label", "caption", wrap=True))
        elif tab == "health":
            self.health, self.blocks = None, box(vertical=True, spacing=16, margin_end=12)
            self.page.append(_scroll(self.blocks))
        elif tab == "history":
            self.hovered = label("", "dim-label", "numeric", x=1.0, hexpand=True)
            self.export = Gtk.Button(label="Export CSV…")
            self.export.connect("clicked", self._export)
            self.page.append(box(switch({k: v[0] for k, v in CHOICES.items()}, self.period.choice, lambda k: self._move(self.period.choose, k)), self.hovered, self.export))
            self.earlier = icon_button("go-previous-symbolic", "Earlier", lambda _: self._move(self.period.earlier))
            self.later = icon_button("go-next-symbolic", "Later", lambda _: self._move(self.period.later))
            self.dates = label("", "numeric")
            self.start, self.end = DateButton("From", lambda t: self._move(self.period.set_start, t)), DateButton("To", lambda t: self._move(self.period.set_end, t))
            self.custom = box(label("From"), self.start, label("to"), self.end)
            self.latest = Gtk.Button(label="Latest", valign=Gtk.Align.CENTER)
            self.latest.connect("clicked", lambda _: self._move(self.period.latest))
            self.page.append(box(self.earlier, self.later, self.dates, self.custom, self.latest))
            self.history = box(vertical=True, vexpand=True)
            self.page.append(self.history)
            self.page.append(label("Orange from 75% and red from 90%. Temperatures: orange near this machine’s alert limit, red at it.", "dim-label", "caption", wrap=True))
            self._show_history()
        else:
            self._show_events()

    def _choose(self, tab=None, order=None, container_order=None):
        self.tab, self.order, self.container_order = tab or self.tab, order or self.order, container_order or self.container_order
        self.refresh()

    def _show_health(self, blocks):
        if blocks == self.health:
            return
        self.health = blocks
        while child := self.blocks.get_first_child():
            self.blocks.remove(child)
        for title, lines, note, table in blocks:
            out = box(label(title, "heading"), vertical=True, spacing=5)
            for well, text, since in lines:
                line = box(label(text, *(["dim-label"] if well is None else []), wrap=True, selectable=well is False))
                if well is not None:
                    icon = Gtk.Image(icon_name="object-select-symbolic" if well else "dialog-warning-symbolic", valign=Gtk.Align.START,
                                     css_classes=["success" if well else "warning"])
                    icon.update_property([Gtk.AccessibleProperty.LABEL], ["Good" if well else "Needs attention"])
                    line.prepend(icon)
                if since:
                    line.append(label(_when(since), "dim-label", "numeric", x=1.0, hexpand=True))
                out.append(line)
            if table:
                grid = Table(0, left=(1,))
                grid.set_rows([[(text, *(["dim-label"] if y == 0 else [mark, "numeric"] if mark else ["numeric"])) for text, mark in row] for y, row in enumerate(table)])
                out.append(grid)
            if note:
                out.append(label(note, "dim-label", "caption", wrap=True, selectable=True))
            self.blocks.append(out)

    def _programs(self, s):
        gpu, by_cpu = self.order == "gpu", self.order == "cpu"
        rows = [[("Program", "dim-label"), ("Running", "dim-label")] + ([] if gpu else [("CPU", "dim-label")]) + [("GPU memory" if gpu else "Memory", "dim-label")]]
        for p in programs(s, self.order)[:20]:
            cpu = [] if gpu else [(f"{(p.cpu or 0) * 100:.1f}%", "numeric", *["heading"] * by_cpu)]
            rows.append([(p.name,), (str(p.count), "dim-label", "numeric"), *cpu, (bytes_text(p.memory), "numeric", *["heading"] * (not by_cpu))])
        return rows

    def _containers(self, s):
        by = self.container_order
        return [[("",), ("Container", "dim-label"), ("CPU", "dim-label"), ("Memory", "dim-label"), ("Status", "dim-label")]] + [
            [("●", ("error", "success", "dim-label")[rank]), (c.name,), ("–" if c.cpu is None else f"{c.cpu * 100:.1f}%", "numeric", *["heading"] * (by == "cpu")),
             (bytes_text(c.memory), "numeric", *["heading"] * (by == "memory")), (c.status, "error" if rank == 0 else "dim-label")] for rank, c in containers(s, by)]

    # History and events

    def load(self):
        """Reads the files again, now and every minute."""
        if self.cancel:
            self.cancel()
        self.cancel = self.app.loop.later(60, self.load)
        self.asked += 1
        ask, store, bucket, (start, end) = self.asked, self.app.store.history, self.period.bucket, self.period.range(time.time())

        def show(found, events, oldest):
            if ask != self.asked:
                return
            self.found, self.range, self.bucket, self.oldest, self.loaded = found, (start, end), bucket, oldest, True
            if self.shown[1] == "history":
                self._show_history()
            if events != self.events:
                self.events = events
                if self.shown[1] == "events":
                    self._show_events()

        def read():
            readings = store.readings(self.name, start, end)
            found = [(m, p) for m in SHOWN if (p := points(readings, m, bucket))]
            events = store.events(self.name)[:-501:-1]
            oldest = store.oldest(self.name)
            self.app.loop.post(lambda: show(found, events, oldest))
        if store:
            threading.Thread(target=read, daemon=True).start()
        else:
            show([], [], None)

    def show_tab(self, tab):
        self._choose(tab=tab)

    def _move(self, change, *to):
        """Changes the time that is shown."""
        change(*to, time.time())
        self._show_dates()
        self.load()

    def _show_dates(self):
        now, custom = time.time(), self.period.choice == "custom"
        start, end = self.period.range(now)
        self.earlier.set_sensitive(self.oldest is not None and start > self.oldest)
        self.later.set_sensitive(not self.period.is_latest(now))
        self.latest.set_visible(not self.period.is_latest(now))
        self.dates.set_text(f"{_when(start)} – {_when(end)}")
        self.dates.set_visible(not custom)
        self.custom.set_visible(custom)
        self.start.set_time(start)
        self.end.set_time(end)

    def _show_history(self):
        self._show_dates()
        old = self.history.get_first_child()
        place = old.get_vadjustment().get_value() if isinstance(old, Gtk.ScrolledWindow) else 0
        if old:
            self.history.remove(old)
        self.export.set_sensitive(bool(self.found))
        self.hovered.set_text("")
        self.charts = [Chart(m, p, *self.range, self.bucket, m.levels(lambda x: self.app.store.settings.limit(x, self.name)), self._hover) for m, p in self.found]
        if not self.charts:
            self.history.append(label(
                "Loading…" if not self.loaded else "History is switched off in Settings." if self.app.store.settings["historyDays"] == 0
                else "Nothing saved yet. Outpost Monitor saves a reading every minute while it is running." if self.oldest is None
                else "Nothing saved for this time. Outpost Monitor saves readings only while it is running.", "dim-label", x=0.5, wrap=True, vexpand=True))
            return
        flow = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, max_children_per_line=3, column_spacing=20, row_spacing=16, margin_end=12,
                           valign=Gtk.Align.START)
        for c in self.charts:
            flow.append(c)
        scroller = _scroll(flow)
        self.history.append(scroller)
        if place:  # once the new graphs have their size
            GLib.idle_add(lambda: scroller.get_vadjustment().set_value(place) and False)

    def _hover(self, t):
        self.hovered.set_text("" if t is None else _when(t))
        for c in self.charts:
            c.set_hover(t)

    def _show_events(self):
        while child := self.page.get_first_child():
            self.page.remove(child)
        if not self.events:
            self.page.append(label("Nothing has happened yet. Outages, limits, and problems with drives, containers and services are listed here." if self.loaded else "Loading…",
                                   "dim-label", x=0.5, wrap=True, vexpand=True))
            return
        table = Table(1)
        table.set_rows([[(_when(e.time), "dim-label", "numeric"), (e.text,)] for e in self.events])
        self.page.append(_scroll(table))

    def _export(self, _):
        start, end = self.period.range(time.time())
        days = " to ".join(sorted({time.strftime("%Y-%m-%d", time.localtime(t)) for t in (start, end)}))

        def tell(text):
            self.app.loop.post(lambda: self.toasts.add_toast(Adw.Toast(title=text, use_markup=False)))

        def write(file):
            try:
                text = self.app.store.history.export(self.name, start, end)
                file.replace_contents(text.encode(), None, False, Gio.FileCreateFlags.REPLACE_DESTINATION, None)
                tell(f"Saved {file.get_basename()}")
            except GLib.Error as e:
                tell(f"Could not save: {e.message}")

        def chosen(dialog, result):
            try:
                file = dialog.save_finish(result)
            except GLib.Error:
                return  # canceled
            threading.Thread(target=write, args=(file,), daemon=True).start()
        name = self.name.replace("/", "-")
        Gtk.FileDialog(initial_name=f"{name} {days}.csv").save(self, None, chosen)
