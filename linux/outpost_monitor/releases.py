# SPDX-License-Identifier: GPL-3.0-or-later
"""Asks GitHub for the newest version: when the user clicks, or once a day if they turned that on. It only says
that there is one, and never downloads or installs anything. Mirrors Releases.swift."""
import json
import re
import threading
import time
import urllib.error
import urllib.request

from . import resource
from .history import DAY

API = "https://api.github.com/repos/sciOmics/outpostMonitor/releases/latest"
PAGE = "https://github.com/sciOmics/outpostMonitor/releases/latest"  # where people are sent, never an address from the answer
NONE = "No version has been published yet."


def numbers(text):
    """Three numbers, with or without a "v" in front: year, month and count, such as 26.12.1. None for anything else."""
    m = re.fullmatch(r"v?([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4})", text) if isinstance(text, str) else None
    return tuple(map(int, m.groups())) if m else None


def newer(a, b):
    a, b = numbers(a), numbers(b)
    return bool(a and b and a > b)


def due(now, last):
    """A clock that was set back does not stop the checks."""
    return now - last >= DAY or last > now + 60


def read(status, body):
    """(newest version or "", what went wrong or "")"""
    if status == 200:
        try:
            found = numbers(json.loads(body)["tag_name"])
        except (ValueError, KeyError, TypeError):
            found = None
        return (".".join(map(str, found)), "") if found else ("", "GitHub's answer was not understood.")
    if status == 404:
        return "", ""
    if status in (403, 429):
        return "", "GitHub is getting too many requests from your network. Try again later."
    return "", f"GitHub answered with error {status}."


def ask(url=API):
    # The same few headers for everyone, so nothing tells one user from another.
    request = urllib.request.Request(url, headers={"User-Agent": "OutpostMonitor", "Accept-Language": "en", "Accept": "application/vnd.github+json"})
    try:
        with urllib.request.urlopen(request, timeout=15) as r:
            return read(r.status, r.read(1_000_000))
    except urllib.error.HTTPError as e:
        with e:
            return read(e.code, b"")
    except (OSError, ValueError) as e:
        return "", f"Could not reach GitHub: {getattr(e, 'reason', None) or e}"


def current():
    with open(resource("VERSION"), encoding="utf-8") as f:
        return f.read().strip()


class ReleaseChecker:
    def __init__(self, settings, loop, on_change, version=None, ask=ask):
        self.settings, self.loop, self.on_change, self.ask = settings, loop, on_change, ask
        self.current, self.checking, self.answer = version or current(), False, None

    @property
    def available(self):
        found = self.settings["updateFound"]
        return found if newer(found, self.current) else ""

    @property
    def news(self):
        """What the panel mentions: a newer version that was not dismissed."""
        return "" if self.available == self.settings["updateSkipped"] else self.available

    def skip(self):
        self.settings.set("updateSkipped", self.available)

    @property
    def status(self):
        if self.checking:
            return "Checking…"
        if self.answer and self.answer[1]:
            return self.answer[1]
        if self.available:
            return f"Version {self.available} is available."
        return "" if self.answer is None else "You have the newest version." if self.answer[0] else NONE

    def tick(self):
        if self.settings["checkForUpdates"] and due(time.time(), self.settings["updateCheckedAt"]):
            self.check()

    def check(self):
        if self.checking:
            return
        self.checking = True

        def work():
            answer = self.ask()
            self.loop.post(lambda: self.got(answer))
        threading.Thread(target=work, daemon=True).start()
        self.on_change()

    def got(self, answer):
        """After a failure, the daily check tries again in an hour."""
        self.checking, self.answer = False, answer
        if not answer[1]:
            self.settings["updateFound"], self.settings["updateCheckedAt"] = answer[0], int(time.time())
            try:
                self.settings.save()
            except OSError:
                pass  # asked again after the next start
        self.on_change()
