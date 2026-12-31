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
// Refreshed every 5 seconds, read every 2 and shown every 10: a burst between two readings still counts.
var slow = RateGroup()
let burst: [(Double, Double)] = [(0, 0), (4, 0), (6, 100), (10, 200), (12, 200), (16, 1200), (20, 1300), (22, 1300)]
let shown = burst.map { at, v in slow.update(["v": [v]], at: at, over: 8)["v"]?[0] }
check("slow readings: first rate is quick", shown[3] == 25, shown)
check("slow readings: averaged over the whole time", shown[5] == 25 && shown[6] == 110 && shown[7] == 110, shown)
check("pace of a NAS", [2, 5, 10].map(SynologyReader.step) == [1, 1, 2])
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

// Reading a Linux machine: two looks, 2 seconds apart.
var parser = Parser()
func look(_ text: String) -> Sample { text.split(separator: "\n").compactMap { parser.feed(String($0)) }.last ?? Sample() }
_ = look("@begin\ncpu 0 0 0 0 0 0 0 0\ncores 4\nuptime 100.00 1\nio nvme0n1 1000000 0 500\ndisk 100 50 50 /\ncontainers\ncontainer running|Up 2 days (healthy)|web\ncontainer exited|Exited (0) 3 days ago|old job\n@end")
let linux = look("@begin\ncpu 50 0 50 100 0 0 0 0\ncores 4\nuptime 102.00 1\nio nvme0n1 5000000 2000000 1500\nio sdb 1 1 1\nproc 200.0 2048 3 my worker\ngproc 100 llama\ngproc 50 llama\narray md0 ok\narray md1 DEGRADED\n@end")
check("Linux drive speeds", linux.driveIO.first?.read == 2_000_000 && linux.driveIO.first?.write == 1_000_000 && linux.driveIO.first?.busy == 0.5, linux.driveIO)
check("a new drive has no speed yet", linux.driveIO.last?.name == "sdb" && linux.driveIO.last?.read == nil && linux.ioTotal == 3_000_000)
check("program with a space, as a share of all cores", linux.programs == [Program(name: "my worker", cpu: 0.5, memory: 2_097_152, count: 3)], linux.programs)
check("GPU programs are added up", linux.gpuPrograms == [Program(name: "llama", cpu: nil, memory: 150 * mb, count: 2)], linux.gpuPrograms)
check("containers are kept between lists", linux.containers.map(\.name) == ["web", "old job"] && linux.containers[1].state == "exited", linux.containers)
check("no containers left", look("@begin\nuptime 104 1\ncontainers\n@end").containers.isEmpty)
// Upkeep and containers' use, 6 seconds apart.
_ = look("@begin\ncores 4\nuptime 200.00 1\ncontainers\ncontainer running|Up 2 days|web\ncontainer exited|Exited (0) 3 days ago|old\ncuse 200.00 1000000 104857600 web\nupkeep\nrestart libc6 linux-base\nupdates 10 5\nservices\nfailed 1798008749 run-p1.scope nice\nfailed 0 backup.service \n@end")
let kept = look("@begin\ncores 4\nuptime 206.00 1\ncuse 206.00 13000000 209715200 web\n@end")
check("container CPU is a share of the machine", near(kept.containers.first?.cpu, 0.5) && kept.containers.first?.memory == 200 * mb && kept.containers.last?.cpu == nil, kept.containers)
check("upkeep is kept between looks", kept.upkeep == Upkeep(restart: ["libc6", "linux-base"], updates: 10, security: 5, failed: [FailedService(name: "run-p1.scope", program: "nice", since: 1_798_008_749), FailedService(name: "backup.service")]), kept.upkeep as Any)
check("upkeep in a few words", kept.upkeep?.notes == ["Restart needed", "5 security updates", "2 failed services"], kept.upkeep?.notes as Any)
check("services that can't be listed stay as they were", look("@begin\nuptime 208 1\nupkeep\n@end").upkeep == Upkeep(failed: kept.upkeep?.failed))
check("old container use is not shown", look("@begin\nuptime 240 1\n@end").containers.first?.cpu == nil)
check("drives in a few words", driveSummary([Drive(name: "1", temp: 34), Drive(name: "2", trouble: "FAILING", temp: 41)]) == "1 of 2 drives healthy" && driveSummary([]) == nil)
check("versions", ["v26.12.1", "26.1.10"].map { Release.numbers($0) } == [[26, 12, 1], [26, 1, 10]] && ["26.12", "26.12.1-beta", "26.+1.1", "26..1", ""].allSatisfy { Release.numbers($0) == nil })
check("newer versions", ["26.10.1", "27.1.1", "26.9.10", "26.9.9", "nonsense"].map { Release.newer($0, than: "26.9.10") } == [true, true, false, false, false])
check("GitHub's answers", Release.read(200, Data(#"{"tag_name": "v26.12.1"}"#.utf8)) == .version("26.12.1") && Release.read(404, Data()) == .none
    && [(200, "[]"), (200, "<html>"), (200, #"{"tag_name": "latest"}"#), (403, ""), (500, "")].allSatisfy { if case .failed = Release.read($0.0, Data($0.1.utf8)) { true } else { false } })
check("asked once a day", [0, 113_600, 113_601, 200_030, 300_000].map { Release.due(200_000, last: $0) } == [true, true, false, false, true])
do {
    let id = "test.outpost.releases", d = UserDefaults(suiteName: id)!; d.removePersistentDomain(forName: id)
    defer { d.removePersistentDomain(forName: id) }
    let none = URL(string: "http://127.0.0.1:9/")!, c = ReleaseChecker("26.12.1", url: none, defaults: d)
    c.begin(); check("not asked unless turned on", !c.daily && !c.checking && c.status == "")
    c.got(.version("26.12.2")); check("a newer version", c.news == "26.12.2" && c.status == "Version 26.12.2 is available.")
    c.skip(); check("dismissed", c.news == nil && c.available == "26.12.2" && ReleaseChecker("26.12.1", url: none, defaults: d).news == nil)
    c.got(.version("27.1.1")); check("dismissed only until the next one", c.news == "27.1.1" && ReleaseChecker("26.12.1", url: none, defaults: d).news == "27.1.1" && ReleaseChecker("27.1.1", url: none, defaults: d).news == nil)
    c.got(.failed("No network")); check("a failure keeps what was found", c.status == "No network" && c.news == "27.1.1")
    c.got(.none); check("no version published", c.news == nil && c.status.hasPrefix("No version"))
}
check("coolest and hottest drive", driveTemps([Drive(name: "1", temp: 34.6), Drive(name: "2", temp: 41), Drive(name: "3")]) == [34, 41] && driveTemps([Drive(name: "1", temp: 34), Drive(name: "2", temp: 34)]) == [34] && driveTemps([]) == [])
do {
    var s = Sample(); s.temp = 60; s.gpus = [GPU(util: 0, memUsed: 0, memTotal: 0, temp: 75)]
    let usual = { (l: Limit) in l.usual }
    let part = Limit.hottestPart(s, limits: usual), own = Limit.hottestPart(s) { $0 == .cpuTemp ? 60 : 0 }
    check("hottest part, by its own limit", part?.degrees == 75 && part?.heat == .warm && near(part?.share, 75 / 87) && own?.degrees == 60 && own?.share == 1 && own?.heat == .hot && Limit.hottestPart(Sample(), limits: usual) == nil)
    check("how high other readings are", [0, 0.74, 0.75, 0.89, 0.9, 1].map { Heat(share: $0) } == [.cool, .cool, .warm, .warm, .hot, .hot])
    check("names colored always, when warm, or never", NameHeat.always.shows(.cool) == .cool && NameHeat.warm.shows(.cool) == nil && NameHeat.warm.shows(.warm) == .warm && NameHeat.off.shows(.hot) == nil)
}
check("temperature colors follow the limit", [75.9, 76, 94.9, 95].map { Limit.cpuTemp.heat($0, limit: 95) } == [.cool, .warm, .warm, .hot]
    && Limit.driveTemp.heat(60, limit: 60) == .hot && Limit.cpuTemp.heat(60, limit: 60) == .hot && Limit.gpuTemp.heat(87, limit: 0) == .hot && Limit.gpuTemp.heat(60, limit: 0) == .cool)
check("drive health", SynologyReader.driveTrouble(status: 1, health: 1) == nil && SynologyReader.driveTrouble(status: 3, health: nil) == nil && SynologyReader.driveTrouble(status: 1, health: 4) == "FAILING" && SynologyReader.driveTrouble(status: 5, health: nil) == "CRASHED")

do {
    let f = kept.upkeep!.messages([])[2].keys, one = kept.upkeep!.messages([f[0]]).map(\.text)
    check("dismissing one failure leaves the other", one == ["Restart needed", "5 security updates", "1 failed service"], one)
    check("dismissing all of a message hides it", kept.upkeep!.messages(Set(f)).map(\.text) == ["Restart needed", "5 security updates"])
    var more = kept.upkeep!; more.security = 6; more.failed!.append(FailedService(name: "new.service", since: 7))
    check("what changed comes back", more.messages(Set(kept.upkeep!.messages([]).flatMap(\.keys))).map(\.text) == ["6 security updates", "1 failed service"])
    check("a dismissed fault stays away", linux.messages([], dismissed: ["md1: DEGRADED"]).isEmpty && linux.messages([]).map(\.urgent) == [true])
}
check("software RAID", linux.warnings == ["md1: DEGRADED"], linux.warnings)

// The terminal script, run with a tool that prints its arguments.
do {
    let odd = ["-p", "2222", "me@box", "it's $HOME `x`; \"q\""], file = try TerminalSession.write("My/box", odd)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    check("terminal script is private and named after the machine", file.lastPathComponent == "My-box.command" && mode == 0o700)
    try Data(TerminalSession.script(odd, tool: "/usr/bin/printf").replacingOccurrences(of: "clear\n", with: "").replacingOccurrences(of: "'/usr/bin/printf'", with: "/usr/bin/printf '%s|'").utf8).write(to: file)
    let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = [file.path]; p.standardOutput = o; try p.run()
    let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    check("arguments arrive unchanged", out == odd.joined(separator: "|") + "|", out)
    check("and the script and its folder are gone", !FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    check("only the given key is offered", TerminalSession.script(["-i", "/k", "h"]).contains("'-o' 'IdentitiesOnly=yes' '-i' '/k' 'h'"))
} catch { check("terminal", false, error) }

// Cards in columns.
check("cards go left to right", cardColumns(collapsed: [false, false, false, false, false], count: 2) == [0, 1, 0, 1, 0])
check("collapsed cards make room", cardColumns(collapsed: [false, true, false, true], count: 2) == [0, 1, 1, 0])
check("one column", cardColumns(collapsed: [true, false], count: 1) == [0, 0])

// Adding machines.
do {
    var n = NewMachine(); n.name = " Box "; n.address = "box.example.com"
    check("SSH with only an address", n.problem(taken: []) == nil && n.config == HostConfig(name: "Box", ssh: ["box.example.com"]), n.config)
    n.user = "me"; n.port = "2222"; n.key = "~/.ssh/k"
    check("SSH with everything", n.config.ssh == ["-i", "~/.ssh/k", "-p", "2222", "me@box.example.com"], n.config)
    check("same name", n.problem(taken: [HostConfig(name: "box")]) != nil)
    for bad in ["-oProxyCommand=x", "a b", ""] { var m = n; m.address = bad; check("address refused: \(bad)", m.problem(taken: []) != nil) }
    for bad in ["-x", "a@b"] { var m = n; m.user = bad; check("user refused: \(bad)", m.problem(taken: []) != nil) }
    for bad in ["0", "70000", "x"] { var m = n; m.port = bad; check("port refused: \(bad)", m.problem(taken: []) != nil) }
    var s = NewMachine(); s.kind = .synology; s.name = "NAS"; s.address = "10.0.0.2"; s.login = SNMPCredentials(user: "u", auth: "12345678", priv: "1234567")
    check("short SNMP password", s.problem(taken: []) != nil)
    s.login.priv = "12345678"; check("Synology", s.problem(taken: []) == nil && s.config == HostConfig(name: "NAS", snmp: "10.0.0.2"))
    let mac = NewMachine(kind: .local, name: "This Mac")
    check("this Mac, once", mac.problem(taken: []) == nil && mac.problem(taken: [HostConfig(name: "x", local: true)]) != nil)
    let file = Data(#"[{"name":"A","ssh":["a"],"color":"red"}]"#.utf8), more = try MachineList.adding(file, mac.config)
    check("adding keeps the rest", String(decoding: more, as: UTF8.self) == "[\n  { \"name\": \"A\", \"color\": \"red\", \"ssh\": [\"a\"] },\n  { \"name\": \"This Mac\", \"local\": true }\n]\n", String(decoding: more, as: UTF8.self))
    let renamed = try MachineList.renaming(more, "A", "Z")
    check("renaming keeps the rest", String(decoding: renamed, as: UTF8.self) == String(decoding: more, as: UTF8.self).replacingOccurrences(of: "\"A\"", with: "\"Z\""), String(decoding: renamed, as: UTF8.self))
    check("names for renaming", NewMachine.problem(renaming: "A", to: " a ", taken: ["A", "B"]) == nil && NewMachine.problem(renaming: "A", to: "b", taken: ["A", "B"]) != nil && NewMachine.problem(renaming: "A", to: " ", taken: ["A"]) != nil)
    var labels = ["Air": "MBA", "x": "y"]; labels.rename("MacBook Air", "Air"); check("a name's earlier choices are kept", labels == ["Air": "MBA", "x": "y"])
    labels.rename("Air", "New"); check("choices move along", labels == ["New": "MBA", "x": "y"])
    check("removing", try JSONDecoder().decode([HostConfig].self, from: MachineList.removing(more, "A")) == [mac.config])
    let known = FileManager.default.temporaryDirectory.appendingPathComponent("outpost-known-\(ProcessInfo.processInfo.processIdentifier)")
    try Data("old key".utf8).write(to: known)
    try ServerKeys.save(ServerKey(line: "new key", fingerprint: "", file: known.path))
    check("a server key gets its own line", try String(contentsOf: known, encoding: .utf8) == "old key\nnew key\n"); try FileManager.default.removeItem(at: known)
    let levels = Metric.allCases.map { $0.levels { $0 == .gpuTemp ? 0 : 60 } }
    check("where graphs change color", levels[0]?.high == 75 && levels[0]?.critical == 90 && levels[3]?.high == 48 && levels[3]?.critical == 60 && near(levels[4]?.high, 69.6) && levels[4]?.critical == 87 && levels[6] == nil)
    // Periods. The clock says 1,000,000.
    let now = 1_000_000.0; var p = Period()
    check("the last 24 hours", p.range(now) == now - 86400...now && p.isLatest(now) && p.range(now + 60).upperBound == now + 60)
    p.earlier(now); p.earlier(now); check("two days back", p.range(now) == now - 3 * 86400...now - 2 * 86400 && !p.isLatest(now) && p.range(now + 60).upperBound == now - 2 * 86400)
    p.later(now); p.later(now); check("and forward to now", p == Period(), p)
    p.earlier(now); p.choose(.hour, now); check("another length starts at now", p.range(now) == now - 3600...now && p.end == nil)
    p.earlier(now); p.choose(.custom, now); check("custom starts with what is shown", p.range(now).upperBound == 996360 && p.seconds == 3600, p)
    p.start(at: 900_000, now); check("another start keeps the end", p.range(now) == 900_000...996_360)
    p.end(at: 950_000, now); check("another end keeps the start", p.range(now) == 900_000...950_000)
    p.start(at: 960_000, now); check("a start past the end moves the end", p.range(now) == 960_000...now)
    p.end(at: 950_000, now); check("an end before the start moves the start", p.range(now) == 910_000...950_000)
    p.later(now); check("a custom time moves by its length", p.range(now) == 950_000...990_000); p.later(now); check("but not past now", p.range(now) == 960_000...now && p.isLatest(now))
    p.start(at: now + 500, now); check("nothing is in the future", p.range(now).upperBound == now && p.seconds == 60)
    check("points for each length", Period.Choice.allCases.map { var p = Period(); p.choose($0, now); return p.bucket } == [60, 120, 300, 3600, 14400, 300])
    check("round chart tops", HistoryStore.roundTop(180 * mb) == 200 * mb && HistoryStore.roundTop(1010) == 1024 && HistoryStore.roundTop(0) == 1)
} catch { check("adding machines", false, error) }

check("machines that fit in the menu bar", [(5, 0, 0), (5, 5, 2), (5, 2, 0), (5, 2, 2), (5, 2, 9), (5, 2, -1), (0, 3, 1)].map { shownRange(count: $0.0, most: $0.1, first: $0.2) } == [0..<5, 0..<5, 0..<2, 2..<4, 3..<5, 0..<2, 0..<0])
do {
    var s = ScrollSteps()
    check("a notch of a wheel is one machine", ([s.add(0, -1, precise: false), s.add(0, 0.1, precise: false), s.add(-3, 1, precise: false), s.add(0, 0, precise: false)] as [Int]) == [1, -1, 1, 0] as [Int])
    check("a trackpad adds up", (0..<6).map { _ in s.add(0, -10, precise: true) } == [0, 0, 1, 0, 1, 0] as [Int])
    check("turning back starts again", ([s.add(0, 23, precise: true), s.add(0, 1, precise: true), s.add(0, 60, precise: true)] as [Int]) == [0, -1, -2] as [Int])
    _ = s.add(0, -20, precise: true); check("so does a new gesture", s.add(-20, 0, precise: true, begins: true) == 0)
}

// History, in a folder of its own.
let historyFolder = FileManager.default.temporaryDirectory.appendingPathComponent("outpost-history-\(ProcessInfo.processInfo.processIdentifier)")
do {
    let h = HistoryStore(root: historyFolder), day = 1_798_588_800.0  // 2026-12-30 00:00 UTC
    func add(_ cpu: Double, _ t: Double) { var s = Sample(); s.cpu = cpu; h.add("a/b", s, at: t) }
    check("times", HistoryStore.utc(day) == "2026-12-30T00:00:00Z" && HistoryStore.time("2026-12-30T00:00:00Z") == day, HistoryStore.utc(day))
    add(0.2, day - 60); add(0.4, day - 30); add(0.9, day + 1); add(0.5, day + 600); add(0.5, day + 700)
    let r = h.readings("a/b", from: day - 3600, to: day + 3600)
    check("minutes are averaged, across midnight", r.map(\.time) == [day - 60, day, day + 600] && near(r[0].values[0], 30) && near(r[1].values[0], 90), r)
    check("missing readings stay empty", r[0].values[Metric.allCases.firstIndex(of: .gpu)!] == nil)
    check("one file for each day", Set((try? FileManager.default.contentsOfDirectory(atPath: h.folder("a/b").path)) ?? []) == ["2026-12-29.csv", "2026-12-30.csv"])
    let p = HistoryStore.points(r, .cpu, bucket: 120)
    check("a gap starts a new line", p.map(\.part) == [0, 0, 1], p.map(\.part))
    check("average and peak", HistoryStore.points(r, .cpu, bucket: 86400 * 2).first.map { near($0.mean, 170 / 3.0) && near($0.peak, 90) } == true)
    h.log("pc, \"big\"", "disk / is 91% full", at: day - 86400 * 40); h.log("pc", "Offline", at: day + 86400 * 0.6)
    check("events with quotes and commas", h.events().map(\.machine) == ["pc, \"big\"", "pc"] && h.events("pc").map(\.text) == ["Offline"], h.events())
    let keep = h.folder("a/b").appendingPathComponent("notes.csv"); try Data("mine".utf8).write(to: keep)
    h.prune(days: 30, now: day + 86400 * 30.5)
    check("old days and events are deleted, other files are not", h.events().map(\.machine) == ["pc"] && h.readings("a/b", from: 0 + day - 86400, to: day + 86400).count == 2 && FileManager.default.fileExists(atPath: keep.path))
    check("export has every column", h.export("a/b", from: day, to: day + 86400).split(separator: "\n").allSatisfy { $0.filter { $0 == "," }.count == Metric.allCases.count })
    // A day that a version without GPU memory started.
    let older = h.folder("older").appendingPathComponent("2026-12-30.csv")
    try FileManager.default.createDirectory(at: h.folder("older"), withIntermediateDirectories: true)
    try Data("time,cpu,memory,gpu,cpu_temp,gpu_temp,disk_busy,disk_read,disk_write,net_in,net_out\n2026-12-30T00:01:00Z,12.5,,3.0,,,,,,,7.0\n".utf8).write(to: older)
    for m in 5...7 { var s = Sample(); s.cpu = 0.5; s.tx = 9; s.gpus = [GPU(util: 0.1, memUsed: 6, memTotal: 24, temp: 50)]; h.add("older", s, at: day + Double(m) * 60) }
    let vram = Metric.allCases.firstIndex(of: .vram)!, tx = Metric.allCases.firstIndex(of: .netOut)!, mixed = h.readings("older", from: day, to: day + 3600)
    check("a day from an older version gets the new column", mixed.map { $0.values[vram] } == [nil, 25, 25] && mixed.map { $0.values[tx] } == [7, 9, 9] && mixed[0].values[0] == 12.5, mixed)
    check("new columns come last", HistoryStore.header.hasPrefix("time,cpu,memory,gpu,cpu_temp,gpu_temp,disk_busy,disk_read,disk_write,net_in,net_out,") && Set(Metric.shown) == Set(Metric.allCases) && Metric.shown.count == Metric.allCases.count)
    check("first day with readings", h.oldest("older") == day && h.oldest("a/b") == day && h.oldest("nobody") == nil)
    // Renaming to a name that has history of its own: a shared day is merged, the rest is moved.
    for (m, t, v) in [("old", day + 60, 0.1), ("new", day + 180, 0.2), ("old", day + 300, 0.3), ("old", day + 86460, 0.4)] { var s = Sample(); s.cpu = v; h.add(m, s, at: t); h.add(m, s, at: t + 60) }
    h.log("old", "Offline", at: day + 86400 * 1.2)
    h.rename("old", "new")
    var last = Sample(); last.cpu = 0.5; h.add("new", last, at: day + 86400 * 1.5)
    let both = h.readings("new", from: day, to: day + 2 * 86400)
    check("renaming keeps the history of both", both.map { Int(($0.values[0] ?? -1).rounded()) } == [10, 10, 20, 20, 30, 30, 40, 40], both.map { ($0.time - day, $0.values[0] ?? -1) })
    check("in order of time", both.map(\.time) == both.map(\.time).sorted() && Set(both.map(\.time)).count == both.count)
    check("the old folder is gone", !FileManager.default.fileExists(atPath: h.folder("old").path) && h.events("new").map(\.text) == ["Offline"] && h.events("old").isEmpty)
    h.rename("new", "New"); let count = h.readings("New", from: day, to: day + 2 * 86400).count, folders = try FileManager.default.contentsOfDirectory(atPath: historyFolder.path)
    check("only capitals change", count == both.count && folders.contains("New"), folders)
} catch { check("history", false, error) }
try? FileManager.default.removeItem(at: historyFolder)

// Problem alerts, one tick every 5 seconds.
var services = ServiceWatch(), watch = ContainerWatch(), tracker = ProblemTracker()
func at(temp: Double = 50, containers: [Container] = [], arrays: [DiskArray] = [], limit: Int = 90) -> Sample { var s = Sample(); s.temp = temp; s.containers = containers; s.arrays = arrays; return s }
func run(_ from: Int, _ to: Int, _ s: Sample?, limit: Int = 90) -> [String] {
    stride(from: from, to: to, by: 5).flatMap { now in
        tracker.tick(Double(now), s.map { ["pc": Problems.conditions($0, limits: { $0 == .cpuTemp ? limit : 0 }, health: true, containers: &watch, services: &services)] } ?? [:]).map(\.title)
    }
}
check("a short spike is ignored", run(0, 100, at(temp: 95)) + run(100, 200, at()) == [])
check("lasting heat is announced once", run(200, 700, at(temp: 95)) == ["pc: CPU is at 95°C"])
check("just under the limit is not over yet", run(700, 1000, at(temp: 87)) == [])
check("offline keeps the state", run(1000, 1100, nil) == [])
check("cooling down is announced", run(1100, 1400, at(temp: 70)) == ["pc: CPU is back to 70°C"])
check("sleep does not count", run(1400, 1500, at(temp: 95)) + run(9000, 9100, at(temp: 95)) == [])
do {
    var tr = ProblemTracker(), w = ContainerWatch(), sv = ServiceWatch()
    func shown(_ from: Int, _ to: Int, _ s: Sample) -> [Message] {
        var out: [Message] = []
        for now in stride(from: from, to: to, by: 5) {
            let c = Problems.conditions(s, limits: { $0 == .cpuTemp ? 90 : 0 }, health: true, containers: &w, services: &sv)
            _ = tr.tick(Double(now), ["pc": c]); out = Problems.toShow(c, going: tr.going("pc"))
        }
        return out
    }
    let web = Container(name: "web", state: "running", status: "Up"), bad = [DiskArray(name: "Pool 1", state: "DEGRADED", fault: true)]
    check("a limit is marked only once it is announced", shown(0, 100, at(temp: 95, containers: [web])) == [])
    let hot = shown(100, 300, at(temp: 96, containers: [web], arrays: bad))
    check("and not what the panel says already", hot.map(\.text) == ["CPU is at 96°C"], hot)
    let stopped = shown(300, 700, at(containers: [Container(name: "web", state: "exited", status: "Exited (1)")]))
    check("a container that stopped is marked, heat is over", stopped.map(\.text) == ["Container web stopped"], stopped)
}
check("limit 0 is off", run(9100, 9600, at(temp: 99), limit: 0) == [])
let bad = [DiskArray(name: "Pool 1", state: "DEGRADED", fault: true)]
check("degraded RAID is announced quickly", run(9600, 9620, at(arrays: bad)) == ["pc: Pool 1 is DEGRADED"])
check("repairing is not healthy yet", run(9620, 9700, at(arrays: [DiskArray(name: "Pool 1", state: "repairing")])) == [])
check("repaired", run(9700, 9720, at(arrays: [DiskArray(name: "Pool 1")])) == ["pc: Pool 1 is healthy again"])
check("a parity check is routine", run(9720, 9800, at(arrays: [DiskArray(name: "Pool 1", state: "checking parity")])) == [])
let web = Container(name: "web", state: "running", status: "Up 2 days"), gone = Container(name: "web", state: "exited", status: "Exited (1)"), old = Container(name: "old", state: "exited", status: "Exited (0)")
check("containers that never ran are fine", run(9800, 9900, at(containers: [web, old])) == [])
check("a container that stops", run(9900, 10000, at(containers: [gone, old])) == ["pc: container web stopped"])
check("and runs again", run(10000, 10100, at(containers: [web, old])) == ["pc: container web is running again"])
check("a job that finishes is no problem", run(10100, 10110, at(containers: [web, old])) + run(10110, 10195, at(containers: [Container(name: "web", state: "exited", status: "Exited (0) 1 second ago"), old])) == [])
check("removing a container is no problem", run(10195, 10200, at(containers: [web, old])) + run(10200, 10300, at(containers: [old])) == [])
check("a container that keeps restarting", run(10300, 10400, at(containers: [Container(name: "x", state: "restarting", status: "Restarting (1)")])) == ["pc: container x is restarting"])

func with(_ f: [FailedService] = [], drive: Drive? = nil) -> Sample { var s = at(); s.upkeep = Upkeep(failed: f); s.drives = drive.map { [$0] } ?? []; return s }
let f1 = FailedService(name: "a.service", since: 5), f2 = FailedService(name: "run-1.scope", program: "sh", since: 9)
check("services that had failed before are not announced", run(20000, 20060, with([f1])) == [])
check("a new failure is, once", run(20060, 20100, with([f1, f2])) == ["pc: sh failed"])
check("clearing it is quiet", run(20100, 20160, with()) == [])
check("failing once more counts again", run(20160, 20200, with([FailedService(name: "a.service", since: 50)])) == ["pc: a.service failed"])
check("a failing drive is announced", run(20200, 20300, with(drive: Drive(name: "Drive 1", trouble: "FAILING"))) == ["pc: Drive 1: FAILING"])
check("and when it is healthy", run(20300, 20400, with(drive: Drive(name: "Drive 1"))) == ["pc: Drive 1 is healthy again"])
var moved2 = OfflineTracker(); _ = moved2.tick(0, live: ["a": true], online: true); _ = moved2.tick(5, live: ["a": false], online: true); moved2.rename("a", "b")
check("an outage goes on under the new name", stride(from: 10.0, to: 80, by: 5).flatMap { moved2.tick($0, live: ["b": false], online: true).down } == ["b"])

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

// Shown every 10 seconds, at the same time as the usual readings below.
var slowNAS: Sample?, slowError: Error?
let slowDone = DispatchGroup()
DispatchQueue.global().async(group: slowDone) {
    let r = reader("monitor", "testauth123", "testpriv123", port), end = SNMPClient.now + 25
    r.every = 10
    do { while SNMPClient.now < end { slowNAS = try r.poll(); Thread.sleep(forTimeInterval: 2) } } catch { slowError = error }
}
let r = reader("monitor", "testauth123", "testpriv123", port)
do {
    var s = try r.poll()
    let t0 = SNMPClient.now
    var polls = 1, rx: [Double] = []
    while SNMPClient.now - t0 < 17 { Thread.sleep(forTimeInterval: 1); s = try r.poll(); polls += 1; if let v = s.rx { rx.append(v) } }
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
    check("degraded pool warns", s.warnings == ["Storage Pool 1: DEGRADED", "Drive 5: health warning"], s.warnings)
    check("drives", s.drives.count == 5 && s.drives[4] == { var d = Drive(name: "Drive 5", model: "WD120EFBX", trouble: "health warning", temp: 38); d.badSectors = 8; return d }(), s.drives.last as Any)
    check("DSM update", s.upkeep?.notes == ["DSM update ready"], s.upkeep as Any)
    // The usual reading: a refresh between asking for "in" and for "out" makes a single one wrong.
    check("network counts eth0 once", !rx.isEmpty && near(rx.sorted()[rx.count / 2], 10 * mb, 0.25), rx)
    check("temperature, cores, load", s.temp == 41 && s.cores == 4 && s.load == "1.23  0.98  0.76", s.load)
} catch { check("polling", false, error) }
slowDone.wait()
check("slow NAS readings", near(slowNAS?.volumeIO.first?.read, 100 * mb, 0.25) && near(slowNAS?.cpu, 0.25) && near(slowNAS?.rx, 10 * mb, 0.25), slowError ?? slowNAS?.volumeIO as Any)
print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED"); exit(failed == 0 ? 0 : 1)
