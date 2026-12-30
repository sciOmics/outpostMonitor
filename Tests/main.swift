// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

var failed = 0
func check(_ name: String, _ ok: Bool, _ got: Any = "") { print(ok ? "ok  " : "FAIL", name, ok ? "" : "got \(got)"); if !ok { failed += 1 } }
func near(_ a: Double?, _ b: Double, _ tol: Double = 0.02) -> Bool { a.map { abs($0 - b) <= max(abs(b) * tol, 0.001) } ?? false }
let mb = 1_048_576.0, port = UInt16(CommandLine.arguments[1])!

// Published example from RFC 3414 A.3.2.
let key = SNMPClient.localizedKey("maplesyrup", [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2])
check("RFC 3414 key", key.map { String(format: "%02x", $0) }.joined() == "6695febc9288e36282235fc7151f128497b38f3f")

var g = RateGroup()
_ = g.update(["v": [4_294_967_000]], at: 0, wraps: true); _ = g.update(["v": [4_294_967_100]], at: 5, wraps: true)
check("32-bit counter wrap", g.update(["v": [104]], at: 10, wraps: true)["v"]?[0] == 60)
check("holds rate between refreshes", g.update(["v": [104]], at: 12, wraps: true)["v"]?[0] == 60)
check("falls to zero when idle", g.update(["v": [104]], at: 40, wraps: true)["v"]?[0] == 0)
check("volume names", SynologyReader.volumeName("/dev/vg1/volume_1") == "Volume 1" && SynologyReader.volumeName("dm-3") == "dm-3")

// Offline alerts, one tick every 5 seconds from `from` to `to`. Returns every announcement.
func play(_ t: inout OfflineTracker, _ from: Int, _ to: Int, _ live: [String: Bool], online: Bool = true) -> [String] {
    stride(from: from, to: to, by: 5).flatMap { now -> [String] in
        let r = t.tick(Double(now), live: live, online: online)
        return (r.down.isEmpty ? [] : ["down " + r.down.joined(separator: "+")]) + (r.back.isEmpty ? [] : ["back " + r.back.joined(separator: "+")])
    }
}
let up = ["a": true, "b": true]
var t = OfflineTracker()
_ = play(&t, 0, 20, up)
check("short drop is ignored", play(&t, 20, 70, ["a": false, "b": true]) + play(&t, 70, 90, up) == [])
let once = play(&t, 90, 300, ["a": false, "b": true])
check("offline is announced once", once == ["down a"], once)
check("return is announced", play(&t, 300, 320, up) == ["back a"])
t = OfflineTracker(); _ = play(&t, 0, 20, up)
let group = play(&t, 20, 35, ["a": false, "b": true]) + play(&t, 35, 200, ["a": false, "b": false])
check("machines dropping together are one alert", group == ["down a+b"], group)
t = OfflineTracker(); _ = play(&t, 0, 20, up)
let off1 = play(&t, 20, 300, ["a": false, "b": false], online: false)
check("quiet while the Mac has no network", off1 == [], off1)
check("quiet when it reconnects in time", play(&t, 300, 340, ["a": false, "b": false]) + play(&t, 340, 360, up) == [])
t = OfflineTracker(); _ = play(&t, 0, 20, up); _ = play(&t, 20, 40, ["a": false, "b": true])
check("sleep does not count as offline", play(&t, 9000, 9040, ["a": false, "b": true]) == [])
t = OfflineTracker()
check("offline since launch stays quiet", play(&t, 0, 300, ["a": false, "b": true]) == [])
t = OfflineTracker(); _ = play(&t, 0, 20, up); _ = play(&t, 20, 100, ["a": false, "b": true])
check("muting while offline sends nothing", play(&t, 100, 200, ["b": true]) + play(&t, 200, 220, up) == [])

check("volumes named by order", SynologyReader.nameVolumes([1: "md3", 2: "dm-1"], [1: "Volume 2", 2: "Volume 1", 3: "Storage Pool 1"]) == [1: "Volume 2", 2: "Volume 1"])
check("known volume names are kept", SynologyReader.nameVolumes([1: "/dev/vg1/volume_1", 2: "dm-4"], [1: "Volume 1", 2: "Volume 3"]) == [1: "Volume 1", 2: "Volume 3"])
check("volumes that do not add up keep their device names", SynologyReader.nameVolumes([1: "md3"], [1: "Volume 1", 2: "Volume 2"]) == [1: "md3"])
check("colors survive saving", NSColor(hex: "#1A2BFF")?.hex == "#1A2BFF" && NSColor(hex: "red") == nil && NSColor(hex: "#12345") == nil && NSColor(hex: "#+12345") == nil)
let agentID = "io.github.sciomics.outpost-test-\(ProcessInfo.processInfo.processIdentifier)"
do {
    check("login item starts off", !LoginItem.isOn(agentID, "/a/b"))
    try LoginItem.set(true, agentID, "/a/b")
    check("login item on, for this copy only", LoginItem.isOn(agentID, "/a/b") && !LoginItem.isOn(agentID, "/other"))
    try LoginItem.set(false, agentID, "/a/b"); try LoginItem.set(false, agentID, "/a/b")
    check("login item off", !LoginItem.isOn(agentID, "/a/b") && !FileManager.default.fileExists(atPath: LoginItem.file(agentID).path))
} catch { check("login item", false, error) }
let list = Data(#"[{"name":"A","ssh":["-i","~/.ssh/id","u@h"]},{"snmp":"10.0.0.2","name":"NAS","note":{"x":1}},{"name":"C","ssh":["c"]}]"#.utf8)
let moved = (try? MachineList.reordered(list, ["A", "C", "NAS"])) ?? Data(), again = (try? JSONSerialization.jsonObject(with: moved) as? [[String: Any]]) ?? []
check("reorder machine list", (try? JSONDecoder().decode([HostConfig].self, from: moved))?.map(\.name) == ["A", "C", "NAS"], String(decoding: moved, as: UTF8.self))
check("reorder keeps every setting", (again.last?["note"] as? [String: Int]) == ["x": 1] && (again.first?["ssh"] as? [String]) == ["-i", "~/.ssh/id", "u@h"])
check("reorder keeps machines it was not told about", (try? JSONDecoder().decode([HostConfig].self, from: MachineList.reordered(list, ["C"])))?.map(\.name) == ["C", "A", "NAS"])
check("reorder refuses a broken file", (try? MachineList.reordered(Data("[{".utf8), ["A"])) == nil)

func reader(_ u: String, _ a: String, _ p: String, _ port: UInt16) -> SynologyReader {
    SynologyReader(host: "127.0.0.1", port: port, credentials: SNMPCredentials(user: u, auth: a, priv: p))
}
func failure(_ r: SynologyReader) -> SNMPError? { do { _ = try r.poll(); return nil } catch { return error as? SNMPError } }
Thread.sleep(forTimeInterval: 0.5)
let wu = failure(reader("nobody", "testauth123", "testpriv123", port)), wa = failure(reader("monitor", "wrongwrong", "testpriv123", port))
check("wrong username", wu == .refused("SNMP username not recognized"), String(describing: wu))
check("wrong password", wa == .refused("Wrong SNMP password"), String(describing: wa))
let wp = failure(reader("monitor", "testauth123", "wrongwrong", port))
check("wrong privacy password", wp == .unreachable(SNMPClient.ignored), String(describing: wp)); print("     ->", wp?.message ?? "")
let off = failure(reader("monitor", "testauth123", "testpriv123", port + 1))
check("SNMP off", off == .unreachable("SNMP is not running on the device"), String(describing: off))

let c = SNMPClient(host: "127.0.0.1", port: port, credentials: SNMPCredentials(user: "monitor", auth: "testauth123", priv: "testpriv123"))
do {
    _ = try c.get(["1.3.6.1.4.1.6574.1.2.0"]); c.skewClock(by: 5000)
    check("recovers from a device restart", try c.get(["1.3.6.1.4.1.6574.1.2.0"]).values.first?.double == 41)
} catch { check("recovers from a device restart", false, error) }

let r = reader("monitor", "testauth123", "testpriv123", port)
do {
    var s = try r.poll()
    let t0 = SNMPClient.now
    var polls = 1
    while SNMPClient.now - t0 < 17 { Thread.sleep(forTimeInterval: 1); s = try r.poll(); polls += 1 }
    let a = SNMPClient.now; _ = try r.poll(); print(String(format: "     one poll takes %.0f ms", (SNMPClient.now - a) * 1000))
    // Polling every second, a 5 s refresh is timed to within about 1 s.
    check("volume 1 read 100 MB/s", near(s.volumeIO.first?.read, 100 * mb, 0.25), s.volumeIO)
    check("volume 1 write 20 MB/s", near(s.volumeIO.first?.write, 20 * mb, 0.25), s.volumeIO)
    print("     read", (s.volumeIO.first?.read ?? 0) / mb, "MB/s")
    check("volume 1 busy 64%", s.volumeIO.first?.name == "Volume 1" && s.volumeIO.first?.busy == 0.64)
    check("volume 2 idle", s.volumeIO.last?.read == 0 && s.volumeIO.last?.write == 0)
    check("five drives, no synoboot", s.driveIO.map(\.name) == (1...5).map { "sata\($0)" }, s.driveIO)
    check("drive busy", s.driveIO[2].busy == 0.63)
    check("CPU 25%", near(s.cpu, 0.25), s.cpu as Any)
    check("memory 25% used", near(s.memFraction, 0.25), s.memFraction)
    check("volume space", s.disks.map(\.mount) == ["Volume 1", "Volume 2"] && near(s.disks[0].total, 62.8e12))
    check("degraded pool warns", s.warnings == ["Storage Pool 1: DEGRADED"], s.warnings)
    check("network counts eth0 once", near(s.rx, 10 * mb, 0.25), s.rx as Any)
    check("temperature, cores, load", s.temp == 41 && s.cores == 4 && s.load == "1.23  0.98  0.76", s.load)
} catch { check("polling", false, error) }
print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1)
