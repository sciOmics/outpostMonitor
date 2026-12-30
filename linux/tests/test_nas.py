# SPDX-License-Identifier: GPL-3.0-or-later
"""The SNMP reader against the simulated NAS that run.sh starts. The cases match Tests/main.swift."""
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from outpost_monitor import model, snmp  # noqa: E402
from outpost_monitor.synology import SynologyReader  # noqa: E402

PORT, MB = int(os.environ.get("NAS_PORT", 0)), 1048576


def reader(test, user="monitor", auth="testauth123", priv="testpriv123", port=PORT):
    r = SynologyReader("127.0.0.1", port, snmp.Credentials(user, auth, priv))
    test.addCleanup(r.client.close)
    return r


@unittest.skipUnless(PORT, "start this with run.sh")
class Logins(unittest.TestCase):
    def failure(self, kind, text, **login):
        with self.assertRaises(kind) as e:
            reader(self, **login).poll()
        self.assertEqual(str(e.exception), text)

    def test_refused_logins(self):
        self.failure(snmp.Refused, "SNMP username not recognized", user="nobody")
        self.failure(snmp.Refused, "Wrong SNMP password", auth="wrongwrong")
        self.failure(snmp.Unreachable, snmp.IGNORED, priv="wrongwrong")

    def test_snmp_off(self):
        self.failure(snmp.Unreachable, "SNMP is not running on the device", port=PORT + 1)

    def test_recovers_from_a_device_restart(self):
        c, oid = reader(self).client, "1.3.6.1.4.1.6574.1.2.0"
        c.get([oid])
        c.engine_time += 5000
        self.assertEqual(c.get([oid]), {oid: 41})


@unittest.skipUnless(PORT, "start this with run.sh")
class Readings(unittest.TestCase):
    def test_slow_readings(self):
        r = reader(self)
        r.set_pace(10)
        end = time.monotonic() + 25
        while time.monotonic() < end:
            s = r.poll()
            time.sleep(r.step)
        self.assertAlmostEqual(s.volume_io[0].read / MB, 100, delta=25)
        self.assertAlmostEqual(s.cpu, 0.25, delta=0.01)
        self.assertAlmostEqual(s.rx / MB, 10, delta=2.5)

    def test_readings(self):
        r = reader(self)
        end = time.monotonic() + 20
        s = r.poll()
        # Rates need two refreshes of the counters, which are 5 s apart.
        while time.monotonic() < end and None in (s.cpu, s.rx, *(v for d in s.volume_io + s.drive_io for v in (d.read, d.write))):
            time.sleep(1)
            s = r.poll()
        # Polling every second, a 5 s refresh is timed to within about 1 s.
        v = s.volume_io[0]
        self.assertAlmostEqual(v.read / MB, 100, delta=25)
        self.assertAlmostEqual(v.write / MB, 20, delta=5)
        self.assertEqual((v.name, v.busy), ("Volume 1", 0.64))
        self.assertEqual((s.volume_io[1].read, s.volume_io[1].write), (0, 0))
        self.assertEqual([d.name for d in s.drive_io], [f"sata{i}" for i in range(1, 6)])
        self.assertEqual(s.drive_io[2].busy, 0.63)
        self.assertAlmostEqual(s.cpu, 0.25, delta=0.01)
        self.assertAlmostEqual(s.mem_fraction, 0.25, delta=0.01)
        self.assertEqual([d.mount for d in s.disks], ["Volume 1", "Volume 2"])
        self.assertAlmostEqual(s.disks[0].total, 62.8e12)
        self.assertEqual(s.warnings, ["Storage Pool 1: DEGRADED", "Drive 5: health warning"])
        self.assertEqual(len(s.drives), 5)
        self.assertEqual(s.drives[4], model.Drive("Drive 5", "WD120EFBX", "health warning", 38, 8, None))
        self.assertEqual([m.text for m in s.upkeep.messages()], ["DSM update ready"])
        self.assertAlmostEqual(s.rx / MB, 10, delta=2.5)
        self.assertEqual((s.temp, s.cores, s.load), (41, 4, "1.23  0.98  0.76"))


if __name__ == "__main__":
    unittest.main()
