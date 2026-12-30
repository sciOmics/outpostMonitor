# SPDX-License-Identifier: GPL-3.0-or-later
"""Connections and retries. Mirrors HostMonitor in Monitor.swift.

`loop` runs everything on one thread: `loop.post(f)` from any thread, and
`loop.later(seconds, f)`, which returns a function that cancels it."""
import os
import signal
import subprocess
import threading

from . import snmp
from .model import Parser
from .synology import SynologyReader

SSH = "/usr/bin/ssh"
# BatchMode and IdentityAgent=none: never prompt. ControlMaster=no: reuse a
# shared connection if there is one, but never own it.
SSH_OPTIONS = [a for o in (
    "BatchMode=yes", "ConnectTimeout=15", "StrictHostKeyChecking=yes", "IdentityAgent=none", "IdentitiesOnly=yes",
    "ControlMaster=no", "ServerAliveInterval=5", "ServerAliveCountMax=3", "LogLevel=ERROR") for a in ("-o", o)]
CONNECTING, LIVE, NEEDS_SETUP, OFFLINE, DENIED = "connecting", "live", "needs setup", "offline", "denied"
PACES = 2, 5, 10  # seconds between readings


class HostMonitor:
    """Keeps one connection to one machine."""
    every = PACES[0]  # for all machines

    @classmethod
    def history_length(cls):
        """Readings in three minutes."""
        return 180 // cls.every

    @classmethod
    def recent_length(cls):
        """Readings in the last minute, for line graphs in the top bar."""
        return 60 // cls.every

    @classmethod
    def lists_every(cls):
        """Seconds between lists of programs and containers' use, as in collector.sh."""
        return (5 + cls.every) // cls.every * cls.every

    def __init__(self, config, loop, collector, credentials, on_change=lambda host: None):
        """`credentials(address)` returns the SNMP login, or None if there is none yet."""
        self.config, self.loop, self.collector = config, loop, collector
        self.credentials, self.on_change = credentials, on_change
        self.on_sample = lambda sample: None
        self.status, self.message = CONNECTING, ""
        self.last_error = ""  # what ssh said when it last failed
        self.sample = None
        self.problems = []  # messages from the alerts, which show for as long as the alert lasts
        self.cpu_history, self.io_history, self.recent = [], [], []
        self._generation = self._failures = 0
        self._process = self._cancel_retry = None
        self._stopped = threading.Event()

    def messages(self, dismissed=()):
        return self.sample.messages(self.problems, dismissed) if self.sample else []

    def start(self):
        self.stop()
        gen = self._generation
        self._stopped = threading.Event()
        if self.status != LIVE:
            self._set(CONNECTING)
        if self.config.snmp is not None:
            threading.Thread(target=self._read_snmp, args=(self.config.snmp, gen, self._stopped), daemon=True).start()
        elif self.config.local:
            self._start_collector(["/bin/sh", "-s"], gen)
        elif self.config.ssh:
            self._start_collector([SSH, "-T", *SSH_OPTIONS, *map(os.path.expanduser, self.config.ssh), "sh -s"], gen)
        else:
            self._set(DENIED, 'Needs "ssh", "snmp" or "local" in hosts.json')

    def stop(self):
        self._generation += 1
        self._stopped.set()
        if self._cancel_retry:
            self._cancel_retry()
            self._cancel_retry = None
        p, self._process = self._process, None
        if p and p.poll() is None:
            # The whole group: a local collector has started programs of its own.
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except OSError:
                pass

    def pace_changed(self):
        """Readings from now on come at another pace. A NAS is asked from here, so only the others need a new connection."""
        self.cpu_history, self.io_history, self.recent = [], [], []
        if self._process:
            self.start()

    def _post(self, gen, f, *args):
        """Runs `f` on the main thread unless the connection was replaced meanwhile."""
        self.loop.post(lambda: f(*args) if gen == self._generation else None)

    def _set(self, status, message=""):
        self.status, self.message = status, message
        self.on_change(self)

    def _accept(self, s):
        self.sample = s
        self._failures = 0
        self.recent = (self.recent + [s])[-self.recent_length():]
        if s.cpu is not None:
            self.cpu_history = (self.cpu_history + [s.cpu])[-self.history_length():]
        if s.io_total is not None:
            self.io_history = (self.io_history + [s.io_total])[-self.history_length():]
        self.on_sample(s)
        self._set(LIVE)

    # SSH, and this computer

    def _start_collector(self, args, gen):
        try:
            # Its own session, so ssh has no terminal to ask questions on.
            p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 start_new_session=True)
        except OSError as e:
            self._ended(str(e))
            return
        self._process = p
        errors = []
        reader = threading.Thread(target=lambda: errors.append(p.stderr.read()[-2000:]), daemon=True)
        reader.start()
        threading.Thread(target=self._read_collector, args=(p, gen, errors, reader), daemon=True).start()

    def _read_collector(self, p, gen, errors, error_reader):
        try:
            p.stdin.write(b"every=%d\n" % self.every + self.collector)
            p.stdin.close()
        except OSError:
            pass  # ssh has already given up; its error text says why
        parser = Parser()
        for line in p.stdout:
            sample = parser.feed(line.decode("utf-8", "replace"))
            if sample:
                self._post(gen, self._accept, sample)
        p.wait()
        error_reader.join(1)
        p.stdout.close()
        p.stderr.close()
        self._post(gen, self._ended, b"".join(errors).decode("utf-8", "replace"))

    def _ended(self, errors):
        self._process, self.last_error = None, errors
        if "Permission denied" in errors or "Too many authentication" in errors:
            self._fail(DENIED, "Login refused: SSH key not accepted")
        elif "Host key verification failed" in errors:
            self._fail(DENIED, "Host key is unknown or has changed")
        else:
            lines = [x for x in errors.splitlines() if x.strip()]
            self._fail(OFFLINE, lines[-1] if lines else "Connection closed")

    # SNMP

    def _read_snmp(self, address, gen, stopped):
        reader = None
        try:
            login = self.credentials(address)
            if login is None:
                self._post(gen, self._set, NEEDS_SETUP)
                return
            host, _, port = address.partition(":")
            reader = SynologyReader(host, int(port) if port.isdigit() else 161, login)
            polls = 0
            while not stopped.is_set():
                every = self.every
                reader.set_pace(every)
                s = reader.poll()
                if polls % (every // reader.step) == 0:
                    self._post(gen, self._accept, s)
                polls += 1
                stopped.wait(reader.step)
        except snmp.Refused as e:
            self._post(gen, self._fail, DENIED, str(e))
        except Exception as e:
            self._post(gen, self._fail, OFFLINE, str(e) or type(e).__name__)
        finally:
            if reader:
                reader.client.close()

    def _fail(self, status, message):
        """Refused logins wait for a click, because servers ban addresses after a few of them.
        Anything else is retried, less and less often."""
        self.cpu_history, self.io_history, self.recent = [], [], []
        if status == OFFLINE:
            self._failures += 1
            self._cancel_retry = self.loop.later(min(60, 5 * 2 ** (min(self._failures, 5) - 1)), self.start)
        self._set(status, message)
