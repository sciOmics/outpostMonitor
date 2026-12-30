# SPDX-License-Identifier: GPL-3.0-or-later
"""The machine list and the user's choices, both in ~/.config/outpost-monitor."""
import copy
import json
import os
import shutil
import tempfile

from . import resource
from .model import parse_hosts, reordered
from .monitor import DENIED, LIVE, NEEDS_SETUP, HostMonitor

FOLDER = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "outpost-monitor")
# The same choices, under the same names, as the macOS app keeps. menuBarGraphs is for machines without
# an entry in menuBarMachineGraphs; panelHidden lists the parts left out of each machine's card.
DEFAULTS = {"menuBarColor": "mono", "menuBarColors": {}, "menuBarStyle": "bars", "menuBarGraphs": ["cpu", "memory", "disk"],
            "menuBarHidden": [], "menuBarMachineGraphs": {}, "panelHidden": {},
            "offlineAlerts": True, "offlineAlertsMuted": []}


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
        write_atomically(self.path, json.dumps(self, indent=2, ensure_ascii=False) + "\n")

    def toggle(self, key, item, on):
        """Adds `item` to, or removes it from, the list stored under `key`."""
        self.set(key, [x for x in self[key] if x != item] + ([item] if on else []))

    def set_color(self, slot, text):
        """`text` is "#RRGGBB", or None for the usual color."""
        self.set("menuBarColors", {k: v for k, v in self["menuBarColors"].items() if k != slot} | ({slot: text} if text else {}))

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
    def __init__(self, loop, credentials, on_change=lambda host: None, folder=FOLDER, hosts_path=None):
        """`on_change(host)` is called when a machine changes, `on_change(None)` when the list does."""
        self.loop, self.credentials, self.on_change = loop, credentials, on_change
        self.hosts_path = hosts_path or os.path.join(folder, "hosts.json")
        self.settings = Settings(os.path.join(folder, "settings.json"))
        with open(resource("collector.sh"), "rb") as f:
            self.collector = f.read()
        self.hosts, self.error = [], None

    def reload(self):
        self.stop()
        self.hosts, self.error = [], None
        try:
            if not os.path.exists(self.hosts_path):
                os.makedirs(os.path.dirname(self.hosts_path), exist_ok=True)
                shutil.copyfile(resource("hosts.example.json"), self.hosts_path)
            with open(self.hosts_path, encoding="utf-8") as f:
                configs = parse_hosts(f.read())
            self.hosts = [HostMonitor(c, self.loop, self.collector, self.credentials, self.on_change) for c in configs]
        except (OSError, ValueError) as e:
            self.error = f"Could not read hosts.json: {e}"
        self.on_change(None)
        for h in self.hosts:
            h.start()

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
        try:
            with open(self.hosts_path, encoding="utf-8") as f:
                text = f.read()
            write_atomically(self.hosts_path, reordered(text, [h.config.name for h in order]))
            self.hosts, self.error = order, None
        except (OSError, ValueError) as e:
            self.error = f"Could not save the order in hosts.json: {e}"
        self.on_change(None)

    def statuses(self):
        """Machine name -> answering. Machines still waiting for their login details are not offline."""
        result = {}
        for h in self.hosts:
            if h.status != NEEDS_SETUP:
                result[h.config.name] = result.get(h.config.name, True) and h.status == LIVE
        return result
