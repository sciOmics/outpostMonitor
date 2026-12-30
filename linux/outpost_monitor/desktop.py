# SPDX-License-Identifier: GPL-3.0-or-later
"""The desktop's own services: main loop, keyring, notifications, sleep, and opening at login."""
import json
import os
import shlex
import re

import gi

gi.require_version("Secret", "1")
from gi.repository import Gio, GLib, Secret  # noqa: E402

from . import APP_ID  # noqa: E402
from .snmp import Credentials  # noqa: E402


class Loop:
    def post(self, f):
        def once():
            f()
            return GLib.SOURCE_REMOVE
        GLib.idle_add(once)

    def later(self, seconds, f):
        source = 0

        def once():
            nonlocal source
            source = 0
            f()
            return GLib.SOURCE_REMOVE

        def cancel():
            if source:
                GLib.source_remove(source)
        source = GLib.timeout_add(int(seconds * 1000), once)
        return cancel


# SNMP details live in the desktop's keyring, never in hosts.json.
_SCHEMA = Secret.Schema.new(APP_ID + ".SNMP", Secret.SchemaFlags.NONE, {"address": Secret.SchemaAttributeType.STRING})


def load_login(address):
    """May wait for the user to unlock the keyring, so call it from a thread."""
    try:
        found = Secret.password_lookup_sync(_SCHEMA, {"address": address}, None)
    except GLib.Error as e:
        raise OSError(f"Could not read the keyring: {e.message}") from None
    try:
        d = json.loads(found) if found else None
        return Credentials(d["user"], d["auth"], d["priv"]) if d else None
    except (ValueError, KeyError, TypeError):
        return None


def save_login(address, login):
    """Returns an error text, or None. May wait for the user, like load_login."""
    try:
        saved = Secret.password_store_sync(_SCHEMA, {"address": address}, Secret.COLLECTION_DEFAULT,
                                           f"Outpost SNMP: {address}", json.dumps(vars(login)), None)
        return None if saved else "The keyring did not save the login."
    except GLib.Error as e:
        return f"Could not save to the keyring: {e.message}"


def delete_login(address):
    try:
        Secret.password_clear_sync(_SCHEMA, {"address": address}, None)
    except GLib.Error:
        pass  # it stays in the keyring, where only the user can read it


class Notifier:
    """Sends notifications, and hands them to `fallback(title, body)` when the desktop will not show them."""

    def __init__(self, bus, fallback):
        self.bus, self.fallback = bus, fallback

    def allowed(self):
        """Whether notifications of this app are switched on in GNOME's settings."""
        source = Gio.SettingsSchemaSource.get_default()
        schema = source and source.lookup("org.gnome.desktop.notifications.application", True)
        if not schema:
            return True
        name = re.sub(r"-+", "-", re.sub(r"[^a-z0-9-]", "-", APP_ID.lower()))
        return Gio.Settings.new_full(schema, None, f"/org/gnome/desktop/notifications/application/{name}/").get_boolean("enable")

    def send(self, title, body):
        if not self.allowed():
            self.fallback(title, body)
            return
        hints = {"desktop-entry": GLib.Variant("s", APP_ID), "urgency": GLib.Variant("y", 1),
                 "sound-name": GLib.Variant("s", "message-new-instant")}
        args = GLib.Variant("(susssasa{sv}i)", ("Outpost Monitor", 0, APP_ID, title, GLib.markup_escape_text(body), [], hints, -1))

        def sent(bus, result):
            try:
                bus.call_finish(result)
            except GLib.Error:
                self.fallback(title, body)
        self.bus.call("org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
                      "Notify", args, None, Gio.DBusCallFlags.NONE, 10_000, None, sent)


TERMINALS = ("xdg-terminal-exec",), ("gnome-terminal", "--"), ("x-terminal-emulator", "-e")


def open_terminal(display, command):
    """Runs `command`, a list, in the terminal app the user has chosen. Raises GLib.Error."""
    start = next((t for t in TERMINALS if GLib.find_program_in_path(t[0])), None)
    if not start:
        raise GLib.Error("there is no terminal app")
    # As in a .desktop file, where "%" has a meaning of its own.
    line = shlex.join([*start, *command]).replace("%", "%%")
    context = display.get_app_launch_context()
    context.unsetenv("GSK_RENDERER")  # that is for this app only
    Gio.AppInfo.create_from_commandline(line, "Terminal", Gio.AppInfoCreateFlags.SUPPORTS_STARTUP_NOTIFICATION).launch([], context)


def on_wake(f):
    """Calls `f` after the computer wakes up. Returns what keeps the subscription alive, or None."""
    try:
        bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    except GLib.Error:
        return None
    bus.signal_subscribe("org.freedesktop.login1", "org.freedesktop.login1.Manager", "PrepareForSleep", "/org/freedesktop/login1",
                         None, Gio.DBusSignalFlags.NONE, lambda *a: None if a[5].unpack()[0] else f())
    return bus


class OpenAtLogin:
    def __init__(self, program):
        self.program = program
        self.path = os.path.join(GLib.get_user_config_dir(), "autostart", APP_ID + ".desktop")

    @property
    def on(self):
        return os.path.exists(self.path)

    def set(self, on):
        if on:
            quoted = re.sub(r'(["`$\\])', r"\\\1", self.program).replace("\\", "\\\\").replace("%", "%%")
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            with open(self.path, "w", encoding="utf-8") as f:
                f.write(f'[Desktop Entry]\nType=Application\nName=Outpost Monitor\nIcon={APP_ID}\nExec="{quoted}" --background\n')
        elif self.on:
            os.unlink(self.path)
