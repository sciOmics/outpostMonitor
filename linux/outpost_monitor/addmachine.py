# SPDX-License-Identifier: GPL-3.0-or-later
"""The Add machine window. Mirrors AddMachine.swift."""
import os
import shlex
import threading

from gi.repository import Adw, Gtk

from .monitor import DENIED, LIVE, OFFLINE, HostMonitor
from .newmachine import KINDS, NewMachine, UseTerminal, fetch_key, save_key
from .panel import box, label, switch
from .view import bytes_text, duration

# Attribute of NewMachine, title, hint.
FIELDS = {
    "ssh": [("address", "Address", "server.example.com, or a name from ~/.ssh/config"), ("user", "User", "same as on this computer"),
            ("port", "Port", "22"), ("key", "Key file", "optional, such as ~/.ssh/id_ed25519")],
    "synology": [("address", "Address", "192.168.1.10"), ("login_user", "Username", ""),
                 ("login_auth", "Authentication password (SHA)", None), ("login_priv", "Privacy password (AES)", None)],
    "local": []}
NOTES = {
    "ssh": "Outpost Monitor logs in with your SSH key, only reads, and installs nothing there.",
    "synology": "Turn on SNMPv3 in DSM first: Control Panel → Terminal & SNMP → SNMP, with SHA and AES. The login is saved in this computer's keyring.",
    "local": "Read directly, without SSH."}


class AddMachine(Adw.Window):
    def __init__(self, app, parent):
        super().__init__(application=app, title="Add Machine", default_width=520, resizable=False, transient_for=parent)
        self.app, self.new = app, NewMachine()
        self.test = self.cancel_timer = None
        self.attempt = 0  # goes up when an answer that is still on its way no longer matters
        self.busy = False
        self.fields, self.result = box(vertical=True), box(vertical=True)
        self.problem = label("", "dim-label", wrap=True, hexpand=True)
        self.error = label("", "error", wrap=True, visible=False)
        self.try_button = Gtk.Button(label="Test connection", valign=Gtk.Align.CENTER)
        self.try_button.connect("clicked", lambda _: self.run())
        self.add_button = Gtk.Button(label="Add", css_classes=["suggested-action"], valign=Gtk.Align.CENTER)
        self.add_button.connect("clicked", lambda _: self.add())
        kinds = switch(KINDS, "ssh", self._kind)
        kinds.set_halign(Gtk.Align.CENTER)
        view = Adw.ToolbarView(content=box(kinds, self.fields, self.result, self.error, box(self.problem, self.try_button, self.add_button),
                                           vertical=True, spacing=12, margin_top=6, margin_bottom=16, margin_start=16, margin_end=16))
        view.add_top_bar(Adw.HeaderBar())
        self.set_content(view)
        self.set_default_widget(self.add_button)
        self.connect("close-request", lambda _: self.stop() or False)
        self._kind("ssh")

    def _kind(self, kind):
        self.new.kind = kind
        if kind == "local" and not self.new.name:
            self.new.name = "This computer"
        while child := self.fields.get_first_child():
            self.fields.remove(child)
        grid = Gtk.Grid(column_spacing=8, row_spacing=6)
        for y, (what, title, hint) in enumerate([("name", "Name", "Desktop"), *FIELDS[kind]]):
            entry = Gtk.PasswordEntry(show_peek_icon=True) if hint is None else Gtk.Entry(placeholder_text=hint)
            entry.set_text(getattr(self.new, what))
            entry.set_hexpand(True)
            entry.update_property([Gtk.AccessibleProperty.LABEL], [title])
            entry.set_property("activates-default", True)
            entry.connect("changed", self._typed, what)
            grid.attach(label(title, x=1.0), 0, y, 1, 1)
            grid.attach(entry, 1, y, 1, 1)
        self.fields.append(grid)
        self.fields.append(label(NOTES[kind], "dim-label", wrap=True))
        self.show_result()

    def _typed(self, entry, what):
        setattr(self.new, what, entry.get_text())
        self.show_result()

    # Trying it

    def stop(self):
        self.attempt += 1
        self.busy = False
        if self.test:
            self.test.stop()
        if self.cancel_timer:
            self.cancel_timer()
        self.test = self.cancel_timer = None

    def show_result(self, *widgets, busy=False):
        """Ends the test that is running, and shows `widgets` in its place."""
        self.stop()
        self.busy = busy
        while child := self.result.get_first_child():
            self.result.remove(child)
        for w in widgets:
            self.result.append(w)
        self.error.set_visible(False)
        problem = self.new.problem([h.config for h in self.app.store.hosts])
        self.problem.set_text(problem if problem and (self.new.name or self.new.address) else "")
        self.try_button.set_sensitive(not problem and not busy)
        self.add_button.set_sensitive(not problem)

    def _connecting(self):
        self.show_result(box(Gtk.Spinner(spinning=True), label("Connecting…", "dim-label")), busy=True)

    def _outcome(self, icon, style, text):
        self.show_result(box(Gtk.Image(icon_name=icon, css_classes=[style], valign=Gtk.Align.START), label(text, wrap=True)))

    def _failed(self, text):
        self._outcome("dialog-error-symbolic", "error", text)

    def _command(self, command, why):
        copy = Gtk.Button(label="Copy", valign=Gtk.Align.CENTER)
        copy.connect("clicked", lambda _: self.get_clipboard().set(command))
        self.show_result(label(why, "dim-label", wrap=True), box(label(command, "monospace", wrap=True, selectable=True, hexpand=True), copy))

    def run(self):
        """Connects once, with what was typed. Nothing is saved."""
        self._connecting()
        mine, login = self.attempt, self.new.login
        # Not from inside the machine's own update.
        self.test = HostMonitor(self.new.config, self.app.loop, self.app.store.collector, lambda address: login,
                                lambda h: self.app.loop.post(lambda: self._check(h) if mine == self.attempt else None))
        self.cancel_timer = self.app.loop.later(25, lambda: self._failed("No answer after 25 seconds."))
        self.test.start()

    def _check(self, h):
        s, ssh = h.sample, self.new.config.ssh
        if h.status == LIVE and s:
            parts = [f"{s.cores} cores", f"{bytes_text(s.mem_total)} memory", f"{len(s.gpus)} GPU" if s.gpus else "", f"up {duration(s.uptime)}"]
            self._outcome("object-select-symbolic", "success", "It works: " + ", ".join(p for p in parts if p))
        elif h.status == DENIED and "IDENTIFICATION HAS CHANGED" in h.last_error:
            self._failed("This server's key is not the one this computer has saved. That happens after a reinstall, but it can also mean "
                         "something is intercepting the connection. Check before you go on.")
        elif h.status == DENIED and "Host key verification failed" in h.last_error:
            show = Gtk.Button(label="Show its key", halign=Gtk.Align.START)
            show.connect("clicked", lambda _: self._fetch())
            self.show_result(label("This computer has not connected to this server before.", "dim-label", wrap=True), show)
        elif h.status == DENIED and ssh:
            self._command("ssh-copy-id " + shlex.join(map(os.path.expanduser, ssh)),
                          "It answered, but did not accept your SSH key. Run this in a terminal to allow it, then test again. Keys that need a passphrase can't be used.")
        elif h.status in (DENIED, OFFLINE):
            self._failed(h.message)

    def _fetch(self):
        self._connecting()
        mine, ssh = self.attempt, self.new.config.ssh

        def show(key, elsewhere):
            if mine != self.attempt:
                return
            if elsewhere:
                self._command("ssh " + shlex.join(map(os.path.expanduser, ssh)),
                              "This machine is reached through another one. Connect once in a terminal and accept its key there, then test again.")
            elif key:
                trust = Gtk.Button(label="Trust this key and test again", halign=Gtk.Align.START)
                trust.connect("clicked", lambda _: self._trust(key))
                self.show_result(label("The server's key is:"), label(key.fingerprint, "monospace", wrap=True, selectable=True),
                                 label("To be sure it is your server, compare this with what it prints for: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub",
                                       "dim-label", wrap=True), trust)
            else:
                self._failed("Could not read the server's key.")

        def ask():
            key, elsewhere = None, False
            try:
                key = fetch_key(ssh)
            except UseTerminal:
                elsewhere = True
            self.app.loop.post(lambda: show(key, elsewhere))
        threading.Thread(target=ask, daemon=True).start()

    def _trust(self, key):
        try:
            save_key(key)
        except OSError as e:
            self._failed(f"Could not save the key: {e.strerror or e}")
            return
        self.run()

    # Keeping it

    def add(self):
        new, login = self.new.config, self.new.login
        if self.new.problem([h.config for h in self.app.store.hosts]):
            return
        self.show_result()
        self.add_button.set_sensitive(False)

        def done(error):
            error = error or self.app.store.add(new)
            if error:
                self.error.set_text(error)
                self.error.set_visible(True)
                self.add_button.set_sensitive(True)
            else:
                self.close()
        if login:
            # The keyring may ask to be unlocked first, so this must not hold up the window.
            threading.Thread(target=lambda: (lambda e: self.app.loop.post(lambda: done(e)))(self.app.save_login(new.snmp, login)), daemon=True).start()
        else:
            done(None)
