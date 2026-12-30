#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""snmpd pass_persist script that imitates a Synology NAS with known activity.

Counters refresh every 5 seconds, as on a real NAS. Volume 1 reads 100 MB/s and
writes 20 MB/s, Volume 2 is idle, CPU is 25% busy, network is 10 MB/s in, 2 MB/s out.
"""
import sys, time
MB = 1048576
U, S = "1.3.6.1.4.1.2021", "1.3.6.1.4.1.6574"

def table():
    real = time.time() % 1e6
    t = int(real / 5) * 5
    r = {}
    def put(o, kind, v): r[tuple(map(int, o.split(".")))] = (kind, str(v))
    for i in range(1, 5): put(f"1.3.6.1.2.1.25.3.3.1.2.{i}", "integer", 25)
    put("1.3.6.1.2.1.25.1.1.0", "timeticks", int(real * 100))
    for i, n in enumerate(["lo", "eth0", "eth1", "bond0"], 1):
        x = "1.3.6.1.2.1.31.1.1.1"
        on = n in ("eth0", "bond0")
        put(f"{x}.1.{i}", "string", n)
        put(f"{x}.6.{i}", "counter64", on * 10 * MB * t)
        put(f"{x}.10.{i}", "counter64", on * 2 * MB * t)
    for k, v in {3: 4194304, 4: 4000000, 5: 16000000, 6: 2000000, 14: 1000000, 15: 9000000}.items():
        put(f"{U}.4.{k}.0", "integer", v)
    for i, v in enumerate((123, 98, 76), 1): put(f"{U}.10.1.5.{i}", "integer", v)
    for k, share in {50: 60, 51: 10, 52: 30, 53: 280, 54: 20}.items():
        put(f"{U}.11.{k}.0", "counter", (share * t) % 2**32)
    put(f"{S}.1.2.0", "integer", 41)
    for i, (n, st, free, tot) in enumerate([("Volume 1", 1, 28_800, 62_800), ("Volume 2", 1, 300, 448),
                                            ("Storage Pool 1", 11, 0, 63_000)], 1):
        put(f"{S}.3.1.1.2.{i}", "string", n); put(f"{S}.3.1.1.3.{i}", "integer", st)
        put(f"{S}.3.1.1.4.{i}", "counter64", free * 10**9); put(f"{S}.3.1.1.5.{i}", "counter64", tot * 10**9)
    for i in range(1, 6):
        for k, v in {2: f"Disk {i}", 3: "WD120EFBX", 12: f"Drive {i}"}.items(): put(f"{S}.2.1.1.{k}.{i}", "string", v)
        for k, v in {5: 1, 6: 33 + i, 9: 8 if i == 5 else 0, 11: -1, 13: 2 if i == 5 else 1}.items(): put(f"{S}.2.1.1.{k}.{i}", "integer", v)
    put(f"{S}.1.5.4.0", "integer", 1)
    def io(b, rows):
        for i, (n, rd, wr, la) in enumerate(rows, 1):
            put(f"{b}.2.{i}", "string", n); put(f"{b}.8.{i}", "integer", la)
            put(f"{b}.3.{i}", "counter", rd * MB * t % 2**32); put(f"{b}.4.{i}", "counter", wr * MB * t % 2**32)
            put(f"{b}.12.{i}", "counter64", rd * MB * t); put(f"{b}.13.{i}", "counter64", wr * MB * t)
    io(f"{S}.101.1.1", [(f"sata{d}", 25, 7, 60 + d) for d in range(1, 6)] + [("synoboot", 0, 0, 0)])
    io(f"{S}.102.1.1", [("/dev/vg1/volume_1", 100, 20, 64), ("/dev/vg2/volume_2", 0, 0, 0)])
    return r

while True:
    cmd = sys.stdin.readline().strip()
    if not cmd: break
    if cmd == "PING": print("PONG", flush=True); continue
    o = tuple(map(int, sys.stdin.readline().strip().strip(".").split(".")))
    r = table()
    if cmd == "getnext": o = min((k for k in r if k > o), default=None)
    if o in r: print("." + ".".join(map(str, o)), *r[o], sep="\n", flush=True)
    else: print("NONE", flush=True)
