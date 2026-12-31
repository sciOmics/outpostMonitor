# SPDX-License-Identifier: GPL-3.0-or-later
"""The machine list and the user's choices, both in ~/.config/outpost-monitor."""
import copy
import json
import os
import shutil
import tempfile
from dataclasses import replace

from . import resource
from .model import adding, parse_hosts, removing, renaming, reordered
from .monitor import DENIED, LIVE, NEEDS_SETUP, PACES, HostMonitor
from .newmachine import rename_problem

FOLDER = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "outpost-monitor")
# The same choices, under the same names, as the macOS app keeps. menuBarGraphs is for machines without
# an entry in menuBarMachineGraphs; panelHidden lists the parts left out of each machine's card;
# panelCollapsed: machines of which it shows only the name; dismissedMessages: the `keys` of Message, by machine;
# panelColumns 0 is automatic; historyDays 0 is off; alertLimits holds those that differ from the usual ones;
# updateEvery: seconds between readings; the last four are for ReleaseChecker.
DEFAULTS = {"menuBarColor": "mono", "menuBarColors": {}, "menuBarStyle": "bars", "menuBarGraphs": ["cpu", "memory", "disk"],
            "menuBarHidden": [], "menuBarMost": 0, "menuBarMachineGraphs": {}, "panelHidden": {},
            "menuBarNamePlace": "beside", "menuBarNameHeat": "off", "menuBarNameMetric": "temperature", "menuBarLabels": {}, "panelClick": "window", "panelColumns": 0,
            "panelCollapsed": [], "dismissedMessages": {},
            "offlineAlerts": True, "offlineAlertsMuted": [], "healthAlertsMuted": [], "alertLimits": {}, "historyDays": 30, "updateEvery": 2,
            "checkForUpdates": False, "updateCheckedAt": 0, "updateFound": "", "updateSkipped": ""}
LONGEST_LABEL = 12


def write_atomically(path, text):
    path = os.path.realpath(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        if os.path.exists(path):
            shutil.copymode(path, temporary)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


class Settings(dict):
    """Choices remembered between launches. Unknown or damaged entries fall back to the defaults."""

    def __init__(self, path):
        self.path = path
        try:
            with open(path, encoding="utf-8") as f:
                saved = json.load(f)
        except (OSError, ValueError):
            saved = {}
        saved = saved if isinstance(saved, dict) else {}
        super().__init__({k: saved[k] if isinstance(saved.get(k), type(v)) else copy.copy(v) for k, v in DEFAULTS.items()})

    def set(self, key, value):
        self[key] = value
        self.save()

    def save(self):
        write_atomically(self.path, json.dumps(self, indent=2, ensure_ascii=False) + "\n")

    def toggle(self, key, item, on):
        """Adds `item` to, or removes it from, the list stored under `key`."""
        self.set(key, [x for x in self[key] if x != item] + ([item] if on else []))

    def set_color(self, slot, text):
        """`text` is "#RRGGBB", or None for the usual color."""
        self.set("menuBarColors", {k: v for k, v in self["menuBarColors"].items() if k != slot} | ({slot: text} if text else {}))

    def label(self, machine):
        """The machine's name in the top bar: the one chosen, or its initial."""
        own = self["menuBarLabels"].get(machine)
        return (own.strip()[:LONGEST_LABEL] if isinstance(own, str) else "") or machine[:1]

    def set_label(self, machine, text):
        self.set("menuBarLabels", {k: v for k, v in self["menuBarLabels"].items() if k != machine} | ({machine: text} if text.strip() else {}))

    def limit(self, limit, machine):
        own = self["alertLimits"].get(machine)
        v = own.get(limit.key) if isinstance(own, dict) else None
        return v if isinstance(v, int) else limit.usual

    def set_limit(self, limit, machine, value):
        own = self["alertLimits"].get(machine)
        self.set("alertLimits", {**self["alertLimits"], machine: {**(own if isinstance(own, dict) else {}), limit.key: value}})

    def dismissed(self, machine):
        return self._of("dismissedMessages", machine, [])

    def set_dismissed(self, machine, keys):
        self.set("dismissedMessages", {k: v for k, v in self["dismissedMessages"].items() if k != machine} | ({machine: sorted(keys)} if keys else {}))

    def rename(self, old, new):
        """Gives one machine's choices to another name. What was chosen earlier for a machine of that
        name is kept where this one has no choice of its own."""
        for key, usual in DEFAULTS.items():
            if key in ("menuBarGraphs", "menuBarColors"):
                continue  # these are not about machines
            now = self[key]
            if isinstance(usual, dict) and old in now:
                self[key] = {k: v for k, v in now.items() if k not in (old, new)} | {new: now[old]}
            elif isinstance(usual, list) and old in now:
                self[key] = [x for x in now if x not in (old, new)] + [new]
        self.save()

    def _of(self, key, machine, usual):
        chosen = self[key].get(machine)
        return chosen if isinstance(chosen, list) else usual

    def shows_graph(self, graph, machine):
        return graph in self._of("menuBarMachineGraphs", machine, self["menuBarGraphs"])

    def shows_part(self, part, machine):
        return part not in self._of("panelHidden", machine, [])

    def show_graph(self, graph, machine, on):
        now = [g for g in self._of("menuBarMachineGraphs", machine, self["menuBarGraphs"]) if g != graph]
        self.set("menuBarMachineGraphs", {**self["menuBarMachineGraphs"], machine: now + ([graph] if on else [])})

    def show_part(self, part, machine, on):
        now = [p for p in self._of("panelHidden", machine, []) if p != part]
        self.set("panelHidden", {**self["panelHidden"], machine: now + ([] if on else [part])})


class Store:
    def __init__(self, loop, credentials, on_change=lambda host: None, folder=FOLDER, hosts_path=None, history=None):
        """`on_change(host)` is called when a machine changes, `on_change(None)` when the list does."""
        self.history = history
        self.on_rename = lambda old, new: None
        self.loop, self.credentials, self.on_change = loop, credentials, on_change
        self.hosts_path = hosts_path or os.path.join(folder, "hosts.json")
        self.settings = Settings(os.path.join(folder, "settings.json"))
        with open(resource("collector.sh"), "rb") as f:
            self.collector = f.read()
        self.hosts, self.error = [], None
        self.pace_changed()

    def pace_changed(self):
        every = self.settings["updateEvery"]
        HostMonitor.every = every if every in PACES else PACES[0]
        for h in self.hosts:
            h.pace_changed()

    def reload(self):
        self.stop()
        before = [h.config for h in self.hosts]
        self.hosts, self.error = [], None
        try:
            if not os.path.exists(self.hosts_path):
                os.makedirs(os.path.dirname(self.hosts_path), exist_ok=True)
                write_atomically(self.hosts_path, "[\n]\n")
            with open(self.hosts_path, encoding="utf-8") as f:
                configs = parse_hosts(f.read())
            # A machine renamed in the file: the same connection, under a name that was not there before.
            for c in configs:
                if all(b.name != c.name for b in before):
                    old = next((b.name for b in before if replace(c, name=b.name) == b and all(x.name != b.name for x in configs)), None)
                    if old is not None:
                        self._carry(old, c.name)
            self.hosts = [self._monitor(c) for c in configs]
        except (OSError, ValueError) as e:
            self.error = f"Could not read hosts.json: {e}"
        self.on_change(None)
        for h in self.hosts:
            h.start()

    def _monitor(self, config):
        h = HostMonitor(config, self.loop, self.collector, self.credentials, self.on_change)

        def sampled(s):
            self._forget_dismissed(h)
            if self.history and self.settings["historyDays"] > 0:
                self.history.add(config.name, s)
        h.on_sample = sampled
        return h

    def _forget_dismissed(self, h):
        """Forgets dismissed messages that no longer apply, so they are shown if they come up again."""
        dismissed = self.settings.dismissed(h.config.name)
        if dismissed:
            now = {k for m in h.messages() for k in m.keys}
            if not now.issuperset(dismissed):
                try:
                    self.settings.set_dismissed(h.config.name, now.intersection(dismissed))
                except OSError:
                    pass  # it is tried again with the next change

    def show_problems(self, machine, messages):
        """What the alerts found, such as a limit a machine is over."""
        for h in self.hosts:
            if h.config.name == machine and h.problems != messages:
                h.problems = messages
                self.on_change(h)

    def log(self, machine, text):
        if self.history and self.settings["historyDays"] > 0:
            self.history.log(machine, text)

    def stop(self):
        for h in self.hosts:
            h.stop()

    def reconnect(self):
        """After sleep. Refused logins still wait for a click."""
        for h in self.hosts:
            if h.status != DENIED:
                h.start()

    def move(self, host, step):
        """Moves a machine one place and saves the order in hosts.json. Connections stay as they are."""
        at = self.hosts.index(host)
        if not 0 <= at + step < len(self.hosts):
            return
        order = list(self.hosts)
        order[at], order[at + step] = order[at + step], order[at]
        self.error = self._save(lambda text: reordered(text, [h.config.name for h in order]))
        if not self.error:
            self.hosts = order
        self.on_change(None)

    def _save(self, change):
        """Returns an error text, or None."""
        try:
            with open(self.hosts_path, encoding="utf-8") as f:
                text = f.read()
            write_atomically(self.hosts_path, change(text))
            return None
        except (OSError, ValueError) as e:
            return f"Could not save hosts.json: {e}"

    def add(self, config):
        """Adds a machine at the end and connects to it. Returns an error text, or None."""
        error = self._save(lambda text: adding(text, config))
        if not error:
            self.hosts = self.hosts + [self._monitor(config)]
            self.on_change(None)
            self.hosts[-1].start()
        return error

    def rename(self, host, name):
        """Gives a machine another name, with its settings and history. Returns an error text, or None."""
        old, new = host.config.name, name.strip()
        if new == old:
            return None
        error = rename_problem(old, new, [h.config.name for h in self.hosts]) or self._save(lambda text: renaming(text, old, new))
        if not error:
            host.config.name = new
            self._carry(old, new)
            self.on_change(None)
        return error

    def _carry(self, old, new):
        try:
            self.settings.rename(old, new)
        except OSError as e:
            self.error = f"Could not save the settings: {e.strerror or e}"
        if self.history:
            self.history.rename(old, new)
        self.on_rename(old, new)

    def remove(self, host):
        """Returns the address of an SNMP login that is no longer needed, or None."""
        self.error = self._save(lambda text: removing(text, host.config.name))
        if not self.error:
            host.stop()
            self.hosts = [h for h in self.hosts if h is not host]
        self.on_change(None)
        address = host.config.snmp
        return address if not self.error and all(h.config.snmp != address for h in self.hosts) else None

    def statuses(self):
        """Machine name -> answering. Machines still waiting for their login details are not offline."""
        result = {}
        for h in self.hosts:
            if h.status != NEEDS_SETUP:
                result[h.config.name] = result.get(h.config.name, True) and h.status == LIVE
        return result

    def samples(self):
        """Machine name -> latest reading, of those that are answering."""
        return {h.config.name: h.sample for h in reversed(self.hosts) if h.status == LIVE and h.sample}
