# SPDX-License-Identifier: GPL-3.0-or-later
"""The Settings window. Mirrors Settings.swift."""
from gi.repository import Adw, Gdk, Gtk, Pango

from .view import COLORS, GRAPHS, LEVELS, PARTS, STYLES, available, color


class Options(Adw.Window):
    """A window of its own, because the panel is narrow when there are only a few machines."""

    def __init__(self, app, parent):
        super().__init__(title="Outpost Monitor Settings", default_width=660, default_height=720, transient_for=parent, destroy_with_parent=True)
        self.app, self.store, self.settings = app, app.store, app.store.settings
        page = Adw.PreferencesPage()
        self.toasts = Adw.ToastOverlay(child=page)
        view = Adw.ToolbarView(content=self.toasts)
        view.add_top_bar(Adw.HeaderBar())
        self.set_content(view)

        look = Adw.PreferencesGroup(title="Top bar")
        look.add(self._choice("Style", "menuBarStyle", {k: v[0] for k, v in STYLES.items()}))
        coloring = self._choice("Color", "menuBarColor", COLORS)
        coloring.connect("notify::selected", lambda *_: self.show_colors())
        look.add(coloring)
        self.look, self.colors = look, None
        self.show_colors()
        page.add(look)

        self.machines = Adw.PreferencesGroup(title="Machines", description="The top one is leftmost in the top bar. Click a column title to change it for every machine.")
        self.where = "bar"
        switch = Gtk.Box(css_classes=["linked"], valign=Gtk.Align.CENTER)
        first = None
        for key, title in (("bar", "Top bar"), ("panel", "Panel")):
            b = Gtk.ToggleButton(label=title, group=first, active=key == "bar")
            first = first or b
            b.connect("toggled", lambda b, k=key: b.get_active() and self.show_table(k))
            switch.append(b)
        self.machines.set_header_suffix(switch)
        self.table = None
        self.show_table("bar")
        page.add(self.machines)

        alerts = Adw.PreferencesGroup(title="Offline alerts")
        self.notify_row = Adw.SwitchRow(title="Notify me when a machine goes offline", active=self.settings["offlineAlerts"])
        self.notify_row.connect("notify::active", self._alerts_changed)
        test = Gtk.Button(label="Test", valign=Gtk.Align.CENTER)
        test.connect("clicked", lambda _: app.alerts.send_test())
        self.notify_row.add_suffix(test)
        alerts.add(self.notify_row)
        if not app.notifier.allowed():
            alerts.set_description("Notifications are off for this app, so alerts open in a window of their own. To change that: Settings > Notifications.")
        page.add(alerts)

        general = Adw.PreferencesGroup()
        login = Adw.SwitchRow(title="Open at login", active=app.at_login.on)
        login.connect("notify::active", self._login_changed)
        general.add(login)
        page.add(general)

    def _choice(self, title, key, names):
        row = Adw.ComboRow(title=title, model=Gtk.StringList.new(list(names.values())))
        keys = list(names)
        row.set_selected(keys.index(self.settings[key]) if self.settings[key] in keys else 0)
        row.connect("notify::selected", lambda r, _: self._changed(lambda: self.settings.set(key, keys[r.get_selected()])))
        return row

    def show_colors(self):
        """The colors of the chosen mode, each of which can be changed."""
        if self.colors:
            self.look.remove(self.colors)
            self.colors = None
        slots = {"graph": {g: v[1] for g, v in GRAPHS.items()},
                 "load": dict(zip(LEVELS, ("Normal", "From 75%", "From 90%")))}.get(self.settings["menuBarColor"])
        if not slots:
            return
        reset = Gtk.Button(label="Reset colors", valign=Gtk.Align.CENTER, hexpand=True, halign=Gtk.Align.END)

        def can_reset():
            reset.set_sensitive(any(s in self.settings["menuBarColors"] for s in slots))

        def chosen(button, _, slot):
            c = button.get_rgba()
            text = "#" + "".join(f"{round(v * 255):02X}" for v in (c.red, c.green, c.blue))
            self._changed(lambda: self.settings.set_color(slot, text))
            can_reset()

        def back(_):
            self._changed(lambda: [self.settings.set_color(s, None) for s in slots])
            self.show_colors()
        reset.connect("clicked", back)
        can_reset()
        row = Gtk.Box(spacing=12, margin_top=8, margin_bottom=8, margin_start=12, margin_end=12)
        for slot, name in slots.items():
            now = Gdk.RGBA()
            now.parse(color(slot, self.settings))
            dialog = Gtk.ColorDialog(title=name, with_alpha=False)
            button = Gtk.ColorDialogButton(dialog=dialog, rgba=now, valign=Gtk.Align.CENTER, tooltip_text=f"Color for {name}")
            button.connect("notify::rgba", chosen, slot)
            pair = Gtk.Box(spacing=4)
            pair.append(button)
            pair.append(Gtk.Label(label=name))
            row.append(pair)
        row.append(reset)
        self.colors = Adw.PreferencesRow(child=row, activatable=False, title="Colors")
        self.look.add(self.colors)

    def _changed(self, change):
        try:
            change()
        except OSError as e:
            self.toasts.add_toast(Adw.Toast(title=f"Could not save: {e.strerror or e}"))
        self.app.changed(None)

    def _alerts_changed(self, row, _):
        self._changed(lambda: self.settings.set("offlineAlerts", row.get_active()))
        self.show_table(self.where)

    def _login_changed(self, row, _):
        try:
            self.app.at_login.set(row.get_active())
        except OSError as e:
            self.toasts.add_toast(Adw.Toast(title=f"Could not change the login setting: {e.strerror or e}"))

    def _columns(self):
        """(short title, long title, applies to this machine?, is on?, switch it)"""
        s = self.settings
        if self.where == "bar":
            yield "Show", "Show in the top bar", lambda h: True, lambda n: n not in s["menuBarHidden"], lambda n, on: s.toggle("menuBarHidden", n, not on)
            for g, (title, short, _) in GRAPHS.items():
                yield (short, title, lambda h, g=g: h.sample is None or available(g, h.sample),
                       lambda n, g=g: s.shows_graph(g, n), lambda n, on, g=g: s.show_graph(g, n, on))
        else:
            for p, (title, short) in PARTS.items():
                yield (short, title, lambda h, p=p: h.sample is None or available(p, h.sample),
                       lambda n, p=p: s.shows_part(p, n), lambda n, on, p=p: s.show_part(p, n, on))
        yield "Alert", "Offline alerts", lambda h: True, lambda n: n not in s["offlineAlertsMuted"], lambda n, on: s.toggle("offlineAlertsMuted", n, not on)

    def _readings(self):
        """Which machines have which readings. Some need a moment, such as drive speeds."""
        return [(h, [applies(h) for _, _, applies, _, _ in self._columns()]) for h in self.store.hosts]

    def refresh(self):
        if self._readings() != self.shown:
            self.show_table(self.where)

    def show_table(self, where):
        self.where = where
        self.shown = self._readings()
        if self.table:
            self.machines.remove(self.table)
        grid = Gtk.Grid(column_spacing=6, row_spacing=2, margin_top=8, margin_bottom=8, margin_start=12, margin_end=12)
        hosts, alerts_on = self.store.hosts, self.settings["offlineAlerts"]
        for x, (short, title, applies, is_on, switch) in enumerate(self._columns(), 1):
            usable = alerts_on or short != "Alert"
            names = [h.config.name for h in hosts if applies(h)]
            top = Gtk.Button(label=short, tooltip_text=f"{title}: click to change it for every machine", css_classes=["flat", "caption"], sensitive=usable)
            top.connect("clicked", self._switch_column, names, is_on, switch)
            grid.attach(top, x, 0, 1, 1)
            for y, h in enumerate(hosts, 1):
                n = h.config.name
                if applies(h):
                    shown = self.where == "panel" or short in ("Show", "Alert") or n not in self.settings["menuBarHidden"]
                    w = Gtk.CheckButton(active=is_on(n), halign=Gtk.Align.CENTER, sensitive=usable and shown, tooltip_text=f"{title}: {n}")
                    w.connect("toggled", self._switch_one, n, switch, short == "Show")
                else:
                    w = Gtk.Label(label="–", css_classes=["dim-label"], tooltip_text=f"{n} has no reading for this")
                grid.attach(w, x, y, 1, 1)
        for y, h in enumerate(hosts, 1):
            grid.attach(Gtk.Label(label=h.config.name, xalign=0, hexpand=True, ellipsize=Pango.EllipsizeMode.END, tooltip_text=h.config.name), 0, y, 1, 1)
            arrows = Gtk.Box(halign=Gtk.Align.CENTER)
            for icon, step, text in (("go-up-symbolic", -1, "left"), ("go-down-symbolic", 1, "right")):
                b = Gtk.Button(icon_name=icon, css_classes=["flat"], sensitive=0 <= y - 1 + step < len(hosts), tooltip_text=f"Move {h.config.name} {text} in the top bar")
                b.connect("clicked", self._move, h, step)
                arrows.append(b)
            grid.attach(arrows, 20, y, 1, 1)
        self.table = Gtk.Frame(child=grid)
        self.machines.add(self.table)

    def _switch_one(self, button, name, switch, redraw):
        self._changed(lambda: switch(name, button.get_active()))
        if redraw:
            self.show_table(self.where)

    def _switch_column(self, _, names, is_on, switch):
        on = not all(is_on(n) for n in names)
        self._changed(lambda: [switch(n, on) for n in names])
        self.show_table(self.where)

    def _move(self, _, host, step):
        self.store.move(host, step)
        self.show_table(self.where)
