# SPDX-License-Identifier: GPL-3.0-or-later
"""Puts the tray icon, the panel, the machines and the alerts together."""
import json
import os
import sys
import tempfile
import threading
import time
from datetime import datetime

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk  # noqa: E402

from . import APP_ID, alerts, icon  # noqa: E402
from .addmachine import AddMachine  # noqa: E402
from .desktop import Loop, Notifier, OpenAtLogin, delete_login, load_login, on_wake, open_terminal, save_login  # noqa: E402
from .history import DAY, HistoryStore  # noqa: E402
from .machine import MachineWindow  # noqa: E402
from .monitor import HostMonitor  # noqa: E402
from .newmachine import terminal_command  # noqa: E402
from .options import Options  # noqa: E402
from .panel import CSS, AlertWindow, Panel  # noqa: E402
from .releases import PAGE, ReleaseChecker  # noqa: E402
from .snmp import Credentials  # noqa: E402
from .store import Store  # noqa: E402
from .tray import Tray  # noqa: E402
from .view import cells, in_top_bar, shown_range  # noqa: E402

HELP = """Usage: outpost-monitor [--background] [--test-alert] [--demo]
       outpost-monitor --snapshot <folder> [seconds] [--demo]

  --background   start without opening the panel, when there is a tray
  --test-alert   show an alert, as the Test button does
  --snapshot     save pictures of the panel, then quit
  --demo         show made-up machines"""


class App(Adw.Application):
    def __init__(self, program, snapshot=None, demo=False):
        flags = Gio.ApplicationFlags.HANDLES_COMMAND_LINE | (Gio.ApplicationFlags.NON_UNIQUE if snapshot else 0)
        super().__init__(application_id=APP_ID, flags=flags)
        self.snapshot, self.demo = snapshot, demo
        self.loop, self.save_login, self.at_login = Loop(), save_login, OpenAtLogin(program)
        self.panel = self.tray = self.store = self.alert_window = self.options = self.adding = None
        self.first_shown = 0  # how far the top bar is scrolled
        self.machines, self.expanded = {}, set()  # open windows by machine name, and expanded cards
        self.want_panel = False
        self.cancel_redraw, self.redrawn_at, self.redrawn_for = None, 0.0, {}
        self.has_tray = None  # not known yet

    def do_startup(self):
        Adw.Application.do_startup(self)
        css = Gtk.CssProvider()
        css.load_from_string(CSS)
        Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        for name, f in (("options", self.show_options), ("add", self.show_add), ("edit", self.edit), ("reload", self.reload), ("quit", self.leave)):
            action = Gio.SimpleAction.new(name, None)
            action.connect("activate", lambda *_, f=f: f())
            self.add_action(action)
        bus = self.get_dbus_connection() or Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.notifier = Notifier(bus, self.show_alert_window)
        testing = {}
        if self.snapshot:
            # Tests can use their own machine list and SNMP login instead of the real ones.
            login = os.environ.get("OUTPOST_SNMP")
            testing = {"hosts_path": os.environ.get("OUTPOST_CONFIG"), "folder": self.snapshot[0]}
            credentials = (lambda address: Credentials(**json.loads(login))) if login else load_login
        history = HistoryStore(os.path.join(GLib.get_user_state_dir(), "outpost-monitor", "history"))
        if self.demo:
            self.demo_folder = tempfile.TemporaryDirectory(prefix="outpost-demo-")
            history = HistoryStore(self.demo_folder.name)
        elif self.snapshot:
            history = None
        self.store = Store(self.loop, credentials if self.snapshot else load_login, self.changed, history=history, **testing)
        self.alerts = alerts.Alerts(self.store.settings, self.store.statuses, self.store.samples, Gio.NetworkMonitor.get_default().get_network_available,
                                    lambda: time.clock_gettime(time.CLOCK_BOOTTIME), self.notifier.send, self.store.log, self.store.show_problems)
        self.store.on_rename = self.renamed
        self.releases = ReleaseChecker(self.store.settings, self.loop, self.release_news)
        self.hold()
        if self.demo:
            from . import demo
            demo.history(history)
            self.store.hosts = demo.machines()
        else:
            self.store.reload()
        if self.snapshot:
            return
        self.tray = Tray(bus, "outpost-monitor", "Outpost Monitor", self.show_panel,
                         [("Open", self.show_panel), None, ("Reload", lambda _: self.reload()), ("Quit", lambda _: self.leave())], self.tray_found, self.scroll)
        self.changed(None)
        if not self.demo:
            GLib.timeout_add_seconds(alerts.INTERVAL, lambda: self.alerts.tick() or True)
            self.releases.tick()
            GLib.timeout_add_seconds(3600, lambda: self.releases.tick() or True)
        self.wake = on_wake(self.store.reconnect)
        self.prune()
        GLib.timeout_add_seconds(DAY, lambda: self.prune() or True)

    def prune(self):
        self.store.history.prune(self.store.settings["historyDays"])

    def do_command_line(self, line):
        args = line.get_arguments()[1:]
        if self.snapshot:
            self.show_panel()
            GLib.timeout_add(int(self.snapshot[1] * 1000), self.take_pictures)
        elif "--test-alert" in args:
            self.alerts.send_test()
        elif "--background" not in args or self.has_tray is False:
            self.show_panel()
        elif self.has_tray is None:
            self.want_panel = True  # decided in tray_found
        return 0

    def do_shutdown(self):
        if self.store:
            self.store.stop()
        if self.tray:
            self.tray.close()
        Adw.Application.do_shutdown(self)

    def leave(self):
        self.quit()

    # What the user sees

    def tray_found(self, found):
        self.has_tray = found
        if self.panel:
            self.panel.no_tray.set_visible(not found)
        # Without a tray there would be no sign that the app is running. At login the
        # tray may start a little after the app, so give it a moment.
        if self.want_panel and not found:
            self.loop.later(15, lambda: self.show_panel() if self.has_tray is False else None)
        self.want_panel = False

    def show_panel(self, token=None):
        if not self.panel:
            self.panel = Panel(self)
            self.panel.no_tray.set_visible(self.has_tray is False)
        else:
            self.panel.refresh()
        if token:
            self.panel.set_startup_id(token)
        self.panel.present()

    def changed(self, host):
        """A machine has news, or, without one, the list or the choices changed."""
        if self.panel and host is None:
            self.panel.rebuild()
        elif self.panel and self.panel.get_visible():
            self.panel.refresh(host)
        if self.options and self.options.get_visible():
            self.options.refresh()
        for name, w in self.machines.items():
            if host is None or name == host.config.name:
                w.refresh()
        if self.tray:
            # Machines report one after another, and the desktop has work with each new icon, so there is
            # one for every round. A machine that goes offline, or a changed setting, shows at once.
            news = host is None or self.redrawn_for.get(host) != host.status
            if news and self.cancel_redraw:
                self.cancel_redraw()
                self.cancel_redraw = None
            if not self.cancel_redraw:
                wait = 0 if news else self.redrawn_at + HostMonitor.every - time.monotonic()
                self.cancel_redraw = self.loop.later(max(0.1, wait), self.redraw_icon)

    def redraw_icon(self):
        self.cancel_redraw, self.redrawn_at = None, time.monotonic()
        self.redrawn_for = {h: h.status for h in self.store.hosts}
        self.tray.set_icon(icon.svg(cells(self.store.hosts, self.store.settings, self.first_shown), self.store.settings))

    def scroll(self, step):
        """Shows other machines in the top bar, when not all of them fit."""
        def start(first):
            return shown_range(len(in_top_bar(self.store.hosts, self.store.settings)), self.store.settings["menuBarMost"], first).start
        first = start(start(self.first_shown) + step)
        if first != self.first_shown:
            self.first_shown = first
            if self.cancel_redraw:
                self.cancel_redraw()
            self.redraw_icon()

    def show_alert_window(self, title, body):
        self.alert_window = self.alert_window or AlertWindow()
        self.alert_window.add(title, body, time.strftime("%H:%M"))

    def show_options(self):
        self.show_panel()
        self.options = Options(self, self.panel)
        self.options.present()

    def show_machine(self, name, tab=None):
        """`tab`: what it shows, also when it is open already. Without one, it stays on its tab."""
        if name not in self.machines:
            self.machines[name] = MachineWindow(self, name, tab)
        elif tab:
            self.machines[name].show_tab(tab)
        self.machines[name].present()

    def renamed(self, old, new):
        self.alerts.rename(old, new)
        if old in self.expanded:
            self.expanded = self.expanded - {old} | {new}
        if old in self.machines:
            if new in self.machines:
                self.machines[new].close()
            w = self.machines[new] = self.machines.pop(old)
            w.rename(new)

    def _choose(self, change, host=None):
        try:
            change()
        except OSError as e:
            self.store.error, host = f"Could not save: {e.strerror or e}", None
        self.changed(host)

    def dismiss(self, host, keys):
        """Hides messages until what they are about changes. None shows the hidden ones again."""
        name, settings = host.config.name, self.store.settings
        self._choose(lambda: settings.set_dismissed(name, {*settings.dismissed(name), *keys} if keys else ()), host)

    def collapse(self, host, on, everything=False):
        """Shows only the name of a machine, or of all of them, in the panel."""
        settings = self.store.settings
        names = {h.config.name for h in self.store.hosts} if everything else {host.config.name}
        now = set(settings["panelCollapsed"])
        self._choose(lambda: settings.set("panelCollapsed", sorted(now | names if on else now - names)))
        self.panel.cards[host].arrow.grab_focus()  # the cards were made anew

    def open_terminal(self, config):
        try:
            open_terminal(self.panel.get_display(), terminal_command(config.ssh))
        except GLib.Error as e:
            self.store.error = f"Could not open a terminal: {e.message}"
            self.changed(None)

    def release_news(self):
        if self.panel:
            self.panel.show_release()
        if self.options and self.options.get_visible():
            self.options.show_release()

    def skip_release(self):
        self._choose(self.releases.skip)
        self.release_news()

    def open_release(self, window):
        Gtk.UriLauncher.new(PAGE).launch(window, None, None)

    def machine_closed(self, name):
        self.machines.pop(name, None)

    def show_add(self):
        if not (self.adding and self.adding.get_visible()):
            self.show_panel()
            self.adding = AddMachine(self, self.options if self.options and self.options.get_visible() else self.panel)
        self.adding.present()

    def remove(self, host):
        address = self.store.remove(host)
        if address:
            threading.Thread(target=delete_login, args=(address,), daemon=True).start()

    def show_history_files(self):
        os.makedirs(self.store.history.root, exist_ok=True)
        Gtk.FileLauncher.new(Gio.File.new_for_path(self.store.history.root)).launch(self.options, None, None)

    def reload(self):
        self.store.reload()

    def edit(self):
        editor = Gio.AppInfo.get_default_for_type("text/plain", False)
        try:
            if not editor:
                raise GLib.Error("there is no text editor")
            editor.launch([Gio.File.new_for_path(self.store.hosts_path)], self.panel.get_display().get_app_launch_context())
        except GLib.Error as e:
            self.store.error = f"Could not open {self.store.hosts_path}: {e.message}"
            self.changed(None)

    # Pictures

    def take_pictures(self):
        folder = self.snapshot[0]
        settings = self.store.settings
        settings.set = settings.__setitem__  # do not save what is only for the pictures

        def save(name, window):
            s = Gtk.Snapshot()
            Gtk.WidgetPaintable.new(window).snapshot(s, window.get_width(), window.get_height())
            node = s.to_node()
            if not node:
                print(f"No {name}: nothing is drawn while the screen is locked")
                return
            window.get_renderer().render_texture(node, None).save_to_png(os.path.join(folder, name))
        save("panel.png", self.panel)
        for style, color in (("bars", "graph"), ("lines", "graph"), ("numbers", "load")):
            settings["menuBarStyle"], settings["menuBarColor"] = style, color
            with open(os.path.join(folder, f"icon-{style}.svg"), "wb") as f:
                f.write(icon.svg(cells(self.store.hosts, settings), settings))
        settings["menuBarMost"] = 2
        with open(os.path.join(folder, "icon-most.svg"), "wb") as f:
            f.write(icon.svg(cells(self.store.hosts, settings, 1), settings))
        for h in self.store.hosts:
            s = h.sample
            print(h.config.name, h.status, h.message, "readings", len(h.cpu_history), s and [
                s.cpu, s.mem_fraction, s.rx, [(v.name, v.read, v.write, v.busy) for v in s.volume_io], s.warnings], flush=True)
        settings["menuBarStyle"], settings["menuBarColor"] = "bars", "graph"
        self.show_options()
        name = self.store.hosts[0].config.name if self.store.hosts else None
        if name:
            self.show_machine(name)
            self.show_machine(name, "history")

        def night():
            """From 10 PM to 8 AM."""
            save("options.png", self.options)
            if name:
                w, now = self.machines[name], time.time()
                save("history.png", w)
                eight = datetime.now().replace(hour=8, minute=0, second=0, microsecond=0).timestamp()
                w.period.choose("custom", now)
                w.period.set_end(eight if eight < now else eight - 86400, now)
                w._move(w.period.set_start, w.period.end - 10 * 3600)
            self.loop.later(2, lambda: (name and save("history-night.png", self.machines[name]), self.quit()))
        self.loop.later(3, night)
        return False


def main(argv):
    args = argv[1:]
    if "--help" in args or "-h" in args:
        print(HELP)
        return 0
    snapshot = None
    if "--snapshot" in args:
        rest = [a for a in args[args.index("--snapshot") + 1:] if not a.startswith("--")]
        if not rest:
            print(HELP)
            return 2
        snapshot = os.path.abspath(rest[0]), float(rest[1]) if len(rest) > 1 else 10.0
    app = App(os.path.abspath(argv[0]), snapshot, "--demo" in args)
    try:
        from gi.repository import GLibUnix
        for sig in (2, 15):
            GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, sig, lambda: app.leave() or False)
    except (ImportError, AttributeError):
        pass
    return app.run([argv[0], *args])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
