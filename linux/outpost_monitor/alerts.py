# SPDX-License-Identifier: GPL-3.0-or-later
"""When to announce a machine as offline or back. Mirrors Alerts.swift."""
from dataclasses import dataclass

GRACE = 60  # long enough to ignore a dropped connection or a quick restart of the network
INTERVAL = 5


@dataclass
class _State:
    seen_live: bool = False
    since: float | None = None
    alerted: bool = False


class OfflineTracker:
    """Kept free of clocks and system calls so it can be tested."""

    def __init__(self):
        self.states, self.last_tick = {}, None

    def tick(self, now, live, online):
        """`live`: every watched machine, and whether it is answering. `online`: whether this
        computer has a network. Returns the machines to announce as offline, and as back."""
        # After sleep, give everything time to reconnect before judging it.
        slept = self.last_tick is not None and now - self.last_tick > 30
        self.last_tick = now
        self.states = {n: s for n, s in self.states.items() if n in live}
        down, back = [], []
        for name, is_live in live.items():
            s = self.states.setdefault(name, _State())
            if is_live:
                if s.alerted:
                    back.append(name)
                self.states[name] = _State(seen_live=True)
            elif s.seen_live and not s.alerted:  # never seen since launch: the panel already shows it
                if not online or slept:
                    s.since = None
                if online:
                    if s.since is None:
                        s.since = now
                    if now - s.since >= GRACE:
                        s.alerted = True
                        down.append(name)
        # Leaving home takes several machines away within moments. Announce those together.
        if down:
            for name, s in self.states.items():
                if not s.alerted and s.since is not None and not live[name]:
                    s.alerted = True
                    down.append(name)
        return sorted(down), sorted(back)


def sentence(names, what):
    listed = names[0] if len(names) == 1 else " and ".join(names) if len(names) == 2 \
        else ", ".join(names[:-1]) + ", and " + names[-1]
    return f"{listed} {'is' if len(names) == 1 else 'are'} {what}"


class Alerts:
    def __init__(self, settings, statuses, online, clock, send):
        """`statuses()` gives machine name -> answering; `send(title, body)` shows an alert."""
        self.settings, self.statuses, self.online, self.clock, self.send = settings, statuses, online, clock, send
        self.tracker = OfflineTracker()

    def tick(self):
        muted = self.settings["offlineAlertsMuted"]
        watched = {n: v for n, v in self.statuses().items() if n not in muted} if self.settings["offlineAlerts"] else {}
        down, back = self.tracker.tick(self.clock(), watched, self.online())
        if down:
            self.send(sentence(down, "offline"), "No answer for over a minute.")
        if back:
            self.send(sentence(back, "back online"), "")

    def send_test(self):
        self.send("This is a test alert", "Offline machines are announced like this.")
