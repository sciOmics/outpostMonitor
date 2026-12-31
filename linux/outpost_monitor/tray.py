# SPDX-License-Identifier: GPL-3.0-or-later
"""The icon in the top bar: a StatusNotifierItem with a small menu, spoken directly over D-Bus.
The usual library for this, libayatana-appindicator, needs GTK 3 and cannot share a program with GTK 4.

On Ubuntu a single click opens the menu and a double click opens the panel; the shell's
AppIndicators extension decides that, not this app."""
import os
import time

from gi.repository import Gio, GLib

WATCHER = "org.kde.StatusNotifierWatcher"
ITEM_PATH, MENU_PATH = "/StatusNotifierItem", "/StatusNotifierItem/Menu"
XML = """<node>
<interface name="org.kde.StatusNotifierItem">
  <property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/>
  <property name="Title" type="s" access="read"/><property name="Status" type="s" access="read"/>
  <property name="IconName" type="s" access="read"/><property name="IconAccessibleDesc" type="s" access="read"/>
  <property name="ItemIsMenu" type="b" access="read"/><property name="Menu" type="o" access="read"/>
  <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
  <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
  <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
  <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
  <method name="ProvideXdgActivationToken"><arg type="s" direction="in"/></method>
  <signal name="NewIcon"/>
</interface>
<interface name="com.canonical.dbusmenu">
  <property name="Version" type="u" access="read"/><property name="TextDirection" type="s" access="read"/>
  <property name="Status" type="s" access="read"/><property name="IconThemePath" type="as" access="read"/>
  <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
    <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
  <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/><arg type="a(ia{sv})" direction="out"/></method>
  <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
  <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="u" direction="in"/></method>
  <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
  <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
  <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/></method>
</interface>
</node>"""


class Tray:
    def __init__(self, bus, name, title, activate, items, on_available, on_scroll=lambda step: None):
        """`activate(token)` opens the panel; the token lets its window come to the front.
        `items`: the menu, as (label, action(token)) pairs, or None for a line between them.
        `on_available(bool)`: whether the desktop shows tray icons at all.
        `on_scroll(step)`: 1 for the next machine, -1 for the one before."""
        self.bus, self.activate, self.on_available, self.on_scroll, self.scrolled_at = bus, activate, on_available, on_scroll, 0
        self.items = {i: item for i, item in enumerate(items, 1)}
        self.token, self.shown, self.number = None, None, 0
        folder = os.path.join(GLib.get_user_runtime_dir(), name)
        os.makedirs(folder, mode=0o700, exist_ok=True)
        # Two files in turn: the desktop reloads the icon only when its name changes.
        self.files = [os.path.join(folder, f"icon-{os.getpid()}-{i}.svg") for i in (0, 1)]
        self.item = {"Category": ("s", "SystemServices"), "Id": ("s", name), "Title": ("s", title), "Status": ("s", "Active"),
                     "IconName": ("s", ""), "IconAccessibleDesc": ("s", title), "ItemIsMenu": ("b", False), "Menu": ("o", MENU_PATH)}
        self.menu = {"Version": ("u", 3), "TextDirection": ("s", "ltr"), "Status": ("s", "normal"), "IconThemePath": ("as", [])}
        node = Gio.DBusNodeInfo.new_for_xml(XML)
        self.registered = [
            bus.register_object(path, node.lookup_interface(interface), self._call, lambda *a, v=values: GLib.Variant(*v[a[4]]), None)
            for path, interface, values in ((ITEM_PATH, "org.kde.StatusNotifierItem", self.item), (MENU_PATH, "com.canonical.dbusmenu", self.menu))]
        self.watch = Gio.bus_watch_name_on_connection(bus, WATCHER, Gio.BusNameWatcherFlags.NONE,
                                                      lambda *a: self._register(), lambda *a: on_available(False))

    def _register(self):
        def done(bus, result):
            try:
                bus.call_finish(result)
                self.on_available(True)
            except GLib.Error:
                self.on_available(False)
        self.bus.call(WATCHER, "/StatusNotifierWatcher", WATCHER, "RegisterStatusNotifierItem",
                      GLib.Variant("(s)", (self.bus.get_unique_name(),)), None, Gio.DBusCallFlags.NONE, -1, None, done)

    def set_icon(self, svg):
        if svg == self.shown:
            return
        self.shown, self.number = svg, 1 - self.number
        path = self.files[self.number]
        with open(path + ".new", "wb") as f:
            f.write(svg)
        os.replace(path + ".new", path)
        self.item["IconName"] = ("s", path)
        self.bus.emit_signal(None, ITEM_PATH, "org.kde.StatusNotifierItem", "NewIcon", None)

    def close(self):
        Gio.bus_unwatch_name(self.watch)
        for r in self.registered:
            self.bus.unregister_object(r)
        for path in self.files:
            if os.path.exists(path):
                os.unlink(path)

    def _properties(self, i):
        if i == 0:
            return {"children-display": GLib.Variant("s", "submenu")}
        item = self.items[i]
        return {"label": GLib.Variant("s", item[0])} if item else {"type": GLib.Variant("s", "separator")}

    def _clicked(self, i, event):
        if event == "clicked" and self.items.get(i):
            self.items[i][1](self._take_token())

    def _take_token(self):
        token, self.token = self.token, None
        return token

    def _call(self, bus, sender, path, interface, method, args, invocation):
        args, reply = args.unpack(), None
        known = [i for i in range(len(self.items) + 1)]
        match method:
            case "ProvideXdgActivationToken":
                self.token = args[0]
            case "Activate" | "SecondaryActivate":
                self.activate(self._take_token())
            case "Scroll":
                # GNOME rounds down, so a slow trackpad sends 0 for a little down or right, and -1 for a little up or left.
                # It sends many of them, but a wheel only one for each notch.
                if time.monotonic() - self.scrolled_at > 0.1:
                    self.scrolled_at = time.monotonic()
                    self.on_scroll(-1 if args[0] < 0 else 1)
            case "GetLayout":
                i = args[0] if args[0] in known else 0
                children = [GLib.Variant("(ia{sv}av)", (n, self._properties(n), [])) for n in self.items] if i == 0 and args[1] != 0 else []
                reply = GLib.Variant("(u(ia{sv}av))", (1, (i, self._properties(i), children)))
            case "GetGroupProperties":
                reply = GLib.Variant("(a(ia{sv}))", ([(i, self._properties(i)) for i in args[0] or known if i in known],))
            case "GetProperty":
                value = self._properties(args[0]).get(args[1]) if args[0] in known else None
                reply = GLib.Variant("(v)", (value or GLib.Variant("s", ""),))
            case "Event":
                self._clicked(args[0], args[1])
            case "EventGroup":
                for i, event, *_ in args[0]:
                    self._clicked(i, event)
                reply = GLib.Variant("(ai)", ([i for i, *_ in args[0] if i not in known],))
            case "AboutToShow":
                reply = GLib.Variant("(b)", (False,))
            case "AboutToShowGroup":
                reply = GLib.Variant("(aiai)", ([], []))
        invocation.return_value(reply)
