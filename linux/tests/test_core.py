# SPDX-License-Identifier: GPL-3.0-or-later
"""Everything that needs neither a NAS nor a desktop. The cases match Tests/main.swift."""
import json
import os
import queue
import stat
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from outpost_monitor import alerts, model, monitor, snmp, store, synology, view  # noqa: E402


class FakeLoop:
    """Runs posted work when told to, and records timers instead of waiting for them."""
    def __init__(self):
        self.work, self.timers = queue.Queue(), []

    def post(self, f):
        self.work.put(f)

    def later(self, seconds, f):
        entry = (seconds, f)
        self.timers.append(entry)
        return lambda: self.timers.remove(entry) if entry in self.timers else None

    def until(self, done, seconds=10):
        end = time.monotonic() + seconds
        while not done():
            if time.monotonic() > end:
                raise AssertionError("timed out")
            try:
                self.work.get(timeout=0.05)()
            except queue.Empty:
                pass


class SNMP(unittest.TestCase):
    def test_key(self):
        """Published example from RFC 3414 A.3.2."""
        self.assertEqual(snmp.localized_key("maplesyrup", bytes(11) + b"\2").hex(), "6695febc9288e36282235fc7151f128497b38f3f")

    def test_ber(self):
        for v in (0, 1, 127, 128, 255, 256, 65000, 2**31 - 1, -1, -128, -129):
            tag, a, b = snmp.Reader(snmp.ber_int(v)).next()
            self.assertEqual(snmp.ber_value(tag, snmp.ber_int(v)[a:b]), v)
        oid = "1.3.6.1.4.1.6574.101.1.1.12.300"
        self.assertEqual(snmp.oid_text(snmp.ber_oid(oid)[2:]), oid)

    def test_damaged_packets(self):
        c = snmp.Client("127.0.0.1", 1, snmp.Credentials("u", "a" * 8, "p" * 8))
        for d in (b"", b"\x30", b"\x30\x84\xff\xff\xff\xff", os.urandom(200), b"\x30\x03\x02\x01\x03"):
            with self.assertRaises((snmp.SNMPError, ValueError, IndexError)):
                c._decode(d)

    def test_passwords_are_not_printed(self):
        self.assertNotIn("secret", repr(snmp.Credentials("u", "secret-a", "secret-p")))


class Rates(unittest.TestCase):
    def test_rates(self):
        g = synology.RateGroup()
        g.update({"v": [4_294_967_000]}, 0, True)
        g.update({"v": [4_294_967_100]}, 5, True)
        self.assertEqual(g.update({"v": [104]}, 10, True)["v"][0], 60, "32-bit counter wrap")
        self.assertEqual(g.update({"v": [104]}, 12, True)["v"][0], 60, "holds the rate between refreshes")
        self.assertEqual(g.update({"v": [104]}, 40, True)["v"][0], 0, "falls to zero when idle")

    def test_names(self):
        self.assertEqual(synology.volume_name("/dev/vg1/volume_1"), "Volume 1")
        self.assertEqual(synology.volume_name("dm-3"), "dm-3")
        name = synology.name_volumes
        self.assertEqual(name({1: "md3", 2: "dm-1"}, {1: "Volume 2", 2: "Volume 1", 3: "Storage Pool 1"}), {1: "Volume 2", 2: "Volume 1"}, "by order")
        self.assertEqual(name({1: "/dev/vg1/volume_1", 2: "dm-4"}, {1: "Volume 1", 2: "Volume 3"}), {1: "Volume 1", 2: "Volume 3"}, "known names are kept")
        self.assertEqual(name({1: "md3"}, {1: "Volume 1", 2: "Volume 2"}), {1: "md3"}, "numbers that do not add up")
        self.assertEqual(sorted(["sata10", "sata2", "nvme0"], key=synology.natural), ["nvme0", "sata2", "sata10"])


class Offline(unittest.TestCase):
    UP, A_DOWN, DOWN = {"a": True, "b": True}, {"a": False, "b": True}, {"a": False, "b": False}

    def setUp(self):
        self.t = alerts.OfflineTracker()

    def play(self, start, end, live, online=True):
        out = []
        for now in range(start, end + 1, 5):
            down, back = self.t.tick(now, live, online)
            out += ["down " + "+".join(down)] * bool(down) + ["back " + "+".join(back)] * bool(back)
        return out

    def test_one_machine(self):
        self.play(0, 20, self.UP)
        self.assertEqual(self.play(20, 70, self.A_DOWN) + self.play(70, 90, self.UP), [], "a short drop is ignored")
        self.assertEqual(self.play(90, 300, self.A_DOWN), ["down a"], "announced once")
        self.assertEqual(self.play(300, 320, self.UP), ["back a"])

    def test_dropping_together_is_one_alert(self):
        self.play(0, 20, self.UP)
        self.assertEqual(self.play(20, 35, self.A_DOWN) + self.play(35, 200, self.DOWN), ["down a+b"])

    def test_quiet_without_network(self):
        self.play(0, 20, self.UP)
        self.assertEqual(self.play(20, 300, self.DOWN, online=False), [])
        self.assertEqual(self.play(300, 340, self.DOWN) + self.play(340, 360, self.UP), [])

    def test_sleep_does_not_count(self):
        self.play(0, 20, self.UP)
        self.play(20, 40, self.A_DOWN)
        self.assertEqual(self.play(9000, 9040, self.A_DOWN), [])

    def test_offline_since_launch_stays_quiet(self):
        self.assertEqual(self.play(0, 300, self.A_DOWN), [])

    def test_muting_while_offline_sends_nothing(self):
        self.play(0, 20, self.UP)
        self.play(20, 100, self.A_DOWN)
        self.assertEqual(self.play(100, 200, {"b": True}) + self.play(200, 220, self.UP), [])

    def test_sending(self):
        now, live, sent = [0], {"NAS": True, "Laptop": True}, []
        settings = {"offlineAlerts": True, "offlineAlertsMuted": ["Laptop"]}
        a = alerts.Alerts(settings, lambda: live, lambda: True, lambda: now[0], lambda *x: sent.append(x))
        for state in (True, False):
            live.update(NAS=state, Laptop=state)
            for _ in range(15):
                a.tick()
                now[0] += 5
        self.assertEqual(sent, [("NAS is offline", "No answer for over a minute.")])
        settings["offlineAlerts"] = False
        live.update(NAS=True)
        a.tick()
        self.assertEqual(len(sent), 1)

    def test_sentences(self):
        self.assertEqual(alerts.sentence(["A"], "offline"), "A is offline")
        self.assertEqual(alerts.sentence(["A", "B"], "offline"), "A and B are offline")
        self.assertEqual(alerts.sentence(["A", "B", "C"], "back online"), "A, B, and C are back online")


class Machines(unittest.TestCase):
    LIST = '[{"name":"A","ssh":["-i","~/.ssh/id","u@h"]},{"snmp":"10.0.0.2","name":"NAS","note":{"x":1}},{"name":"C","ssh":["c"]}]'

    def names(self, text):
        return [h.name for h in model.parse_hosts(text)]

    def test_reorder(self):
        moved = model.reordered(self.LIST, ["A", "C", "NAS"])
        self.assertEqual(self.names(moved), ["A", "C", "NAS"])
        self.assertEqual(json.loads(moved)[2]["note"], {"x": 1})
        self.assertEqual(json.loads(moved)[0]["ssh"], ["-i", "~/.ssh/id", "u@h"])
        self.assertEqual(self.names(model.reordered(self.LIST, ["C"])), ["C", "A", "NAS"])

    def test_bad_files(self):
        for bad in ("[{", "{}", '[{"ssh":["a"]}]', '[{"name":"A","ssh":"a"}]', '[{"name":"A","snmp":5}]'):
            with self.assertRaises(ValueError):
                model.parse_hosts(bad)
        with self.assertRaises(ValueError):
            model.reordered("[{", ["A"])

    def test_example_file(self):
        with open(store.resource("hosts.example.json")) as f:
            self.assertEqual(len(model.parse_hosts(f.read())), 2)


class Collector(unittest.TestCase):
    def feed(self, *readings):
        p = model.Parser()
        return [s for r in readings for line in ["@begin", *r, "@end"] if (s := p.feed(line))]

    def test_linux(self):
        a, b = self.feed(
            ["cpu 100 0 100 700 100 0 0 0 0 0", "cores 8", "mem MemTotal: 1000", "mem MemAvailable: 250", "load 1.5 1 0.5 2/99 1",
             "uptime 100 700", "net 1000 500", "net 1000 0", "temp 41000", "temp 55500", "gpu 40 1024 2048 60", "disk 100 60 20 /my data"],
            ["cpu 150 0 150 750 150 0 0 0 0 0", "cores 8", "uptime 102 1", "net 3000 700", "net 1000 0"])
        self.assertIsNone(a.cpu)
        self.assertIsNone(a.rx)
        self.assertEqual((a.cores, a.mem_fraction, a.load, a.temp), (8, 0.75, "1.5  1  0.5", 55.5))
        self.assertEqual((a.gpus[0].util, a.gpus[0].mem_used), (0.4, 1024 * 1048576))
        self.assertEqual((a.disks[0].mount, a.disks[0].fraction), ("/my data", 0.75))
        self.assertEqual((b.cpu, b.rx, b.tx), (0.5, 1000, 100))
        self.assertEqual(b.disks[0].mount, "/my data", "disks are kept between their less frequent readings")

    def test_drives_and_containers(self):
        first, linux, none = self.feed(
            ["uptime 100.00 1", "io nvme0n1 1000000 0 500", "containers", "container running|Up 2 days (healthy)|web",
             "container exited|Exited (0) 3 days ago|old job", "container running|Up 1 hour (unhealthy)|db"],
            ["uptime 102.00 1", "io nvme0n1 5000000 2000000 1500", "io sdb 1 1 1", "proc 200.0 2048 3 my worker", "gproc 100 llama",
             "array md0 ok", "array md1 DEGRADED"],
            ["uptime 104 1", "containers"])
        self.assertEqual(first.drive_io, [])
        self.assertEqual(linux.drive_io, [model.DiskIO("nvme0n1", 2_000_000, 1_000_000, 0.5), model.DiskIO("sdb")], "a new drive has no speed yet")
        self.assertEqual((linux.io_total, linux.busiest), (3_000_000, 0.5))
        self.assertEqual([c.name for c in linux.containers], ["web", "old job", "db"], "kept between lists")
        self.assertEqual(linux.warnings, ["md1: DEGRADED", "Container db: unhealthy"])
        self.assertEqual(none.containers, [])

    def test_macos(self):
        self.assertEqual(self.feed(["cpupct 37.5", "cores 10"])[0].cpu, 0.375)


class SSH(unittest.TestCase):
    """Runs a stand-in for ssh that counts how often it was started."""
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.loop, self.real = FakeLoop(), monitor.SSH
        self.addCleanup(lambda: setattr(monitor, "SSH", self.real))

    def host(self, script, **config):
        monitor.SSH = os.path.join(self.dir.name, "ssh")
        with open(monitor.SSH, "w") as f:
            f.write(f'#!/bin/sh\necho "$@" >> "{self.dir.name}/log"\n{script}\n')
        os.chmod(monitor.SSH, stat.S_IRWXU)
        with open(store.resource("collector.sh"), "rb") as f:
            h = monitor.HostMonitor(model.HostConfig("A", **(config or {"ssh": ["-i", "~/key", "u@h"]})), self.loop, f.read(), lambda a: None)
        self.addCleanup(h.stop)
        return h

    def starts(self):
        with open(self.dir.name + "/log") as f:
            return f.read().splitlines()

    def test_reads_this_computer(self):
        """The real collector.sh, run by a local shell instead of over SSH."""
        h = self.host("exec sh -s")
        h.start()
        self.loop.until(lambda: h.sample and h.sample.cpu is not None, 20)
        self.assertEqual(h.status, monitor.LIVE)
        self.assertGreater(h.sample.cores, 0)
        self.assertTrue(0 < h.sample.mem_fraction < 1)
        self.assertGreater(h.sample.uptime, 0)
        args = self.starts()[0]
        for option in ("BatchMode=yes", "StrictHostKeyChecking=yes", "IdentityAgent=none", f"-i {os.path.expanduser('~/key')} u@h sh -s"):
            self.assertIn(option, args)

    def test_refused_login_is_never_retried(self):
        for text in ("u@h: Permission denied (publickey).", "Received disconnect: Too many authentication failures", "Host key verification failed."):
            with self.subTest(text):
                h = self.host(f'echo "{text}" >&2; exit 255')
                h.start()
                self.loop.until(lambda: h.status == monitor.DENIED)
                self.assertEqual(self.loop.timers, [])

    def test_retries_less_and_less_often(self):
        h = self.host('echo "ssh: connect to host h port 22: No route to host" >&2; exit 255')
        waits = []
        h.start()
        for _ in range(7):
            self.loop.until(lambda: self.loop.timers)
            self.assertEqual((h.status, h.message), (monitor.OFFLINE, "ssh: connect to host h port 22: No route to host"))
            seconds, again = self.loop.timers.pop()
            waits.append(seconds)
            again()
        self.assertEqual(waits, [5, 10, 20, 40, 60, 60, 60])

    def test_stop_ends_ssh_and_ignores_what_it_said(self):
        h = self.host("exec sleep 60")
        h.start()
        p = h._process
        h.stop()
        self.assertNotEqual(p.wait(5), 0)
        time.sleep(0.3)
        while not self.loop.work.empty():
            self.loop.work.get()()
        self.assertEqual((h.status, self.loop.timers), (monitor.CONNECTING, []))

    def test_needs_an_address(self):
        h = self.host("", snmp=None)
        h.start()
        self.assertEqual(h.status, monitor.DENIED)

    def test_nas_without_a_login(self):
        h = self.host("", snmp="10.0.0.2")
        h.start()
        self.loop.until(lambda: h.status == monitor.NEEDS_SETUP)


class Choices(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write('[{"name":"A"},{"name":"B"},{"name":"A2"}]')

    def store(self):
        return store.Store(FakeLoop(), lambda a: None, folder=self.dir.name)

    def test_settings_are_kept(self):
        s = self.store().settings
        self.assertTrue(s.shows_graph("cpu", "A") and not s.shows_graph("gpu", "A") and s.shows_part("gpu", "A"))
        s.show_graph("gpu", "A", True)
        s.show_part("disk", "B", False)
        s.toggle("menuBarHidden", "B", True)
        s = self.store().settings
        self.assertTrue(s.shows_graph("gpu", "A") and s.shows_graph("cpu", "A") and not s.shows_graph("gpu", "B"))
        self.assertTrue(not s.shows_part("disk", "B") and s.shows_part("disk", "A"))
        self.assertEqual(s["menuBarHidden"], ["B"])

    def test_colors(self):
        s = self.store().settings
        s.set_color("cpu", "#1A2BFF")
        s.set_color("high", "red")
        s = self.store().settings
        self.assertEqual([view.color(c, s) for c in ("cpu", "high", "gpu")], ["#1A2BFF", view.LEVELS["high"], view.GRAPHS["gpu"][2]])
        s.set_color("cpu", None)
        self.assertEqual((view.color("cpu", s), list(s["menuBarColors"])), (view.GRAPHS["cpu"][2], ["high"]))

    def test_damaged_settings(self):
        with open(self.dir.name + "/settings.json", "w") as f:
            f.write('{"menuBarHidden": 3, "menuBarStyle": "lines"}')
        s = self.store().settings
        self.assertEqual((s["menuBarHidden"], s["menuBarStyle"]), ([], "lines"))

    def test_move(self):
        s = self.store()
        s.reload()
        s.move(s.hosts[0], 1)
        s.move(s.hosts[0], -1)
        again = self.store()
        again.reload()
        self.assertEqual([h.config.name for h in again.hosts], ["B", "A", "A2"])

    def test_first_start_and_broken_list(self):
        os.unlink(self.dir.name + "/hosts.json")
        s = self.store()
        s.reload()
        s.stop()
        self.assertEqual((len(s.hosts), s.error), (2, None))
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write("[{")
        s.reload()
        self.assertEqual(s.hosts, [])
        self.assertIn("hosts.json", s.error)

    def test_statuses(self):
        s = self.store()
        s.reload()
        s.hosts[0].status, s.hosts[1].status = monitor.LIVE, monitor.NEEDS_SETUP
        self.assertEqual(s.statuses(), {"A": True, "A2": False})


class View(unittest.TestCase):
    def setUp(self):
        self.settings = store.Settings("/nonexistent/settings.json")
        self.settings.set = self.settings.__setitem__
        self.host = monitor.HostMonitor(model.HostConfig("Desk"), FakeLoop(), b"", lambda a: None)
        self.host._accept(model.Sample(cpu=0.5, cores=4, mem_total=100, mem_avail=50, temp=41.9,
                                       volume_io=[model.DiskIO("Volume 1", 1048576.0, 0.0, 0.8)]))

    def test_texts(self):
        self.assertEqual([view.bytes_text(v) for v in (0, 999, 1000, 10 * 1048576, 1.5 * 2**30, None)],
                         ["0 B", "999 B", "1.0 KB", "10 MB", "1.5 GB", "–"])
        self.assertEqual([view.percent(v) for v in (0, 0.125, 0.995, None)], ["0%", "13%", "100%", "–"])
        self.assertEqual([view.duration(s) for s in (59, 3660, 90000)], ["0h 0m", "1h 1m", "1d 1h"])
        self.assertEqual([view.level(v) for v in (0.74, 0.75, 0.9)], ["normal", "high", "critical"])

    def test_card(self):
        names = [r[:2] for r in view.rows(self.host, self.settings)]
        self.assertEqual(names, [("spark", "CPU"), ("meter", "CPU"), ("meter", "Memory"), ("header", "Disk I/O"),
                                 ("spark", "Disk I/O"), ("meter", "Volume 1"), ("footer", "")])
        self.settings.show_part("disk", "Desk", False)
        self.assertNotIn(("header", "Disk I/O"), [r[:2] for r in view.rows(self.host, self.settings)])

    def test_top_bar(self):
        def cells():
            return view.cells([self.host], self.settings)
        self.assertEqual(cells(), [("D", True, [("cpu", 0.5, []), ("memory", 0.5, []), ("disk", 0.8, [])])])
        self.host._fail(monitor.OFFLINE, "")
        self.assertEqual(cells(), [("D", False, [("cpu", 0.5, []), ("memory", 0.5, []), ("disk", 0.8, [])])], "same width when offline")
        self.settings.toggle("menuBarHidden", "Desk", True)
        self.assertEqual(cells(), [])

    def test_icon(self):
        try:
            from outpost_monitor import icon
        except ImportError:
            self.skipTest("needs pycairo")
        for style, width in (("bars", 28), ("lines", 88), ("numbers", 94)):
            self.settings["menuBarStyle"] = style
            picture = icon.svg(view.cells([self.host], self.settings), self.settings).decode()
            self.assertIn(f'width="{width}px" height="18px"', picture)
        def fills(coloring):
            self.settings["menuBarColor"] = coloring
            return icon.svg(view.cells([self.host], self.settings), self.settings)
        for coloring, slot in (("graph", "cpu"), ("load", "normal")):
            before = fills(coloring)
            self.settings.set_color(slot, "#123456")
            self.assertNotEqual(fills(coloring), before, "an own color is used")
        self.assertNotIn("#000", icon.svg([], self.settings).decode())


if __name__ == "__main__":
    unittest.main()
