# SPDX-License-Identifier: GPL-3.0-or-later
"""The Settings window. Mirrors Settings.swift."""
from gi.repository import Adw, Gdk, Gtk, Pango

from .monitor import PACES
from .newmachine import rename_problem
from .panel import box, label, switch
from .problems import LIMITS
from .store import LONGEST_LABEL
from .view import CLICKS, COLORS, GRAPHS, LEVELS, NAME_HEAT, PARTS, PLACES, STYLES, available, color


class Options(Adw.Window):
    """A window of its own, because the panel is narrow when there are only a few machines."""

    def __init__(self, app, parent):
        super().__init__(title="Outpost Monitor Settings", default_width=720, default_height=780, transient_for=parent, destroy_with_parent=True)
        self.app, self.store, self.settings = app, app.store, app.store.settings
        page = Adw.PreferencesPage()
        self.toasts = Adw.ToastOverlay(child=page)
        view = Adw.ToolbarView(content=self.toasts)
        view.add_top_bar(Adw.HeaderBar())
        self.set_content(view)

        look = Adw.PreferencesGroup(title="Top bar")
        style = self._choice("Style", "menuBarStyle", {k: v[0] for k, v in STYLES.items()})
        look.add(style)
        place = self._choice("Names", "menuBarNamePlace", PLACES)
        look.add(place)

        def fits(*_):
            numbers = self.settings["menuBarStyle"] == "numbers"
            place.set_sensitive(not numbers)
            place.set_subtitle("Always beside numbers" if numbers else "")
        style.connect("notify::selected", fits)
        fits()
        naming = self._choice("Color names", "menuBarNameHeat", NAME_HEAT)
        look.add(naming)
        metric = self._choice("Color names by", "menuBarNameMetric", {k: v[0] for k, v in GRAPHS.items()})
        metric.set_subtitle("Orange from 75% and red from 90%, or near and at the alert limit for temperature")
        naming.connect("notify::selected", lambda *_: metric.set_visible(self.settings["menuBarNameHeat"] != "off"))
        metric.set_visible(self.settings["menuBarNameHeat"] != "off")
        look.add(metric)
        most = self._choice("Show at most", "menuBarMost", {0: "All machines", 1: "1 machine", **{n: f"{n} machines" for n in range(2, 11)}})
        most.set_subtitle("Scroll over them in the top bar to see the others")
        look.add(most)
        coloring = self._choice("Color", "menuBarColor", COLORS)
        coloring.connect("notify::selected", lambda *_: self.show_colors())
        look.add(coloring)
        self.look, self.colors = look, None
        self.show_colors()
        page.add(look)

        panel = Adw.PreferencesGroup(title="Panel")
        panel.add(self._choice("Layout", "panelColumns", {0: "Automatic", 1: "1 column", 2: "2 columns", 3: "3 columns"}))
        panel.add(self._choice("Clicking a machine", "panelClick", CLICKS))
        page.add(panel)

        self.machines = Adw.PreferencesGroup(title="Machines")
        self.machines.set_header_suffix(switch({"bar": "Top bar", "panel": "Panel", "alerts": "Alerts"}, "bar", self.show_table))
        self.buttons = box(margin_top=8)
        for text, action in ("Add machine…", "app.add"), ("Edit machine list", "app.edit"), ("Reload", "app.reload"):
            self.buttons.append(Gtk.Button(label=text, action_name=action))
        self.remove_button, self.rename_button = Gtk.MenuButton(label="Remove"), Gtk.MenuButton(label="Rename")
        self.buttons.insert_child_after(self.remove_button, self.buttons.get_first_child())
        self.buttons.insert_child_after(self.rename_button, self.buttons.get_first_child())
        self.table = None
        self.show_table("bar")
        page.add(self.machines)

        history = Adw.PreferencesGroup(title="History", description="One line a minute for each machine, as CSV files on this computer. Older ones are deleted once a day. The graph button in the panel shows them.")
        keep = self._choice("Keep readings and events for", "historyDays", {0: "Off", 7: "7 days", 30: "30 days", 90: "90 days"})
        files = Gtk.Button(label="Show files", valign=Gtk.Align.CENTER)
        files.connect("clicked", lambda _: app.show_history_files())
        keep.add_suffix(files)
        history.add(keep)
        page.add(history)

        general = Adw.PreferencesGroup(title="General")
        pace = self._choice("Update every", "updateEvery", {n: f"{n} seconds" for n in PACES}, app.store.pace_changed)
        pace.set_subtitle("Slower means less work for every computer")
        general.add(pace)
        login = Adw.SwitchRow(title="Open at login", active=app.at_login.on)
        login.connect("notify::active", self._login_changed)
        general.add(login)
        self.notify_row = Adw.SwitchRow(title="Send alerts", active=self.settings["offlineAlerts"])
        self.notify_row.connect("notify::active", self._alerts_changed)
        test = Gtk.Button(label="Test", valign=Gtk.Align.CENTER)
        test.connect("clicked", lambda _: app.alerts.send_test())
        self.notify_row.add_suffix(test)
        general.add(self.notify_row)
        self.release = Adw.SwitchRow(title="Check for new versions once a day", active=self.settings["checkForUpdates"])
        self.release.connect("notify::active", lambda r, _: self._changed(lambda: self.settings.set("checkForUpdates", r.get_active())) or app.releases.tick())
        self.whats_new = Gtk.Button(label="What’s new", valign=Gtk.Align.CENTER, tooltip_text="Opens GitHub in your browser")
        self.whats_new.connect("clicked", lambda _: app.open_release(self))
        self.check = Gtk.Button(label="Check now", valign=Gtk.Align.CENTER)
        self.check.connect("clicked", lambda _: app.releases.check())
        self.release.add_suffix(self.whats_new)
        self.release.add_suffix(self.check)
        self.show_release()
        general.add(self.release)
        if not app.notifier.allowed():
            general.set_description("Notifications are off for this app, so alerts open in a window of their own. To change that: Settings > Notifications.")
        page.add(general)

    def show_release(self):
        r = self.app.releases
        self.release.set_subtitle(f"This is version {r.current}. {r.status}".strip() + "\nAsks GitHub for the newest version number. Nothing is downloaded or "
                                  "installed, and nothing about your machines is sent.")
        self.whats_new.set_visible(bool(r.available))
        self.check.set_sensitive(not r.checking)

    def _choice(self, title, key, names, then=lambda: None):
        row = Adw.ComboRow(title=title, model=Gtk.StringList.new(list(names.values())))
        keys = list(names)
        row.set_selected(keys.index(self.settings[key]) if self.settings[key] in keys else 0)
        row.connect("notify::selected", lambda r, _: self._changed(lambda: (self.settings.set(key, keys[r.get_selected()]), then())))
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
        """Checkboxes as (short title, long title, applies to this machine?, is on?, switch it), and
        texts as (short title, long title, applies to this machine?, text field for this machine)."""
        s = self.settings

        def having(test):
            return lambda h: h.sample is None or bool(test(h.sample))
        if self.where == "bar":
            yield "Name", "Name in the top bar", having(lambda _: True), self._name_field
            yield "Show", "Show in the top bar", having(lambda _: True), lambda n: n not in s["menuBarHidden"], lambda n, on: s.toggle("menuBarHidden", n, not on)
            for g, (title, short, _) in GRAPHS.items():
                yield short, title, having(lambda r, g=g: available(g, r)), lambda n, g=g: s.shows_graph(g, n), lambda n, on, g=g: s.show_graph(g, n, on)
        elif self.where == "panel":
            for p, (title, short) in PARTS.items():
                yield short, title, having(lambda r, p=p: available(p, r)), lambda n, p=p: s.shows_part(p, n), lambda n, on, p=p: s.show_part(p, n, on)
        else:
            for key, short, title, test in (("offlineAlertsMuted", "Offline", "Offline alerts", lambda _: True),
                                            ("healthAlertsMuted", "Health", "Alerts about drives, containers and services",
                                             lambda r: r.arrays or r.drives or r.containers or r.upkeep and r.upkeep.failed is not None)):
                yield short, title, having(test), lambda n, k=key: n not in s[k], lambda n, on, k=key: s.toggle(k, n, not on)
            for limit in LIMITS:
                yield limit.short, limit.title, having(limit.values), lambda n, k=limit: self._limit_field(k, n)

    def _name_field(self, n):
        own = self.settings["menuBarLabels"].get(n)
        w = Gtk.Entry(text=own if isinstance(own, str) else "", placeholder_text=n[:1], width_chars=8, max_width_chars=8, max_length=LONGEST_LABEL)
        w.connect("changed", lambda w: self._changed(lambda: self.settings.set_label(n, w.get_text())))
        return w

    def _limit_field(self, limit, n):
        """Empty and 0 both mean off."""
        now = self.settings.limit(limit, n)
        w = Gtk.Entry(text=str(now) if now else "", placeholder_text="off", xalign=1, width_chars=4, max_width_chars=4, max_length=3, input_purpose=Gtk.InputPurpose.DIGITS)

        def typed(w):
            text = w.get_text()
            digits = "".join(c for c in text if c in "0123456789")
            if digits != text:
                w.set_css_classes(["error"])  # not a number: the limit stays as it was
                return
            w.set_css_classes([])
            self._changed(lambda: self.settings.set_limit(limit, n, min(150, int(digits or 0))))
        w.connect("changed", typed)
        return w

    def _readings(self):
        """Which machines have which readings. Some need a moment, such as drive speeds."""
        return [(h, [c[2](h) for c in self._columns()]) for h in self.store.hosts]

    def refresh(self):
        if self._readings() != self.shown:
            self.show_table(self.where)

    def show_table(self, where):
        self.where = where
        self.shown = self._readings()
        if self.table:
            self.machines.remove(self.table)
            self.machines.remove(self.buttons)
        self.machines.set_description({
            "bar": "The top one is leftmost in the top bar. Click a column title to change it for every machine.",
            "panel": "Click a column title to change it for every machine.",
            "alerts": "Temperatures and memory must stay at the limit for 3 minutes, disks for one. Clear a limit to switch it off. Health covers RAID, NAS drives, containers and services that fail."}[where])
        hosts = self.store.hosts
        grid = Gtk.Grid(column_spacing=6, row_spacing=2, margin_top=8, margin_bottom=8, margin_start=12, margin_end=12,
                        sensitive=where != "alerts" or self.settings["offlineAlerts"])
        for x, (short, title, applies, *how) in enumerate(self._columns(), 1):
            if len(how) == 2:
                top = Gtk.Button(label=short, tooltip_text=f"{title}: click to change it for every machine", css_classes=["flat", "caption"])
                top.connect("clicked", self._switch_column, [h.config.name for h in hosts if applies(h)], *how)
            else:
                top = Gtk.Label(label=short, tooltip_text=title, css_classes=["caption"])
            grid.attach(top, x, 0, 1, 1)
            for y, h in enumerate(hosts, 1):
                n = h.config.name
                if not applies(h):
                    w = Gtk.Label(label="–", css_classes=["dim-label"], tooltip_text=f"{n} has no reading for this")
                elif len(how) == 2:
                    is_on, change = how
                    shown = where != "bar" or short == "Show" or n not in self.settings["menuBarHidden"]
                    w = Gtk.CheckButton(active=is_on(n), sensitive=shown, tooltip_text=f"{title}: {n}")
                    w.connect("toggled", self._switch_one, n, change, short == "Show")
                else:
                    w = how[0](n)
                    w.update_property([Gtk.AccessibleProperty.LABEL], [f"{title}: {n}"])
                w.set_halign(Gtk.Align.CENTER)
                grid.attach(w, x, y, 1, 1)
        for y, h in enumerate(hosts, 1):
            grid.attach(Gtk.Label(label=h.config.name, xalign=0, hexpand=True, ellipsize=Pango.EllipsizeMode.END, tooltip_text=h.config.name), 0, y, 1, 1)
            arrows = Gtk.Box(halign=Gtk.Align.CENTER)
            for icon, step, text in (("go-up-symbolic", -1, "left"), ("go-down-symbolic", 1, "right")):
                b = Gtk.Button(icon_name=icon, css_classes=["flat"], sensitive=0 <= y - 1 + step < len(hosts), tooltip_text=f"Move {h.config.name} {text} in the top bar")
                b.connect("clicked", self._move, h, step)
                arrows.append(b)
            grid.attach(arrows, 20, y, 1, 1)
        self.table = Gtk.Frame(child=grid, visible=bool(hosts))
        self.machines.add(self.table)
        self.machines.add(self.buttons)
        for button, act in (self.remove_button, self._remove), (self.rename_button, self._rename):
            choices = box(vertical=True, spacing=0)
            for h in hosts:
                b = Gtk.Button(label=h.config.name + "…", css_classes=["flat"])
                b.connect("clicked", act, h)
                choices.append(b)
            button.set_popover(Gtk.Popover(child=choices))
            button.set_sensitive(bool(hosts))

    def _rename(self, _, host):
        self.rename_button.popdown()
        old, taken = host.config.name, [h.config.name for h in self.store.hosts]
        field, problem = Gtk.Entry(text=old, activates_default=True), label("", "error", "caption", wrap=True)
        ask = Adw.AlertDialog(heading=f"Rename {old}", extra_child=box(field, problem, vertical=True),
                              body="Its settings and history move to the new name. If there is history under that name already, both are kept.")
        ask.add_response("cancel", "Cancel")
        ask.add_response("rename", "Rename")
        ask.set_response_appearance("rename", Adw.ResponseAppearance.SUGGESTED)
        ask.set_default_response("rename")

        def typed(_):
            wrong = rename_problem(old, field.get_text(), taken)
            problem.set_text(wrong or "")
            ask.set_response_enabled("rename", not wrong)

        def answered(_, answer):
            error = self.store.rename(host, field.get_text()) if answer == "rename" else None
            if error:
                self.toasts.add_toast(Adw.Toast(title=error, use_markup=False))
            self.show_table(self.where)
        field.connect("changed", typed)
        ask.connect("response", answered)
        ask.set_focus(field)
        ask.present(self)

    def _remove(self, _, host):
        self.remove_button.popdown()
        name = host.config.name
        ask = Adw.AlertDialog(heading=f"Remove {name} from Outpost Monitor?", body="Nothing changes on the machine itself."
                              + (" Its SNMP login is deleted from this computer's keyring." if host.config.snmp is not None else "")
                              + " Its saved history stays on this computer until it expires.")
        ask.add_response("cancel", "Cancel")
        ask.add_response("remove", "Remove")
        ask.set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)
        ask.connect("response", lambda _, answer: self.app.remove(host) if answer == "remove" else None)
        ask.present(self)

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
