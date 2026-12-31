# SPDX-License-Identifier: GPL-3.0-or-later
"""The panel window. Mirrors Panel and HostCard in App.swift."""
import threading

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk, Pango  # noqa: E402

from .icon import rgb, rounded  # noqa: E402
from .monitor import CONNECTING, DENIED, LIVE, NEEDS_SETUP, OFFLINE, HostMonitor  # noqa: E402
from .snmp import Credentials  # noqa: E402
from .view import HEAT, LEVELS, card_columns, columns, duration, level, messages, percent, points, rows, trouble  # noqa: E402

CSS = """
.outpost { font-size: 0.85em; }
.outpost .name { font-size: 1.2em; font-weight: bold; }
.outpost .drives { font-size: 0.9em; }
.outpost.card { padding: 10px; }
.outpost .title { padding: 2px 4px; margin: -4px -4px 0 -4px; min-height: 0; font-weight: normal; }
.outpost .small, .messages .small { padding: 2px; min-width: 16px; min-height: 16px; margin: -4px 0 0 0; }
.outpost .more { padding: 2px 8px; min-height: 0; }
"""
# Not the desktop's accent color: on Ubuntu that is orange, which here means "from 75%".
BLUE = rgb("#3584e4")
DOTS = {LIVE: "#33d17a", CONNECTING: "#f5c211", OFFLINE: "#9a9996", NEEDS_SETUP: "#9a9996", DENIED: "#ed333b"}


def label(text="", *classes, x=0.0, wrap=False, **properties):
    w = Gtk.Label(label=text, xalign=x, css_classes=list(classes), **properties)
    if wrap:
        w.set_wrap(True)
        w.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
        w.set_max_width_chars(40)  # wrap instead of widening the window
    return w


def set_text(label, text):
    """Shows text as described at view.plain, with its colors. For labels that are otherwise dim."""
    if isinstance(text, str):
        label.add_css_class("dim-label")
        label.set_text(text)
        return
    # That style would fade the colors too, so here only the text around them is faded.
    label.remove_css_class("dim-label")
    dark = Adw.StyleManager.get_default().get_dark()
    label.set_markup("".join(f'<span alpha="55%">{GLib.markup_escape_text(t)}</span>' if isinstance(t, str) else
                             f'<span foreground="{HEAT[t[1]][dark]}">{GLib.markup_escape_text(t[0])}</span>' for t in text))


def box(*children, vertical=False, spacing=6, **properties):
    b = Gtk.Box(orientation=Gtk.Orientation.VERTICAL if vertical else Gtk.Orientation.HORIZONTAL, spacing=spacing, **properties)
    for c in children:
        b.append(c)
    return b


def icon_button(icon, text, clicked, *classes, size=12):
    b = Gtk.Button(child=Gtk.Image(icon_name=icon, pixel_size=size), css_classes=["flat", *classes], tooltip_text=text, valign=Gtk.Align.CENTER)
    b.update_property([Gtk.AccessibleProperty.LABEL], [text])
    b.connect("clicked", clicked)
    return b


def graph_button(text, clicked):
    """A button with a small line chart, which the system has no icon for."""
    b, area = icon_button("", text, clicked, "small", "dim-label"), Gtk.DrawingArea(content_width=14, content_height=14)

    def draw(area, c, w, h):
        ink = area.get_color()
        c.set_source_rgba(ink.red, ink.green, ink.blue, ink.alpha)
        c.set_line_width(1.4)
        for line in ((1.7, 1), (1.7, 12.3), (13.5, 12.3)), ((4.2, 9), (7, 5.5), (9.3, 7.5), (13, 3)):
            for x, y in line:
                c.line_to(x, y)
            c.stroke()
    area.set_draw_func(draw)
    b.set_child(area)
    return b


def switch(names, current, chosen):
    """Buttons of which one is on. `chosen(key)` is called when that changes."""
    out, first = Gtk.Box(css_classes=["linked"], valign=Gtk.Align.CENTER), None
    for key, title in names.items():
        b = Gtk.ToggleButton(label=title, group=first, active=key == current)
        first = first or b
        b.connect("toggled", lambda b, k=key: b.get_active() and chosen(k))
        out.append(b)
    return out


class Bar(Gtk.DrawingArea):
    def __init__(self, warns=True, height=5):
        super().__init__(content_height=height, hexpand=True, valign=Gtk.Align.CENTER, accessible_role=Gtk.AccessibleRole.PRESENTATION)
        self.value, self.warns = 0.0, warns
        self.set_draw_func(self._draw)

    def set(self, value):
        self.value = min(1.0, max(0.0, value or 0.0))
        self.queue_draw()

    def _draw(self, _, c, w, h):
        ink = self.get_color()
        rounded(c, 0, 0, w, h, h / 2)
        c.set_source_rgba(ink.red, ink.green, ink.blue, 0.12)
        c.fill()
        if self.value > 0:
            rounded(c, 0, 0, max(1, w * self.value), h, h / 2)
            state = level(self.value) if self.warns else "normal"
            c.set_source_rgb(*(BLUE if state == "normal" else rgb(LEVELS[state])))
            c.fill()


class Spark(Gtk.DrawingArea):
    def __init__(self, name):
        super().__init__(content_height=26, hexpand=True, accessible_role=Gtk.AccessibleRole.IMG)
        self.values, self.top = [], 1.0
        self.update_property([Gtk.AccessibleProperty.LABEL], [f"{name} over the last three minutes"])
        self.set_draw_func(self._draw)

    def set(self, values, top):
        self.values, self.top = values, top
        self.queue_draw()

    def _draw(self, _, c, w, h):
        ink = self.get_color()
        rounded(c, 0, 0, w, h, 4)
        c.set_source_rgba(ink.red, ink.green, ink.blue, 0.05)
        c.fill()
        if len(self.values) < 2:
            return
        line = points(self.values, self.top, HostMonitor.history_length(), w, h)
        for p in line:
            c.line_to(*p)
        c.set_source_rgb(*BLUE)
        c.set_line_width(1.2)
        c.stroke_preserve()
        c.line_to(w, h)
        c.line_to(line[0][0], h)
        c.set_source_rgba(*BLUE, 0.18)
        c.fill()


# One widget for each kind of line in view.rows(). `show` takes what follows the kind and name.

class MessageRow(Gtk.Box):
    """A message about a machine, with an x that hides it."""

    def __init__(self, message):
        super().__init__(spacing=4)
        text, urgent, self.keys = message
        self.append(label(text, *(["error", "heading"] if urgent else ["warning"]), wrap=True))
        self.dismiss = lambda keys: None
        self.append(icon_button("window-close-symbolic", f"Dismiss until it changes: {text}", lambda _: self.dismiss(self.keys), "small", size=10))

    def show(self):
        pass


class NoteRow(Gtk.Label):
    def __init__(self, _):
        super().__init__(xalign=0, css_classes=["dim-label", "numeric"], ellipsize=Pango.EllipsizeMode.END)

    def show(self, text):
        set_text(self, text)


class SparkRow(Spark):
    show = Spark.set


class MeterRow(Gtk.Box):
    def __init__(self, name):
        super().__init__(spacing=8)
        title = label(name, "dim-label", width_chars=9, max_width_chars=9, ellipsize=Pango.EllipsizeMode.MIDDLE, tooltip_text=name)
        self.bar = Bar()
        self.percent = label("", "numeric", x=1.0, width_chars=5)
        self.detail = label("", "dim-label", "numeric", x=1.0, width_chars=19, max_width_chars=19, ellipsize=Pango.EllipsizeMode.END)
        for w in (title, self.bar, self.percent, self.detail):
            self.append(w)

    def show(self, value, detail, warns):
        self.bar.warns = warns
        self.bar.set(value)
        self.percent.set_text(percent(value))
        set_text(self.detail, detail)


class HeaderRow(Gtk.Box):
    def __init__(self, name):
        super().__init__(margin_top=2)
        self.detail = label("", "dim-label", "numeric", x=1.0, hexpand=True)
        self.append(label(name))
        self.append(self.detail)

    def show(self, detail):
        self.detail.set_text(detail)


class DrivesRow(Gtk.Box):
    def __init__(self, names):
        super().__init__(spacing=4, homogeneous=True, css_classes=["drives"])
        self.drives = []
        for n in names:
            value, bar = label("", "numeric", x=0.5), Bar(height=4)
            cell = box(value, bar, label(n, "dim-label", x=0.5, ellipsize=Pango.EllipsizeMode.END), vertical=True, spacing=2)
            self.append(cell)
            self.drives.append((cell, value, bar))

    def show(self, readings):
        for (cell, value, bar), (busy, tip) in zip(self.drives, readings):
            value.set_text(percent(busy))
            bar.set(busy)
            cell.set_tooltip_text(tip)


class FooterRow(Gtk.Box):
    def __init__(self, _):
        super().__init__()
        self.left = label("", "dim-label", "numeric")
        self.right = label("", "dim-label", "numeric", x=1.0, hexpand=True)
        self.append(self.left)
        self.append(self.right)

    def show(self, left, right):
        self.left.set_text(left)
        self.right.set_text(right)


class LineRow(Gtk.Separator):
    def __init__(self, _):
        super().__init__(margin_top=2, margin_bottom=2)

    def show(self):
        pass


class ListsRow(Gtk.Box):
    """Up to five programs below each title."""

    def __init__(self, titles):
        super().__init__(spacing=14, homogeneous=True)
        self.lists = []
        for title in titles:
            lines = [(label(ellipsize=Pango.EllipsizeMode.MIDDLE, hexpand=True), label("", "dim-label", "numeric", x=1.0)) for _ in range(5)]
            self.append(box(label(title, "dim-label"), *(box(*pair, spacing=4) for pair in lines), vertical=True, spacing=2))
            self.lists.append(lines)

    def show(self, lists):
        for lines, items in zip(self.lists, lists):
            for i, (name, value) in enumerate(lines):
                name.get_parent().set_visible(i < len(items))
                texts = items[i] if i < len(items) else ("", "")
                name.set_text(texts[0])
                name.set_tooltip_text(texts[0])
                value.set_text(texts[1])


class MoreRow(Gtk.Box):
    def __init__(self, _):
        super().__init__()
        self.text = label("", "dim-label", hexpand=True)
        self.button = Gtk.Button(label="More", css_classes=["more"], tooltip_text="Open its window")
        self.append(self.text)
        self.append(self.button)

    def show(self, text):
        self.text.set_text(text)


ROWS = {"line": LineRow, "lists": ListsRow, "more": MoreRow, "message": MessageRow, "note": NoteRow, "spark": SparkRow, "meter": MeterRow, "header": HeaderRow, "drives": DrivesRow, "footer": FooterRow}


class LoginForm(Gtk.Box):
    """Asks for the SNMPv3 login of a NAS and puts it in the keyring."""

    def __init__(self, host, save, post):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.host, self.save, self.post = host, save, post
        self.user = Gtk.Entry(placeholder_text="Username")
        self.auth = Gtk.PasswordEntry(placeholder_text="Authentication password (SHA)", show_peek_icon=True)
        self.privacy = Gtk.PasswordEntry(placeholder_text="Privacy password (AES)", show_peek_icon=True)
        self.error = label("", "error", wrap=True, visible=False)
        self.button = Gtk.Button(label="Save and connect", halign=Gtk.Align.START)
        self.button.connect("clicked", self._save)
        self.privacy.connect("activate", self._save)
        for w in (label("Enter the SNMPv3 login you created in DSM. It is saved in this computer's keyring.", "dim-label", wrap=True),
                  self.user, self.auth, self.privacy, self.error, self.button):
            self.append(w)

    def _fail(self, text):
        self.error.set_text(text)
        self.error.set_visible(True)
        self.button.set_sensitive(True)

    def _save(self, _):
        login = Credentials(self.user.get_text(), self.auth.get_text(), self.privacy.get_text())
        # SNMPv3 itself requires at least 8 characters.
        if not login.user or len(login.auth) < 8 or len(login.priv) < 8:
            self._fail("Enter the username and both passwords (at least 8 characters each).")
            return
        self.button.set_sensitive(False)

        def done(error):
            if error:
                self._fail(error)
            else:
                self.host.start()
        # The keyring may ask to be unlocked first, so this must not hold up the window.
        threading.Thread(target=lambda: (lambda e: self.post(lambda: done(e)))(self.save(self.host.config.snmp, login)), daemon=True).start()


class Card(Gtk.Box):
    def __init__(self, host, app):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=6, css_classes=["card", "outpost"])
        self.host, self.app = host, app
        self.dot = Gtk.DrawingArea(content_width=8, content_height=8, valign=Gtk.Align.CENTER)
        self.dot.set_draw_func(self._draw_dot)
        self.uptime = label("", "dim-label", "numeric", x=1.0, hexpand=True)
        self.uptime.set_ellipsize(Pango.EllipsizeMode.END)
        name = host.config.name
        # Red for something wrong, orange for something to do. Pointing at one says what it is.
        self.marks = {True: Gtk.Image(icon_name="dialog-warning-symbolic", pixel_size=13, css_classes=["error"]),
                      False: Gtk.Image(icon_name="applications-engineering-symbolic", pixel_size=13, css_classes=["warning"])}
        self.more = Gtk.Image(icon_name="view-more-horizontal-symbolic", pixel_size=14, css_classes=["dim-label"])
        title = Gtk.Button(child=box(self.dot, label(name, "name", ellipsize=Pango.EllipsizeMode.END), *self.marks.values(), self.uptime, self.more),
                           css_classes=["flat", "title"], hexpand=True)
        title.update_property([Gtk.AccessibleProperty.LABEL], [f"{name}: details"])
        title.connect("clicked", self._clicked)
        self.arrow = icon_button("pan-down-symbolic", f"Show only the name of {name}. Hold Alt for all machines.", self._collapse, "small", "dim-label")
        top = box(self.arrow, title, spacing=2)
        top.append(graph_button(f"Usage over time of {name}", lambda _: app.show_machine(name, "history")))
        if host.config.ssh:
            self.terminal = icon_button("utilities-terminal-symbolic", f"Open a terminal on {name}", lambda _: app.open_terminal(host.config), "small", "dim-label", size=14)
            top.append(self.terminal)
        self.append(top)
        self.body, self.lines, self.layout = None, [], None

    def _draw_dot(self, _, c, w, h):
        rounded(c, 0, 0, w, h, w / 2)
        c.set_source_rgb(*rgb(DOTS[self.host.status]))
        c.fill()

    @property
    def expanded(self):
        return self.app.store.settings["panelClick"] == "expand" and self.host.config.name in self.app.expanded

    @property
    def collapsed(self):
        return self.host.config.name in self.app.store.settings["panelCollapsed"]

    def _collapse(self, _):
        keyboard = self.get_display().get_default_seat().get_keyboard()
        everything = bool(keyboard and keyboard.get_modifier_state() & Gdk.ModifierType.ALT_MASK)
        self.app.collapse(self.host, not self.collapsed, everything)

    def _clicked(self, _):
        if self.app.store.settings["panelClick"] == "expand" and self.collapsed:
            self.app.collapse(self.host, False)
        elif self.app.store.settings["panelClick"] == "expand":
            self.app.expanded ^= {self.host.config.name}
            self.refresh()
        else:
            self.app.show_machine(self.host.config.name)

    def refresh(self):
        """Shows the latest reading."""
        h, settings, live, collapsed = self.host, self.app.store.settings, self.host.status == LIVE, self.collapsed
        self.arrow.get_child().set_from_icon_name("pan-end-symbolic" if collapsed else "pan-down-symbolic")
        if collapsed:
            self.arrow.set_tooltip_text(f"Show {h.config.name}. Hold Alt for all machines.")
        self.more.set_css_classes([] if self.expanded and not collapsed else ["dim-label"])
        self.dot.queue_draw()
        said = messages(h, settings) if live else []
        for urgent, mark in self.marks.items():
            texts = [m.text for m in said if m.urgent == urgent]
            mark.set_visible(bool(texts))
            mark.set_tooltip_text("\n".join(texts))
            mark.update_property([Gtk.AccessibleProperty.LABEL], [("Warning: " if urgent else "To do: ") + ", ".join(texts)])
        wrong = trouble(h, settings) if collapsed else ""
        self.uptime.set_text(wrong if collapsed else f"up {duration(h.sample.uptime)}" if live else "")
        self.uptime.set_css_classes(["error"] if wrong and h.status in (LIVE, DENIED) else ["dim-label", "numeric"])
        specs = rows(h, settings, self.expanded) if live and not collapsed else []
        layout = (collapsed, h.status, h.message, [s[:2] for s in specs])
        if layout != self.layout:
            self.layout = layout
            if self.body:
                self.remove(self.body)
            self.lines = [ROWS[s[0]](s[1]) for s in specs]
            for w in self.lines:
                if isinstance(w, MoreRow):
                    w.button.connect("clicked", lambda _: self.app.show_machine(h.config.name))
                elif isinstance(w, MessageRow):
                    w.dismiss = lambda keys: self.app.dismiss(h, keys)
            self.body = None if collapsed else box(*(self.lines or self._problem()), vertical=True)
            if self.body:
                self.append(self.body)
        for w, s in zip(self.lines, specs):
            w.show(*s[2:])

    def _problem(self):
        h = self.host
        if h.status == LIVE:
            return []
        if h.status == CONNECTING:
            return [label("Connecting…", "dim-label")]
        form = LoginForm(h, self.app.save_login, self.app.loop.post)
        if h.status == NEEDS_SETUP:
            return [form]
        retry = Gtk.Button(label="Retry", valign=Gtk.Align.START)
        retry.connect("clicked", lambda _: h.start())
        texts = [label("Offline, retrying"), label(h.message, "dim-label", wrap=True)] if h.status == OFFLINE else [label(h.message, wrap=True)]
        out = [box(box(*texts, vertical=True, spacing=2, hexpand=True), retry)]
        return out + [form] if h.status == DENIED and h.config.snmp is not None else out


class Panel(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="Outpost Monitor", hide_on_close=True, resizable=False)
        self.app, self.cards = app, {}
        header = Adw.HeaderBar()
        options = Gtk.Button(icon_name="preferences-system-symbolic", tooltip_text="Settings", action_name="app.options")
        menu = Gio.Menu()
        for text, action in (("Add machine…", "app.add"), ("Edit machine list", "app.edit"), ("Reload", "app.reload"), ("Quit", "app.quit")):
            menu.append(text, action)
        header.pack_start(options)
        header.pack_end(Gtk.MenuButton(icon_name="open-menu-symbolic", menu_model=menu, tooltip_text="Menu", primary=True))
        self.no_tray = label("No tray found. On Ubuntu, turn on the Ubuntu AppIndicators extension to see graphs in the top bar.",
                             "dim-label", x=0.5, wrap=True, visible=False, justify=Gtk.Justification.CENTER)
        self.error = label("", "error", wrap=True, visible=False)
        self.columns = box(spacing=8)
        add = Gtk.Button(label="Add machine…", halign=Gtk.Align.CENTER, action_name="app.add")
        self.empty = box(label("No machines yet", "dim-label", x=0.5), add, vertical=True, spacing=8, margin_top=24, margin_bottom=24, width_request=300)
        self.release_text = label("")
        more = Gtk.Button(label="What’s new", css_classes=["flat"], tooltip_text="Opens GitHub in your browser")
        more.connect("clicked", lambda _: app.open_release(self))
        self.release = box(self.release_text, more, icon_button("window-close-symbolic", "Hide until the next version", lambda _: app.skip_release()), spacing=4, visible=False)
        self.content = box(self.no_tray, self.error, self.release, self.empty, self.columns, vertical=True, spacing=8, margin_top=4, margin_bottom=10, margin_start=10, margin_end=10)
        self.scroller = Gtk.ScrolledWindow(child=self.content, hscrollbar_policy=Gtk.PolicyType.NEVER, propagate_natural_height=True)
        view = Adw.ToolbarView(content=self.scroller)
        view.add_top_bar(header)
        self.set_content(view)
        self.show_release()
        self.rebuild()

    def show_release(self):
        news = self.app.releases.news
        self.release_text.set_text(f"Version {news} is out")
        self.release.set_visible(bool(news))

    def rebuild(self):
        """After the machine list or its order changed."""
        while child := self.columns.get_first_child():
            self.columns.remove(child)
        store = self.app.store
        self.error.set_text(store.error or "")
        self.error.set_visible(bool(store.error))
        self.empty.set_visible(not store.hosts and not store.error)
        n = columns(len(store.hosts), store.settings) if store.hosts else 0
        stacks = [box(vertical=True, spacing=8, width_request=400, hexpand=True) for _ in range(n)]
        for s in stacks:
            self.columns.append(s)
        self.cards = {}
        place = card_columns([h.config.name in store.settings["panelCollapsed"] for h in store.hosts], n)
        for i, h in enumerate(store.hosts):
            self.cards[h] = Card(h, self.app)
            self.cards[h].refresh()
            stacks[place[i]].append(self.cards[h])
        self.fit()

    def refresh(self, host=None):
        for c in [self.cards[host]] if host in self.cards else self.cards.values():
            c.refresh()

    def fit(self):
        """The window follows its content, up to the height of the smallest screen."""
        monitors = Gdk.Display.get_default().get_monitors()
        screen = min((monitors.get_item(i).get_geometry().height for i in range(monitors.get_n_items())), default=900)
        self.scroller.set_max_content_height(max(300, screen - 200))


class AlertWindow(Adw.Window):
    """The app's own alert, for when the desktop's notifications are off. Stays until dismissed."""

    def __init__(self):
        super().__init__(title="Outpost Monitor", default_width=340, resizable=False, hide_on_close=True)
        self.items = []

    def add(self, title, body, at):
        self.items = [(title, body, at)] + self.items[:3]
        lines = []
        for t, b, when in self.items:
            lines.append(box(label(t, "heading", wrap=True, hexpand=True), label(when, "dim-label", "numeric")))
            if b:
                lines.append(label(b, "dim-label", wrap=True))
        dismiss = Gtk.Button(label="Dismiss", margin_top=6)
        dismiss.connect("clicked", lambda _: self.close())
        view = Adw.ToolbarView(content=box(*lines, dismiss, vertical=True, margin_start=14, margin_end=14, margin_bottom=14))
        view.add_top_bar(Adw.HeaderBar())
        self.set_content(view)
        self.present()

    def do_close_request(self):
        self.items = []
        self.set_visible(False)
        return True
