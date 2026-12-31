# SPDX-License-Identifier: GPL-3.0-or-later
"""Everything that needs neither a NAS nor a desktop. The cases match Tests/main.swift."""
import json
import os
import queue
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from outpost_monitor import alerts, history, model, monitor, newmachine, problems, releases, snmp, store, synology, view  # noqa: E402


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
        g.update({"v": [4_294_967_000]}, 0, wraps=True)
        g.update({"v": [4_294_967_100]}, 5, wraps=True)
        self.assertEqual(g.update({"v": [104]}, 10, wraps=True)["v"][0], 60, "32-bit counter wrap")
        self.assertEqual(g.update({"v": [104]}, 12, wraps=True)["v"][0], 60, "holds the rate between refreshes")
        self.assertEqual(g.update({"v": [104]}, 40, wraps=True)["v"][0], 0, "falls to zero when idle")

    def test_slow_readings(self):
        """Refreshed every 5 seconds, read every 2 and shown every 10: a burst between two readings still counts."""
        g = synology.RateGroup()
        burst = (0, 0), (4, 0), (6, 100), (10, 200), (12, 200), (16, 1200), (20, 1300), (22, 1300)
        shown = [g.update({"v": [v]}, at, 8).get("v", [None])[0] for at, v in burst]
        self.assertEqual(shown, [None, None, None, 25, 25, 25, 110, 110])
        r = synology.SynologyReader("127.0.0.1", 1, snmp.Credentials("u", "a" * 8, "p" * 8))
        self.addCleanup(r.client.close)
        paces = []
        for every in monitor.PACES:
            r.set_pace(every)
            paces.append((r.step, r.over))
        self.assertEqual(paces, [(1, 0), (1, 4), (2, 8)])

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
        now, live, sent, log = [0], {"NAS": True, "Laptop": True}, [], []
        settings = store.Settings("/nonexistent/settings.json")
        settings["offlineAlertsMuted"] = ["Laptop"]
        samples = {}
        a = alerts.Alerts(settings, lambda: live, lambda: samples, lambda: True, lambda: now[0], lambda *x: sent.append(x), lambda *x: log.append(x))
        for state in (True, False):
            live.update(NAS=state, Laptop=state)
            for _ in range(15):
                a.tick()
                now[0] += 5
        self.assertEqual(sent, [("NAS is offline", "No answer for over a minute.")])
        self.assertEqual(log, [("Laptop", "Offline"), ("NAS", "Offline")], "muted machines are still in the event log")
        settings["offlineAlerts"] = False
        live.update(NAS=True)
        a.tick()
        self.assertEqual((len(sent), log[-1]), (1, ("NAS", "Back online")))
        settings["offlineAlerts"] = True
        for arrays in (["md0"], [f"md{i}" for i in range(1, 7)]):
            samples["NAS"] = model.Sample(arrays=[model.DiskArray(n, "DEGRADED", True) for n in arrays])
            for _ in range(4):
                a.tick()
                now[0] += 5
        self.assertEqual(sent[1:], [("NAS: md0 is DEGRADED", "Check its drives."),
                                    ("NAS: 6 changes", "\n".join(f"md{i} is DEGRADED" for i in range(1, 5)) + "\nand 2 more")])
        samples["NAS"], settings["healthAlertsMuted"] = model.Sample(arrays=[model.DiskArray("md9", "DEGRADED", True)]), ["NAS"]
        for _ in range(4):
            a.tick()
            now[0] += 5
        self.assertEqual(len(sent), 3, "health switched off")

    def test_sentences(self):
        self.assertEqual(alerts.sentence(["A"], "offline"), "A is offline")
        self.assertEqual(alerts.sentence(["A", "B"], "offline"), "A and B are offline")
        self.assertEqual(alerts.sentence(["A", "B", "C"], "back online"), "A, B, and C are back online")


class Problems(unittest.TestCase):
    """One tick every 5 seconds."""
    def setUp(self):
        self.watch, self.services, self.tracker = problems.ContainerWatch(), problems.ServiceWatch(), problems.ProblemTracker()
        self.shown = []

    def play(self, start, end, sample, limit=90):
        out = []
        for now in range(start, end, 5):
            found = {} if sample is None else {"pc": problems.conditions(sample, lambda x: limit if x.key == "cpuTemp" else 0, True, self.watch, self.services)}
            out += [e.title for e in self.tracker.tick(now, found)]
            self.shown = problems.to_show(found.get("pc", []), self.tracker.going("pc"))
        return out

    def heat(self, start, end, temp, limit=90):
        return self.play(start, end, model.Sample(temp=temp), limit)

    def boxes(self, start, end, *containers):
        return self.play(start, end, model.Sample(containers=[model.Container(*c) for c in containers]))

    def raid(self, start, end, state, fault=False):
        return self.play(start, end, model.Sample(arrays=[model.DiskArray("Pool 1", state, fault)]))

    def test_heat(self):
        self.assertEqual(self.heat(0, 100, 95) + self.heat(100, 200, 50), [], "a short spike is ignored")
        self.assertEqual(self.heat(200, 700, 95), ["pc: CPU is at 95°C"], "announced once")
        self.assertEqual(self.heat(700, 1000, 87), [], "just under the limit is not over yet")
        self.assertEqual(self.play(1000, 1100, None), [], "offline keeps the state")
        self.assertEqual(self.heat(1100, 1400, 70), ["pc: CPU is back to 70°C"])
        self.assertEqual(self.heat(1400, 1500, 95) + self.heat(9000, 9100, 95), [], "sleep does not count")
        self.assertEqual(self.heat(9100, 9600, 99, limit=0), [], "0 is off")

    def test_raid(self):
        self.assertEqual(self.raid(0, 20, "DEGRADED", True), ["pc: Pool 1 is DEGRADED"])
        self.assertEqual(self.raid(20, 100, "repairing"), [], "not healthy yet")
        self.assertEqual(self.raid(100, 120, None), ["pc: Pool 1 is healthy again"])
        self.assertEqual(self.raid(120, 200, "checking parity"), [], "routine")

    def test_containers(self):
        web, gone, old = ("web", "running", "Up 2 days"), ("web", "exited", "Exited (1)"), ("old", "exited", "Exited (0)")
        self.assertEqual(self.boxes(0, 100, web, old), [], "those that never ran are fine")
        self.assertEqual(self.boxes(100, 200, gone, old), ["pc: container web stopped"])
        self.assertEqual(self.boxes(200, 300, web, old), ["pc: container web is running again"])
        self.assertEqual(self.boxes(300, 400, ("web", "exited", "Exited (0) 1 second ago"), old), [], "a job that finished")
        self.assertEqual(self.boxes(400, 410, web, old) + self.boxes(410, 500, old), [], "removed on purpose")
        self.assertEqual(self.boxes(500, 600, ("x", "restarting", "Restarting (1)")), ["pc: container x is restarting"])

    def failed(self, start, end, *services):
        return self.play(start, end, model.Sample(upkeep=model.Upkeep(failed=[model.FailedService(*f) for f in services])))

    def test_services(self):
        a, b = ("a.service", None, 5), ("run-1.scope", "sh", 9)
        self.assertEqual(self.failed(0, 60, a), [], "failed before watching began")
        self.assertEqual(self.failed(60, 100, a, b), ["pc: sh failed"], "once")
        self.assertEqual(self.failed(100, 160), [], "clearing it is quiet")
        self.assertEqual(self.failed(160, 200, ("a.service", None, 50)), ["pc: a.service failed"], "failing once more counts again")

    def test_nas_drives(self):
        def drive(start, end, trouble):
            return self.play(start, end, model.Sample(drives=[model.Drive("Drive 1", trouble=trouble)]))
        self.assertEqual(drive(0, 100, "FAILING"), ["pc: Drive 1: FAILING"])
        self.assertEqual(self.shown, [], "the panel says that already")
        self.assertEqual(drive(100, 200, None), ["pc: Drive 1 is healthy again"])
        self.assertEqual([synology.drive_trouble(*x) for x in ((1, 1), (3, None), (1, 4), (5, None), (None, 2))], [None, None, "FAILING", "CRASHED", "health warning"])

    def test_what_the_panel_shows(self):
        web, bad = model.Container("web", "running", "Up"), [model.DiskArray("Pool 1", "DEGRADED", True)]
        self.play(0, 100, model.Sample(temp=95, containers=[web]))
        self.assertEqual(self.shown, [], "only once it is announced")
        self.play(100, 300, model.Sample(temp=96, containers=[web], arrays=bad))
        self.assertEqual([m.text for m in self.shown], ["CPU is at 96°C"], "and not what it says already")
        self.play(300, 700, model.Sample(temp=50, containers=[model.Container("web", "exited", "Exited (1)")]))
        self.assertEqual(self.shown, [model.Message(["container web"], "Container web stopped", True)])

    def test_renaming(self):
        """An outage and a problem go on under the new name."""
        live, sample, sent, clock = {"a": True}, {"a": model.Sample(temp=99)}, [], [0]
        s = store.Settings("/nonexistent/settings.json")
        a = alerts.Alerts(s, lambda: live, lambda: sample, lambda: True, lambda: clock[0], lambda title, body: sent.append(title))

        def run(until):
            while clock[0] < until:
                a.tick()
                clock[0] += 5
        run(300)
        live, sample = {"a": False}, {}
        run(330)
        a.rename("a", "b")
        live = {"b": False}
        run(400)
        live, sample = {"b": True}, {"b": model.Sample(temp=50)}
        run(700)
        self.assertEqual(sent, ["a: CPU is at 99°C", "b is offline", "b is back online", "b: CPU is back to 50°C"])

    def test_every_limit(self):
        s = model.Sample(temp=96, mem_total=100, mem_avail=3, gpus=[model.GPU(0, 0, 0, 40), model.GPU(0, 0, 0, 88)], disks=[model.Disk("/", 100, 94.6, 5.4)],
                         drives=[model.Drive("Drive 1", temp=57), model.Drive("Drive 2")])
        found = problems.conditions(s, lambda x: x.usual, True, self.watch, self.services)[:6]
        self.assertEqual([(c.title, c.wrong, c.hold) for c in found], [
            ("CPU is at 96°C", True, 180), ("GPU 1 is at 40°C", False, 180), ("GPU 2 is at 88°C", True, 180), ("Drive 1 is at 57°C", None, 180), ("Memory is at 97%", True, 180), ("/ is 95% full", True, 60)])
        self.assertEqual(found[-1].detail, "At or over your limit of 90% for a minute.")


class History(unittest.TestCase):
    DAY = 1_798_588_800  # 2026-12-30 00:00 UTC

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.h = history.HistoryStore(self.dir.name + "/history")
        self.addCleanup(self.h.work.shutdown)

    def test_readings(self):
        day, h = self.DAY, self.h
        self.assertEqual((history.utc(day), history.parse_time("2026-12-30T00:00:00Z")), ("2026-12-30T00:00:00Z", day))
        for cpu, t in ((0.2, day - 60), (0.4, day - 30), (0.9, day + 1), (0.5, day + 600), (0.5, day + 700)):
            h.add("a/b", model.Sample(cpu=cpu), t)
        r = h.readings("a/b", day - 3600, day + 3600)
        self.assertEqual([(x.time, x.values[0]) for x in r], [(day - 60, 30), (day, 90), (day + 600, 50)], "minutes are averaged, across midnight")
        self.assertIsNone(r[0].values[2], "missing readings stay empty")
        self.assertEqual(sorted(os.listdir(h.folder("a/b"))), ["2026-12-29.csv", "2026-12-30.csv"])
        p = history.points(r, history.METRICS[0], 120)
        self.assertEqual([x.part for x in p], [0, 0, 1], "a gap starts a new line")
        whole = history.points(r, history.METRICS[0], 2 * 86400)[0]
        self.assertEqual((round(whole.mean, 3), whole.peak), (56.667, 90))
        lines = h.export("a/b", day, day + 86400).splitlines()
        self.assertEqual([x.count(",") for x in lines], [len(history.METRICS)] * 3)
        keep = os.path.join(h.folder("a/b"), "notes.csv")
        with open(keep, "w") as f:
            f.write("mine")
        h.log('pc, "big"', "disk / is 91% full", day - 40 * 86400)
        h.log("pc", "Offline", day + 0.6 * 86400)
        self.assertEqual([(e.machine, e.text) for e in h.events()], [('pc, "big"', "disk / is 91% full"), ("pc", "Offline")])
        self.assertEqual([e.text for e in h.events("pc")], ["Offline"])
        h.prune(30, day + 30.5 * 86400)
        self.assertEqual([e.machine for e in h.events()], ["pc"])
        self.assertEqual(len(h.readings("a/b", day - 86400, day + 86400)), 2)
        self.assertTrue(os.path.exists(keep), "other files are left alone")

    def test_renaming(self):
        """To a name that has history of its own: a shared day is merged, the rest is moved."""
        day, h = self.DAY, self.h
        for m, t, cpu in (("old", day + 60, 0.1), ("new", day + 180, 0.2), ("old", day + 300, 0.3), ("old", day + 86460, 0.4)):
            h.add(m, model.Sample(cpu=cpu), t)
            h.add(m, model.Sample(cpu=cpu), t + 60)
        h.log("old", 'disk "x", full', day + 100)
        h.log("other", "Offline", day + 100)
        h.rename("old", "new")
        h.add("new", model.Sample(cpu=0.5), day + 1.5 * 86400)
        both = h.readings("new", day, day + 2 * 86400)
        self.assertEqual([round(r.values[0]) for r in both], [10, 10, 20, 20, 30, 30, 40, 40])
        self.assertEqual([r.time for r in both], sorted({r.time for r in both}))
        self.assertFalse(os.path.exists(h.folder("old")))
        self.assertEqual([(e.machine, e.text) for e in h.events()], [("new", 'disk "x", full'), ("other", "Offline")])
        h.rename("new", "New")
        self.assertEqual(len(h.readings("New", day, day + 2 * 86400)), len(both), "only capitals change")
        self.assertIn("New", os.listdir(h.root))
        h.rename("nobody", "x")
        self.assertEqual(len(h.events()), 2)

    def test_same_files_as_the_mac(self):
        """A file written by the macOS app, with a column this version does not know."""
        os.makedirs(self.h.folder("NAS"))
        with open(self.h.folder("NAS") + "/2026-12-30.csv", "w") as f:
            f.write("time,new,memory,cpu\n2026-12-30T00:01:00Z,1.0,25.0,12.5\n2026-12-30T00:02:00Z,1.0,,13.0\nbroken")
        self.assertEqual([r.values[:3] for r in self.h.readings("NAS", self.DAY, self.DAY + 3600)], [[12.5, 25.0, None], [13.0, None, None]])

    def test_day_from_an_older_version(self):
        day, h = self.DAY, self.h
        os.makedirs(h.folder("A"))
        with open(h.folder("A") + "/2026-12-30.csv", "w") as f:
            f.write("time,cpu,memory,gpu,cpu_temp,gpu_temp,disk_busy,disk_read,disk_write,net_in,net_out\n2026-12-30T00:01:00Z,12.5,,3.0,,,,,,,7.0\n")
        self.assertTrue(history.HEADER.startswith("time,cpu,memory,gpu,cpu_temp,gpu_temp,disk_busy,disk_read,disk_write,net_in,net_out,"), "new columns come last")
        for m in (5, 6, 7):
            h.add("A", model.Sample(cpu=0.5, tx=9, gpus=[model.GPU(0.1, 6, 24, 50)]), day + m * 60)
        out = next(i for i, m in enumerate(history.METRICS) if m.key == "net_out")
        self.assertEqual([(r.values[0], r.values[out], r.values[-1]) for r in h.readings("A", day, day + 3600)], [(12.5, 7, None), (50, 9, 25), (50, 9, 25)])
        self.assertEqual((h.oldest("A"), h.oldest("nobody")), (day, None))
        self.assertEqual(sorted(m.key for m in history.SHOWN), sorted(m.key for m in history.METRICS))

    def test_colors_of_graphs(self):
        at = {m.key: m.levels(lambda limit: 0 if limit.key == "gpuTemp" else 60) for m in history.METRICS}
        self.assertEqual((at["cpu"], at["gpu_memory"], at["cpu_temp"], at["net_in"]), ((75, 90), (75, 90), (48, 60), None))
        self.assertEqual([round(v, 1) for v in at["gpu_temp"]], [69.6, 87], "a limit that is off")

    def test_periods(self):
        """The same steps as in Tests/main.swift. The clock says 1,000,000."""
        now, p = 1_000_000, history.Period()

        def at(start, end):
            self.assertEqual(p.range(now), (start, end))
        at(now - 86400, now)
        self.assertTrue(p.is_latest(now))
        p.earlier(now)
        p.earlier(now)
        at(now - 3 * 86400, now - 2 * 86400)
        self.assertFalse(p.is_latest(now))
        p.later(now)
        p.later(now)
        self.assertIsNone(p.end, "back to moving along")
        p.earlier(now)
        p.choose("hour", now)
        at(now - 3600, now)
        p.earlier(now)
        p.choose("custom", now)
        at(992_760, 996_360)
        p.set_start(900_000, now)
        at(900_000, 996_360)
        p.set_end(950_000, now)
        at(900_000, 950_000)
        p.set_start(960_000, now)
        at(960_000, now)
        p.set_end(950_000, now)
        at(910_000, 950_000)
        p.later(now)
        at(950_000, 990_000)
        p.later(now)
        at(960_000, now)
        p.set_start(now + 500, now)
        at(now - 60, now)
        buckets = []
        for choice in history.CHOICES:
            p = history.Period()
            p.choose(choice, now)
            buckets.append(p.bucket)
        self.assertEqual(buckets, [60, 120, 300, 3600, 14400, 300])

    def test_folder_names(self):
        for name in ("../x", ".", "/etc", "a\0b", ""):
            self.assertEqual(os.path.dirname(os.path.abspath(self.h.folder(name))), self.h.root, name)

    def test_chart_numbers(self):
        self.assertEqual([history.round_top(v) for v in (180 * 2**20, 1010, 0)], [200 * 2**20, 1024, 1])
        for days, step in ((1, 6), (7, 48), (30, 168)):
            marks = history.ticks(self.DAY - days * 86400, self.DAY)
            self.assertTrue(3 <= len(marks) <= 6, marks)
        for minutes in (1, 2, 7, 60, 360, 600, 1440, 3000, 5000, 10080, 43200, 525600):
            marks = history.ticks(self.DAY - minutes * 60, self.DAY)
            self.assertTrue(1 <= len(marks) <= 6, (minutes, marks))


class Adding(unittest.TestCase):
    def new(self, **fields):
        return newmachine.NewMachine(**{"name": "Box", "address": "box.example.com", **fields})

    def test_ssh(self):
        self.assertEqual(self.new(name=" Box ").config, model.HostConfig("Box", ssh=["box.example.com"]))
        self.assertEqual(self.new(user="me", port="2222", key="~/.ssh/k").config.ssh, ["-i", "~/.ssh/k", "-p", "2222", "me@box.example.com"])
        self.assertIsNone(self.new(user="me", port="2222").problem([]))
        self.assertIsNotNone(self.new().problem([model.HostConfig("box")]), "same name")
        for bad in ({"address": "-oProxyCommand=x"}, {"address": "a b"}, {"address": ""}, {"user": "-x"}, {"user": "a@b"}, {"port": "0"}, {"port": "70000"}, {"port": "x"}, {"name": " "}):
            self.assertIsNotNone(self.new(**bad).problem([]), bad)

    def test_other_kinds(self):
        nas = self.new(kind="synology", address="10.0.0.2", login_user="u", login_auth="12345678", login_priv="1234567")
        self.assertIsNotNone(nas.problem([]), "short password")
        nas.login_priv = "12345678"
        self.assertEqual((nas.problem([]), nas.config), (None, model.HostConfig("Box", snmp="10.0.0.2")))
        self.assertNotIn("12345678", repr(nas))
        here = self.new(kind="local", address="")
        self.assertIsNone(here.problem([]))
        self.assertIsNotNone(here.problem([model.HostConfig("x", local=True)]))

    def test_saving_a_key(self):
        with tempfile.TemporaryDirectory() as d:
            for start, expected in (("old key", "old key\nnew key\n"), ("old key\n", "old key\nnew key\n"), (None, "new key\n")):
                path = d + "/new/known_hosts"
                if start:
                    path = d + "/known"
                    with open(path, "w") as f:
                        f.write(start)
                newmachine.save_key(newmachine.ServerKey("new key", "", path))
                with open(path) as f:
                    self.assertEqual(f.read(), expected)
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

    @unittest.skipUnless(os.path.exists("/usr/sbin/sshd"), "needs sshd")
    def test_unknown_server(self):
        """Refused at first, then trusted, against an SSH server of its own on localhost."""
        d = tempfile.mkdtemp(prefix="outpost-ssh-")
        self.addCleanup(shutil.rmtree, d)
        for key in ("host", "good"):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{d}/{key}"], check=True)
        shutil.copy(d + "/good.pub", d + "/allowed")
        with open(d + "/conf", "w") as f:
            f.write(f"ListenAddress 127.0.0.1\nPort 16122\nHostKey {d}/host\nAuthorizedKeysFile {d}/allowed\nPasswordAuthentication no\n"
                    "KbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\nPidFile none\n")
        server = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", d + "/conf"], stderr=subprocess.DEVNULL)
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
        time.sleep(0.5)
        ssh = ["-p", "16122", "-i", d + "/good", "-o", f"UserKnownHostsFile={d}/known", "-F", "none", "127.0.0.1"]
        with open(store.resource("collector.sh"), "rb") as f:
            loop, h = FakeLoop(), monitor.HostMonitor(model.HostConfig("A", ssh=ssh), None, f.read(), lambda a: None)
        h.loop = loop
        self.addCleanup(h.stop)
        h.start()
        loop.until(lambda: h.status == monitor.DENIED)
        self.assertIn("Host key verification failed", h.last_error)
        key = newmachine.fetch_key(ssh)
        shown = subprocess.run(["ssh-keygen", "-lf", d + "/host.pub"], capture_output=True, text=True).stdout.split()[1]
        self.assertEqual((key.fingerprint, key.file), (shown, d + "/known"))
        newmachine.save_key(key)
        h.start()
        loop.until(lambda: h.status == monitor.LIVE, 20)
        with self.assertRaises(newmachine.UseTerminal):
            newmachine.fetch_key(["-J", "other", *ssh])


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

    def test_add_and_remove(self):
        here = model.HostConfig("This computer", local=True)
        more = model.adding('[{"name":"A","ssh":["a"],"color":"red"}]', here)
        self.assertEqual(more, '[\n  { "name": "A", "color": "red", "ssh": ["a"] },\n  { "name": "This computer", "local": true }\n]\n')
        self.assertEqual(model.parse_hosts(model.removing(more, "A")), [here])

        self.assertEqual(model.renaming(more, "A", "Z"), more.replace('"A"', '"Z"'))
        self.assertEqual([bool(newmachine.rename_problem("A", new, ["A", "B"])) for new in (" a ", "b", " ", "C")], [False, True, True, False])

    def test_terminal(self):
        """The arguments arrive unchanged, and only a failed connection keeps the window open."""
        odd = ["-p", "2222", "me@box", "it's $HOME `x`; \"q\" %"]
        was = monitor.SSH
        self.addCleanup(setattr, monitor, "SSH", was)
        monitor.SSH = "/usr/bin/printf"
        self.assertEqual(subprocess.run(newmachine.terminal_command(["%s|", *odd]), capture_output=True, text=True).stdout, "|".join(odd) + "|")
        monitor.SSH = "/bin/sh"
        for code, waits in (0, False), (3, False), (255, True):
            r = subprocess.run(newmachine.terminal_command(["-c", f"exit {code}"]), stdin=subprocess.DEVNULL, capture_output=True, text=True)
            self.assertEqual((r.returncode, "Press Enter" in r.stdout), (code, waits))
        command = newmachine.terminal_command(["-i", "~/k", "h"])
        self.assertEqual(command[-5:], ["-o", "IdentitiesOnly=yes", "-i", os.path.expanduser("~/k"), "h"], "only the given key is offered")

    def test_bad_files(self):
        for bad in ("[{", "{}", '[{"ssh":["a"]}]', '[{"name":"A","ssh":"a"}]', '[{"name":"A","snmp":5}]', '[{"name":"A","local":"yes"}]'):
            with self.assertRaises(ValueError):
                model.parse_hosts(bad)
        with self.assertRaises(ValueError):
            model.reordered("[{", ["A"])

    def test_example_file(self):
        with open(store.resource("hosts.example.json")) as f:
            self.assertEqual([h.local for h in model.parse_hosts(f.read())], [None, None, True])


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
            ["cores 4", "uptime 102.00 1", "io nvme0n1 5000000 2000000 1500", "io sdb 1 1 1", "proc 200.0 2048 3 my worker", "gproc 100 llama", "gproc 50 llama",
             "array md0 ok", "array md1 DEGRADED"],
            ["uptime 104 1", "containers"])
        self.assertEqual(first.drive_io, [])
        self.assertEqual(linux.drive_io, [model.DiskIO("nvme0n1", 2_000_000, 1_000_000, 0.5), model.DiskIO("sdb")], "a new drive has no speed yet")
        self.assertEqual((linux.io_total, linux.busiest), (3_000_000, 0.5))
        self.assertEqual([c.name for c in linux.containers], ["web", "old job", "db"], "kept between lists")
        self.assertEqual(linux.warnings, ["md1: DEGRADED", "Container db: unhealthy"])
        self.assertEqual(none.containers, [])
        self.assertEqual(linux.programs, [model.Program("my worker", 0.5, 2097152, 3)], "a share of all cores")
        self.assertEqual(linux.gpu_programs, [model.Program("llama", None, 150 * 1048576, 2)], "added up")
        self.assertEqual((none.programs, none.gpu_programs), (linux.programs, linux.gpu_programs), "kept between lists")

    def test_upkeep_and_container_use(self):
        first, kept, unlisted, late = self.feed(
            ["cores 4", "uptime 200.00 1", "containers", "container running|Up 2 days|web", "container exited|Exited (0) 3 days ago|old",
             "cuse 200.00 1000000 104857600 web", "upkeep", "restart libc6 linux-base", "updates 10 5", "services",
             "failed 1798008749 run-p1.scope nice", "failed 0 backup.service "],
            ["cores 4", "uptime 206.00 1", "cuse 206.00 13000000 209715200 web"],
            ["uptime 208 1", "upkeep"], ["uptime 240 1"])
        self.assertIsNone(first.containers[0].cpu)
        web, old = kept.containers
        self.assertEqual((web.cpu, web.memory, old.cpu), (0.5, 200 * 1048576, None), "a share of the machine")
        failed = [model.FailedService("run-p1.scope", "nice", 1798008749), model.FailedService("backup.service")]
        self.assertEqual(kept.upkeep, model.Upkeep(["libc6", "linux-base"], 10, 5, failed), "kept between looks")
        self.assertEqual(unlisted.upkeep, model.Upkeep(failed=failed), "services that can't be listed stay as they were")
        self.assertIsNone(late.containers[0].cpu, "old use is not shown")

    def test_messages(self):
        u = model.Upkeep(["libc6"], 10, 5, [model.FailedService("a", since=7), model.FailedService("b")])

        def texts(*keys):
            return [m.text for m in u.messages(keys)]
        self.assertEqual(texts(), ["Restart needed", "5 security updates", "2 failed services"])
        a, b = u.messages()[2].keys
        self.assertEqual((texts(a)[2:], texts(a, b)[2:]), (["1 failed service"], []))
        everything = [k for m in u.messages() for k in m.keys]
        u.security, u.failed = 6, u.failed + [model.FailedService("new", since=7)]
        self.assertEqual(texts(*everything), ["6 security updates", "1 failed service"], "what changed comes back")
        s = model.Sample(arrays=[model.DiskArray("md1", "DEGRADED", True)])
        self.assertEqual((s.messages(), s.messages((), ["md1: DEGRADED"])), ([model.Message(["md1: DEGRADED"], "md1: DEGRADED", True)], []))
        self.assertEqual(model.drive_summary([model.Drive("1", temp=34), model.Drive("2", trouble="FAILING", temp=41)]), "1 of 2 drives healthy")
        self.assertEqual((model.drive_summary([]), model.drive_summary([model.Drive("1", temp=34)])), (None, "1 drive healthy"))
        self.assertEqual([model.drive_temps([model.Drive(str(t), temp=t) for t in temps]) for temps in ([34.6, 41, None], [34, 34], [])], [[34, 41], [34], []])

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

    def test_pace(self):
        self.addCleanup(setattr, monitor.HostMonitor, "every", 2)
        h = self.host("head -2 >&2; exec sleep 60")
        h.start()
        first = h._process
        h.cpu_history = [0.5]
        monitor.HostMonitor.every = 10
        h.pace_changed()
        self.assertNotEqual(first.wait(5), 0, "the old connection is closed")
        self.assertEqual(h.cpu_history, [])
        self.assertEqual((h.history_length(), h.recent_length(), h.lists_every()), (18, 6, 10))
        h = self.host('read -r line; echo "$line" >&2; exit 255')
        h.start()
        self.loop.until(lambda: h.status == monitor.OFFLINE)
        self.assertEqual(h.message, "every=10", "the script is told the pace")
        h.stop()
        h.pace_changed()
        self.assertIsNone(h._process, "a machine that is not connected is left alone")

    def test_saved_pace(self):
        self.addCleanup(setattr, monitor.HostMonitor, "every", 2)
        for saved, used in ((5, 5), (3, 2), ("10", 2), (0, 2)):
            with open(self.dir.name + "/settings.json", "w") as f:
                json.dump({"updateEvery": saved}, f)
            store.Store(self.loop, lambda a: None, folder=self.dir.name)
            self.assertEqual(monitor.HostMonitor.every, used)

    def test_this_computer_without_ssh(self):
        h = self.host("exit 1", local=True)
        h.start()
        self.loop.until(lambda: h.sample, 20)
        p = h._process
        self.assertFalse(os.path.exists(self.dir.name + "/log"), "ssh is not used")
        h.stop()
        p.wait(5)
        time.sleep(0.3)
        left = subprocess.run(["ps", "-A", "-o", "pgid=,command="], capture_output=True, text=True).stdout
        self.assertEqual([x for x in left.splitlines() if x.split()[0] == str(p.pid) and "<defunct>" not in x], [], "nothing is left running")

    def test_refused_login_is_never_retried(self):
        for text in ("u@h: Permission denied (publickey).", "Received disconnect: Too many authentication failures", "Host key verification failed."):
            with self.subTest(text):
                h = self.host(f'echo "{text}" >&2; exit 255')
                h.start()
                self.loop.until(lambda: h.status == monitor.DENIED)
                self.assertEqual(self.loop.timers, [])
                self.assertIn(text, h.last_error)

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
        self.assertEqual((s.hosts, s.error), ([], None))
        self.assertIsNone(s.add(model.HostConfig("New", ssh=None)))
        self.assertEqual([h.config.name for h in self.reloaded().hosts], ["New"])
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write("[{")
        s.reload()
        self.assertEqual(s.hosts, [])
        self.assertIn("hosts.json", s.error)

    def reloaded(self):
        s = self.store()
        s.reload()
        return s

    def test_remove(self):
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write('[{"name":"A"},{"name":"N1","snmp":"10.0.0.2"},{"name":"N2","snmp":"10.0.0.2"}]')
        s = self.reloaded()
        self.assertEqual([s.remove(h) for h in list(s.hosts)], [None, None, "10.0.0.2"], "a login is kept while another machine uses it")
        self.assertEqual(self.reloaded().hosts, [])

    def test_rename(self):
        s = self.reloaded()
        renamed = []
        s.on_rename = lambda old, new: renamed.append((old, new))
        s.history = history.HistoryStore(self.dir.name + "/history")
        s.log("A", "Offline")
        s.settings.toggle("menuBarHidden", "A", True)
        s.settings.set_label("A", "One")
        s.settings.set_label("New", "earlier")
        s.settings.set_limit(problems.LIMITS[0], "A", 80)
        s.settings.show_graph("gpu", "A", True)
        self.assertTrue(s.rename(s.hosts[0], "b"))
        self.assertIsNone(s.rename(s.hosts[0], "A "))
        self.assertIsNone(s.rename(s.hosts[0], " New "))
        again = self.reloaded()
        self.assertEqual([h.config.name for h in again.hosts], ["New", "B", "A2"])
        for x in s.settings, again.settings:
            self.assertEqual((x["menuBarHidden"], x.label("New"), x.label("A"), x.limit(problems.LIMITS[0], "New"), x.shows_graph("gpu", "New")), (["New"], "One", "A", 80, True))
        self.assertEqual(([e.machine for e in s.history.events()], renamed), (["New"], [("A", "New")]))
        cpu = store.Settings(self.dir.name + "/other.json")
        cpu.rename("cpu", "x")
        self.assertEqual(cpu["menuBarGraphs"], ["cpu", "memory", "disk"], "a machine can be named after a graph")

    def test_rename_in_the_file(self):
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write('[{"name":"A","snmp":"10.0.0.2"},{"name":"B","snmp":"10.0.0.3"}]')
        s = self.reloaded()
        s.settings.set_label("A", "One")
        with open(self.dir.name + "/hosts.json", "w") as f:
            f.write('[{"name":"Z","snmp":"10.0.0.2"},{"name":"B","snmp":"10.0.0.3"},{"name":"C","snmp":"10.0.0.4"}]')
        s.reload()
        s.stop()
        self.assertEqual((s.settings["menuBarLabels"], [h.config.name for h in s.hosts]), ({"Z": "One"}, ["Z", "B", "C"]))

    def test_dismissing(self):
        s, bad = self.reloaded(), model.Sample(arrays=[model.DiskArray("md1", "DEGRADED", True)])
        h = s.hosts[0]
        h._accept(bad)
        s.show_problems("A", [model.Message(["cpuTemp CPU"], "CPU is at 96°C", True)])
        s.settings.set_dismissed("A", ["md1: DEGRADED", "cpuTemp CPU"])
        h._accept(bad)
        self.assertEqual((view.messages(h, s.settings), len(h.messages())), ([], 2))
        s.show_problems("A", [])
        h._accept(bad)
        self.assertEqual(self.store().settings["dismissedMessages"], {"A": ["md1: DEGRADED"]}, "it is over, so it shows the next time")
        h._accept(model.Sample())
        self.assertEqual(self.store().settings["dismissedMessages"], {})

    def test_labels_and_limits(self):
        s, limit = self.store().settings, problems.LIMITS[0]
        self.assertEqual((s.label("Desk"), s.limit(limit, "Desk")), ("D", 95))
        s.set_label("Desk", " Main machine 2 ")
        s.set_limit(limit, "Desk", 0)
        s = self.store().settings
        self.assertEqual((s.label("Desk"), s.limit(limit, "Desk"), s.limit(limit, "B"), s.limit(problems.LIMITS[1], "Desk")), ("Main machine", 0, 95, 87))
        s.set_label("Desk", "")
        self.assertEqual(s.label("Desk"), "D")

    def test_history_is_optional(self):
        s = self.reloaded()
        s.history = history.HistoryStore(self.dir.name + "/history")
        s.hosts[0].on_sample(model.Sample(cpu=0.5))
        s.settings["historyDays"] = 0
        s.hosts[1].on_sample(model.Sample(cpu=0.5))
        s.log("A", "Offline")
        self.assertEqual((list(s.history.minutes), s.history.events()), (["A"], []))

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

    def test_temperature_colors(self):
        def styles(key, *temps):
            return [view.heat(key, t, self.host, self.settings)[1] for t in temps]
        self.assertEqual(styles("cpuTemp", 75.9, 76, 94.9, 95), ["success", "warning", "warning", "error"])
        self.assertEqual(styles("driveTemp", 47, 48, 60), ["success", "warning", "error"], "drives run cooler")
        self.settings["alertLimits"] = {"Desk": {"cpuTemp": 60, "gpuTemp": 0}}
        self.assertEqual(styles("cpuTemp", 47, 60) + styles("gpuTemp", 60, 87), ["success", "error", "success", "error"], "own limit, and one that is off")
        self.host.sample.gpus = [model.GPU(0.1, 1, 2, 88)]
        meters = {r[1]: r[3] for r in view.rows(self.host, self.settings) if r[0] == "meter"}
        self.assertEqual((meters["CPU"], meters["GPU"]), (["4 cores", " · ", ("41°C", "success")], [("88°C", "error")]))

    def test_name_heat(self):
        def style(choice, cpu, gpu=None):
            self.settings["menuBarNameHeat"], s = choice, self.host.sample
            s.temp, s.gpus = cpu, [model.GPU(0, 0, 0, gpu)] if gpu else []
            return view.cells([self.host], self.settings)[0][3]
        self.assertEqual([style("off", 99), style("always", 50), style("warm", 50), style("warm", 50, 75), style("always", 95, 75), style("always", None)],
                         [None, "success", None, "warning", "error", None])
        def by(metric, choice="always"):
            self.settings["menuBarNameMetric"] = metric
            return style(choice, 99)
        self.host.sample.cpu = 0.8
        self.assertEqual([by("cpu"), by("cpu", "warm"), by("memory"), by("memory", "warm"), by("disk"), by("temperature"), by("nonsense")],
                         ["warning", "warning", "success", None, "warning", "error", "error"])
        self.assertIsNone(by("vram"), "no GPU")
        self.host.sample.cpu = 0.9
        self.assertEqual(by("cpu"), "error")
        by("temperature")
        self.host._fail(monitor.OFFLINE, "")
        self.assertIsNone(view.name_heat(self.host, self.settings), "an old temperature says nothing")

    def test_expanded_card(self):
        self.host.sample.programs = [model.Program(f"p{i}", i / 100, 100 - i, i) for i in range(7)]
        self.host.sample.containers = [model.Container("a", "running", "Up"), model.Container("b", "exited", "Exited (0)")]
        line, lists, more = view.rows(self.host, self.settings, expanded=True)[-3:]
        self.assertEqual(line, ("line", ""))
        self.assertEqual([x[0] for x in lists[2]], [("p6 ×6", "6.0%"), ("p0 ×0", "100 B")])
        self.assertEqual([len(x) for x in lists[2]], [5, 5])
        self.assertEqual(more[2], "Containers: 1 running, 1 not")
        self.assertEqual([p.name for p in view.programs(self.host.sample, "cpu")], ["p6", "p5", "p4", "p3", "p2", "p1"], "idle ones are left out")

    def test_messages_and_marks(self):
        s = self.host.sample
        s.drives, s.upkeep = [model.Drive("Drive 1", temp=30, trouble="FAILING")], model.Upkeep(security=1)
        rows = view.rows(self.host, self.settings, expanded=True)
        self.assertIn(("message", ("Drive 1: FAILING", True, ("Drive 1: FAILING",))), rows)
        self.assertIn(("note", "", ["0 of 1 drives healthy", " · ", ("30°C", "success")]), rows)
        self.assertEqual([m.text for m in view.messages(self.host, self.settings)], ["Drive 1: FAILING", "1 security update"])
        self.assertTrue(view.available("upkeep", s) and not view.available("upkeep", model.Sample()))
        self.settings.show_part("upkeep", "Desk", False)
        self.assertEqual([m.text for m in view.messages(self.host, self.settings)], ["Drive 1: FAILING"], "urgent ones always show")
        self.assertEqual(view.trouble(self.host, self.settings), "Drive 1: FAILING")
        self.host._fail(monitor.DENIED, "Refused")
        self.assertEqual(view.trouble(self.host, self.settings), "Can't connect")

    def test_health(self):
        self.host.sample.upkeep = model.Upkeep(["a", "b"], 3, 0, [model.FailedService("x", since=5), model.FailedService("run-1", "sh", 9)])
        restart, updates, failed = view.health(self.host, self.settings)
        self.assertEqual(restart[1], [(False, "Needed, for a, b", None)])
        self.assertEqual(updates[1], [(True, "3 waiting, 0 of them for security", None)])
        self.assertEqual(failed[1], [(False, "run-1 (sh)", 9), (False, "x", 5)], "newest first")
        self.host.config.snmp = "nas"
        self.host.sample.drives = [model.Drive("Drive 1", "HD", None, 30, 2), model.Drive("Drive 2", "SSD", "FAILING", life=90)]
        self.host.sample.arrays = [model.DiskArray("Volume 1")]
        dsm, drives, raid = view.health(self.host, self.settings)
        self.assertTrue(dsm[1][0][0])
        self.assertEqual(drives[3][1:], [[("Drive 1  HD", ""), ("Healthy", ""), ("30°C", "success"), ("2", "warning"), ("–", "")],
                                         [("Drive 2  SSD", ""), ("FAILING", "error"), ("–", ""), ("–", ""), ("90%", "")]])
        self.assertEqual(raid[1], [(True, "Volume 1: healthy", None)])

    def test_sorting_containers(self):
        s = model.Sample(containers=[model.Container("a", "running", "", 0.1, 5), model.Container("b", "running", "", 0.0, 9), model.Container("c", "dead", "")])
        self.assertEqual(["".join(c.name for _, c in view.containers(s, o)) for o in ("state", "cpu", "memory")], ["cab", "abc", "bac"])

    def test_card_columns(self):
        self.assertEqual(view.card_columns([False] * 5, 2), [0, 1, 0, 1, 0])
        self.assertEqual(view.card_columns([False, True, False, True], 2), [0, 1, 1, 0], "collapsed cards make room")
        self.assertEqual(view.card_columns([True, False], 1), [0, 0])

    def test_few_and_many_drives(self):
        def kinds(n):
            self.host.sample.volume_io, self.host.sample.drive_io = [], [model.DiskIO(f"sd{i}", 1.0, 2.0, 0.1) for i in range(n)]
            return [r[0] for r in view.rows(self.host, self.settings)][5:-1]
        self.assertEqual((kinds(2), kinds(4)), (["meter", "meter"], ["drives"]))

    def test_columns(self):
        self.assertEqual([view.columns(n, self.settings) for n in (1, 3, 4, 9)], [1, 1, 2, 2])
        self.settings["panelColumns"] = 3
        self.assertEqual([view.columns(n, self.settings) for n in (1, 2, 9)], [1, 2, 3])

    def test_summary(self):
        self.assertEqual(view.plain(view.summary(self.host, self.settings)), "4 cores · CPU 50% · memory 50 B of 100 B · 41°C · up 0h 0m")
        self.host._fail(monitor.OFFLINE, "no route")
        self.assertEqual(view.summary(self.host, self.settings), "Offline: no route")

    def test_top_bar(self):
        def cells():
            return view.cells([self.host], self.settings)
        bars = [("cpu", 0.5, [], "50%", "normal"), ("memory", 0.5, [], "50%", "normal"), ("disk", 0.8, [], "80%", "high")]
        self.assertEqual(cells(), [("D", True, bars, None)])
        self.host._fail(monitor.OFFLINE, "")
        self.assertEqual(cells(), [("D", False, bars, None)], "same width when offline")
        self.settings.toggle("menuBarHidden", "Desk", True)
        self.assertEqual(cells(), [])

    def test_top_bar_maximum(self):
        self.assertEqual([view.shown_range(*x) for x in ((5, 0, 0), (5, 5, 2), (5, 2, 0), (5, 2, 2), (5, 2, 9), (5, 2, -1), (0, 3, 1))],
                         [range(5), range(5), range(2), range(2, 4), range(3, 5), range(2), range(0)])
        hosts = []
        for name in "ABCD":
            h = monitor.HostMonitor(model.HostConfig(name), FakeLoop(), b"", lambda a: None)
            h._accept(model.Sample(cpu=0.5, mem_total=100, mem_avail=50, temp=40))
            hosts.append(h)

        def names(first=0):
            return [c[0] for c in view.cells(hosts, self.settings, first)]

        def rest():
            return view.cells(hosts, self.settings)[-1][3]
        self.assertEqual(names(3), list("ABCD"))
        self.settings["menuBarMost"] = 2
        self.assertEqual((names(), names(1), names(9)), (["A", "B", "+2"], ["B", "C", "+2"], ["C", "D", "+2"]))
        self.assertIsNone(rest())
        hosts[3].sample.upkeep = model.Upkeep(security=3)
        self.assertEqual(rest(), "warning", "something to do")
        self.settings["panelHidden"] = {"D": ["upkeep"]}
        self.assertIsNone(rest(), "not wanted for this machine")
        self.settings["menuBarNameHeat"], hosts[2].sample.temp = "always", 80
        self.assertEqual(rest(), "warning", "the color its name would have")
        hosts[2]._fail(monitor.OFFLINE, "")
        self.assertEqual(rest(), "error")
        self.assertEqual(view.cells(hosts, self.settings, 2)[-1], ("+2", True, [], None), "it can be seen now")
        self.settings["offlineAlertsMuted"] = ["C"]
        self.assertIsNone(rest(), "it is allowed to be offline")
        hosts[0]._fail(monitor.OFFLINE, "")
        self.assertIsNone(rest(), "A can be seen")
        self.settings.toggle("menuBarHidden", "D", True)
        self.assertEqual(names(), ["A", "B", "+1"], "machines that are switched off do not count")

    def test_gpu_memory_and_temperature(self):
        def bars():
            return [b[:2] + b[3:] for b in view.cells([self.host], self.settings)[0][2]]
        self.settings["menuBarMachineGraphs"], sample = {"Desk": ["temperature", "vram"]}, self.host.sample
        sample.temp, sample.gpus = 57, []
        self.assertEqual(bars(), [("temperature", 57 / 95, "57°", "normal")], "no GPU, no graph for it")
        sample.gpus = [model.GPU(0.1, 6, 24, 78), model.GPU(0.1, 23, 24, 50)]
        self.assertEqual(bars(), [("vram", 23 / 24, "96%", "critical"), ("temperature", 78 / 87, "78°", "high")], "the fullest, and the closest to its limit")
        self.settings["alertLimits"] = {"Desk": {"cpuTemp": 50}}
        self.assertEqual(bars()[1], ("temperature", 1.0, "57°", "critical"), "own limit")
        sample.temp, sample.gpus = None, []
        self.assertEqual(bars(), [])
        self.assertNotIn("vram", view.PARTS)

    def test_icon(self):
        try:
            from outpost_monitor import icon
        except ImportError:
            self.skipTest("needs pycairo")

        def width(style, place="beside", name=""):
            self.settings["menuBarStyle"], self.settings["menuBarNamePlace"] = style, place
            self.settings.set_label("Desk", name)
            return icon.Layout(view.cells([self.host], self.settings), self.settings).width
        self.assertTrue(27 <= width("bars") < width("lines") < width("numbers") < 110)
        self.assertGreater(width("bars", name="Desktop"), width("bars") + 20)
        self.assertLess(width("lines", "under", "Desktop"), width("lines", "beside", "Desktop") - 20)
        self.assertEqual(width("numbers", "under"), width("numbers"), "always beside numbers")
        for style, place in (("bars", "beside"), ("lines", "under"), ("numbers", "beside")):
            width(style, place, "Desk")
            self.assertIn('height="18px"', icon.svg(view.cells([self.host], self.settings), self.settings).decode())
        width("bars")
        def fills(coloring):
            self.settings["menuBarColor"] = coloring
            return icon.svg(view.cells([self.host], self.settings), self.settings)
        for coloring, slot in (("graph", "cpu"), ("load", "normal")):
            before = fills(coloring)
            self.settings.set_color(slot, "#123456")
            self.assertNotEqual(fills(coloring), before, "an own color is used")
        self.settings["menuBarNameHeat"], before = "always", fills("graph")
        self.host.sample.temp = 99
        self.assertNotEqual(fills("graph"), before, "a hot machine's name changes color")
        self.assertNotIn("#000", icon.svg([], self.settings).decode())


class Releases(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder)
        self.settings = store.Settings(os.path.join(self.folder, "settings.json"))
        self.loop, self.asked, self.answer = FakeLoop(), [], ("26.12.2", "")
        self.checker = self.make()

    def make(self, version="26.12.1"):
        return releases.ReleaseChecker(self.settings, self.loop, lambda: None, version, lambda: self.asked.append(1) or self.answer)

    def check(self, c):
        c.check()
        self.assertEqual(c.status, "Checking…")
        c.check()  # not twice at once
        self.loop.until(lambda: not c.checking)

    def test_versions(self):
        self.assertEqual([releases.numbers(t) for t in ("v26.12.1", "26.1.10", "26.12", "26.12.1-beta", "26.+1.1", "26..1", "", None)],
                         [(26, 12, 1), (26, 1, 10)] + [None] * 6)
        self.assertEqual([releases.newer(a, "26.9.10") for a in ("26.10.1", "27.1.1", "26.9.10", "26.9.9", "nonsense")], [True, True, False, False, False])
        self.assertIsNotNone(releases.numbers(releases.current()), "Resources/VERSION")

    def test_due(self):
        self.assertEqual([releases.due(200_000, t) for t in (0, 200_000 - 86400, 200_000 - 86399, 200_030, 300_000)], [True, True, False, False, True])

    def test_answers(self):
        self.assertEqual(releases.read(200, b'{"tag_name": "v26.12.1"}'), ("26.12.1", ""))
        self.assertEqual(releases.read(404, b""), ("", ""))
        for status, body in (200, b"[]"), (200, b"<html>"), (200, b'{"tag_name": "latest"}'), (403, b""), (500, b""):
            self.assertTrue(releases.read(status, body)[1], (status, body))

    def test_off_unless_asked(self):
        self.checker.tick()
        self.assertEqual((self.asked, self.checker.checking), ([], False))
        self.settings.set("checkForUpdates", True)
        self.checker.tick()
        self.loop.until(lambda: not self.checker.checking)
        self.checker.tick()
        self.assertEqual(self.asked, [1], "once a day")

    def test_news(self):
        self.check(self.checker)
        self.assertEqual((self.checker.news, self.checker.status), ("26.12.2", "Version 26.12.2 is available."))
        self.checker.skip()
        self.assertEqual((self.checker.news, self.make().news, self.checker.available), ("", "", "26.12.2"))
        self.answer = "27.1.1", ""
        self.check(self.checker)
        self.assertEqual(self.checker.news, "27.1.1", "dismissed only until the next one")
        self.settings = store.Settings(self.settings.path)
        self.assertEqual((self.make().news, self.make("27.1.1").news), ("27.1.1", ""), "remembered, and gone after updating")

    def test_failure(self):
        self.answer = "", "Could not reach GitHub: no network"
        self.check(self.checker)
        self.assertEqual((self.checker.status, self.settings["updateCheckedAt"]), (self.answer[1], 0), "tried again sooner")
        self.answer = "", ""
        self.check(self.checker)
        self.assertEqual(self.checker.status, releases.NONE)

    def test_request(self):
        """What is sent, to a server on this computer."""
        import http.server
        import threading
        seen = []

        class Server(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append({k.lower(): v for k, v in self.headers.items()})
                self.send_response(200 if self.path == "/ok" else 404)
                self.end_headers()
                self.wfile.write(b'{"tag_name": "26.12.3"}')

            def log_message(self, *_):
                pass
        with http.server.HTTPServer(("127.0.0.1", 0), Server) as s:
            threading.Thread(target=s.serve_forever, daemon=True).start()
            at = f"http://127.0.0.1:{s.server_port}"
            self.assertEqual([releases.ask(at + p) for p in ("/ok", "/none")], [("26.12.3", ""), ("", "")])
            s.shutdown()
        self.assertEqual(set(seen[0]), {"host", "connection", "accept-encoding", "user-agent", "accept-language", "accept"})
        self.assertEqual(seen[0]["user-agent"], "OutpostMonitor")
        self.assertIn("Could not reach GitHub", releases.ask(at + "/ok")[1])


if __name__ == "__main__":
    unittest.main()
