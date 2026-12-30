# SPDX-License-Identifier: GPL-3.0-or-later
"""When to announce that a machine is offline or has a problem. Mirrors Alerts.swift."""
from dataclasses import dataclass

from . import problems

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
    def __init__(self, settings, statuses, samples, online, clock, send, log=lambda machine, text: None):
        """`statuses()` gives machine name -> answering, `samples()` the latest reading of those that are.
        `send(title, body)` shows an alert. `log` gets every event, also when no alert is sent for it."""
        self.settings, self.statuses, self.samples, self.online, self.clock = settings, statuses, samples, online, clock
        self.send, self.log = send, log
        self.tracker, self.problems, self.watches = OfflineTracker(), problems.ProblemTracker(), {}

    def tick(self):
        now, on = self.clock(), self.settings["offlineAlerts"]
        down, back = self.tracker.tick(now, self.statuses(), self.online())
        for names, what, detail in (down, "offline", "No answer for over a minute."), (back, "back online", ""):
            for n in names:
                self.log(n, what.capitalize())
            names = [n for n in names if n not in self.settings["offlineAlertsMuted"]]
            if on and names:
                self.send(sentence(names, what), detail)

        events = self.problems.tick(now, {n: problems.conditions(
            s, lambda limit, n=n: self.settings.limit(limit, n), n not in self.settings["healthAlertsMuted"],
            self.watches.setdefault(n, problems.ContainerWatch())) for n, s in self.samples().items()})
        together = {}
        for e in events:
            self.log(e.machine, e.text)
            together.setdefault(e.machine, []).append(e)
        # Several at once, for example when Docker stops, are one alert for each machine.
        for machine, es in together.items() if on else ():
            if len(es) == 1:
                self.send(es[0].title, es[0].detail)
            else:
                more = [f"and {len(es) - 4} more"] if len(es) > 4 else []
                self.send(f"{machine}: {len(es)} changes", "\n".join([e.text for e in es[:4]] + more))

    def send_test(self):
        self.send("This is a test alert", "Problems are announced like this.")
