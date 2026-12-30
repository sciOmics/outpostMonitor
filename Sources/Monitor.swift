// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

/// Turns the collector's output lines into samples.
struct Parser {
    private var cur = Sample()
    private var cpuNow: (busy: Double, total: Double)?, cpuPrev: (busy: Double, total: Double)?
    private var netNow = (rx: 0.0, tx: 0.0), netPrev: (rx: Double, tx: Double, up: Double)?
    private var disks: [Disk] = [], newDisks: [Disk] = []

    mutating func feed(_ line: String) -> Sample? {
        let f = line.split(separator: " ").map(String.init)
        func num(_ i: Int) -> Double { i < f.count ? Double(f[i]) ?? 0 : 0 }
        switch f.first {
        case "@begin":
            cur = Sample(); netNow = (0, 0); newDisks = []; cpuNow = nil
        case "cpu":
            // user nice system idle iowait irq softirq steal; guest time is already in user.
            let v = (1...8).map(num), total = v.reduce(0, +)
            cpuNow = (total - v[3] - v[4], total)
        case "cpupct": cur.cpu = min(1, max(0, num(1) / 100))
        case "cores": cur.cores = Int(num(1))
        case "mem":
            let bytes = num(2) * 1024
            switch f.count > 1 ? f[1] : "" {
            case "MemTotal:": cur.memTotal = bytes
            case "MemAvailable:": cur.memAvail = bytes
            case "SwapTotal:": cur.swapTotal = bytes
            case "SwapFree:": cur.swapFree = bytes
            default: break
            }
        case "load": cur.load = f.dropFirst().prefix(3).joined(separator: "  ")
        case "uptime": cur.uptime = num(1)
        case "net": netNow.rx += num(1); netNow.tx += num(2)
        case "temp": if num(1) > 0 { cur.temp = max(cur.temp ?? 0, num(1) / 1000) }
        case "gpu" where f.count >= 5:
            cur.gpus.append(GPU(util: num(1) / 100, memUsed: num(2) * 1_048_576, memTotal: num(3) * 1_048_576, temp: num(4)))
        case "disk" where f.count >= 5:
            newDisks.append(Disk(mount: f[4...].joined(separator: " "), total: num(1) * 1024, used: num(2) * 1024, avail: num(3) * 1024))
        case "@end":
            if let n = cpuNow, let p = cpuPrev, n.total > p.total {
                cur.cpu = min(1, max(0, (n.busy - p.busy) / (n.total - p.total)))
            }
            cpuPrev = cpuNow
            if let p = netPrev, cur.uptime > p.up {
                cur.rx = max(0, netNow.rx - p.rx) / (cur.uptime - p.up)
                cur.tx = max(0, netNow.tx - p.tx) / (cur.uptime - p.up)
            }
            netPrev = (netNow.rx, netNow.tx, cur.uptime)
            if !newDisks.isEmpty { disks = newDisks }
            cur.disks = disks
            return cur
        default: break
        }
        return nil
    }
}

/// Keeps one SSH connection to one machine. Main-thread only.
final class HostMonitor: ObservableObject, Identifiable {
    enum Status: Equatable { case connecting, live, needsSetup, offline(String), denied(String) }
    let id = UUID()
    let config: HostConfig
    @Published var status = Status.connecting
    @Published var sample: Sample?
    @Published var cpuHistory: [Double] = []
    @Published var ioHistory: [Double] = []
    /// What is typed into the SNMP form; cleared once saved.
    @Published var form = SNMPCredentials(user: "", auth: "", priv: "")
    @Published var formError: String?
    /// The last minute, for line graphs in the menu bar.
    private(set) var recent: [Sample] = []
    static let recentLength = 30
    var onChange: () -> Void = {}

    private var process: Process?
    private var parser = Parser()
    private var outBuf = Data(), errText = ""
    private var generation = 0, failures = 0
    private var retry: DispatchWorkItem?
    static let historyLength = 90

    init(_ config: HostConfig) { self.config = config }

    func start() {
        stop()
        generation += 1
        let gen = generation
        parser = Parser(); outBuf = Data(); errText = ""
        if status != .live { status = .connecting }
        if let address = config.snmp { startSNMP(address, gen); return }
        guard let ssh = config.ssh, !ssh.isEmpty else { status = .denied("Needs \"ssh\" or \"snmp\" in hosts.json"); return }

        let p = Process(), out = Pipe(), err = Pipe(), input = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // BatchMode and IdentityAgent=none: never prompt. ControlMaster=no: reuse a
        // shared connection if there is one, but never own it.
        p.arguments = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "StrictHostKeyChecking=yes",
                       "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes", "-o", "ControlMaster=no",
                       "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "LogLevel=ERROR"]
            + ssh.map { ($0 as NSString).expandingTildeInPath } + ["sh -s"]
        p.standardOutput = out; p.standardError = err; p.standardInput = input
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.receive(d, gen) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.errText = String((self.errText + String(decoding: d, as: UTF8.self)).suffix(2000))
            }
        }
        p.terminationHandler = { [weak self] _ in
            // Short delay so the last error text arrives first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.ended(gen) }
        }
        do {
            try p.run()
            process = p
            try? input.fileHandleForWriting.write(contentsOf: Store.collector)
            try? input.fileHandleForWriting.close()
        } catch { errText = error.localizedDescription; ended(gen) }
    }

    func stop() {
        retry?.cancel(); retry = nil
        generation += 1
        if let p = process, p.isRunning { p.terminate() }
        process = nil
    }

    private func receive(_ d: Data, _ gen: Int) {
        guard gen == generation else { return }
        outBuf.append(d)
        while let nl = outBuf.firstIndex(of: 10) {
            let line = String(decoding: outBuf[outBuf.startIndex..<nl], as: UTF8.self)
            outBuf.removeSubrange(outBuf.startIndex...nl)
            guard let s = parser.feed(line) else { continue }
            accept(s)
        }
    }

    private func accept(_ s: Sample) {
        sample = s
        recent = Array((recent + [s]).suffix(Self.recentLength))
        failures = 0
        if status != .live { status = .live }
        if let c = s.cpu { cpuHistory = Array((cpuHistory + [c]).suffix(Self.historyLength)) }
        if let io = s.ioTotal { ioHistory = Array((ioHistory + [io]).suffix(Self.historyLength)) }
        onChange()
    }

    /// Shows made-up readings without connecting to anything.
    func show(_ samples: [Sample]) { samples.forEach(accept) }

    // MARK: SNMP

    private var polls = 0
    private let queue = DispatchQueue(label: "snmp")

    private func startSNMP(_ address: String, _ gen: Int) {
        queue.async { [weak self] in
            let creds = Store.testCredentials ?? Keychain.load(address)
            let parts = address.split(separator: ":")
            let reader = creds.map { SynologyReader(host: String(parts.first ?? ""), port: parts.count == 2 ? UInt16(parts[1]) ?? 161 : 161, credentials: $0) }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if let reader { self.poll(reader, gen) } else { self.status = .needsSetup; self.onChange() }
            }
        }
    }

    private func poll(_ reader: SynologyReader, _ gen: Int) {
        queue.async { [weak self] in
            let result = Result { try reader.poll() }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                switch result {
                case .success(let s):
                    // Polled every second to time counter refreshes closely; shown every other time.
                    self.polls += 1
                    if self.polls % 2 == 1 { self.accept(s) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        if let self, self.generation == gen { self.poll(reader, gen) }
                    }
                case .failure(SNMPError.refused(let m)): self.fail(.denied(m))
                case .failure(let e): self.fail(.offline((e as? SNMPError)?.message ?? e.localizedDescription))
                }
            }
        }
    }

    func saveForm() {
        guard let address = config.snmp else { return }
        // SNMPv3 itself requires at least 8 characters.
        guard !form.user.isEmpty, form.auth.count >= 8, form.priv.count >= 8 else {
            formError = "Enter the username and both passwords (at least 8 characters each)."; return
        }
        formError = Keychain.save(form, address)
        if formError == nil { form = SNMPCredentials(user: "", auth: "", priv: ""); start() }
    }

    private func ended(_ gen: Int) {
        guard gen == generation else { return }
        process = nil
        let last = errText.split(whereSeparator: \.isNewline).last.map(String.init) ?? "Connection closed"
        if errText.contains("Permission denied") || errText.contains("Too many authentication") {
            fail(.denied("Login refused: SSH key not accepted"))
        } else if errText.contains("Host key verification failed") {
            fail(.denied("Host key is unknown or has changed"))
        } else { fail(.offline(last)) }
    }

    /// Refused logins wait for a click, because servers ban addresses after a few of them.
    /// Anything else is retried, less and less often.
    private func fail(_ s: Status) {
        cpuHistory = []; ioHistory = []; recent = []
        status = s
        if case .offline = s {
            failures += 1
            let w = DispatchWorkItem { [weak self] in self?.start() }
            retry = w
            DispatchQueue.main.asyncAfter(deadline: .now() + min(60, 5 * pow(2, Double(min(failures, 5) - 1))), execute: w)
        }
        onChange()
    }
}

final class Store: ObservableObject {
    static let shared = Store()
    static let testing = CommandLine.arguments.contains("--snapshot")
    private static func testValue(_ k: String) -> String? { testing ? ProcessInfo.processInfo.environment[k] : nil }
    /// Tests can use their own machine list and SNMP login instead of the real ones.
    static let configURL = testValue("OUTPOST_CONFIG").map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/outpost-monitor/hosts.json")
    static let testCredentials: SNMPCredentials? = testValue("OUTPOST_SNMP").flatMap { try? JSONDecoder().decode(SNMPCredentials.self, from: Data($0.utf8)) }
    static let collector: Data = {
        guard let u = Bundle.main.url(forResource: "collector", withExtension: "sh"), let d = try? Data(contentsOf: u) else {
            fatalError("collector.sh is missing from the app")
        }
        return d
    }()

    @Published var hosts: [HostMonitor] = []
    @Published var configError: String?
    @Published var icon = NSImage()
    @Published var options = MenuBarOptions() { didSet { redrawIcon() } }
    /// Whether the machine table in Settings is about the panel or the menu bar.
    @Published var tableForPanel = false
    let alerts = Alerts()
    @Published var opensAtLogin = Store.loginItemIsOn()
    private var activity: NSObjectProtocol?

    func setOpensAtLogin(_ on: Bool) {
        configError = nil
        do { try LoginItem.set(on, Bundle.main.bundleIdentifier ?? "", Bundle.main.executablePath ?? "") }
        catch { configError = "Could not change the login setting: \(error.localizedDescription)" }
        opensAtLogin = Self.loginItemIsOn()
    }
    private static func loginItemIsOn() -> Bool { LoginItem.isOn(Bundle.main.bundleIdentifier ?? "", Bundle.main.executablePath ?? "") }

    func begin() {
        signal(SIGPIPE, SIG_IGN)
        // Without this macOS slows down background apps and readings arrive late.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Live server stats")
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.hosts.forEach { if case .denied = $0.status {} else { $0.start() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.hosts.forEach { $0.stop() }
        }
        reload()
        // Machines still waiting for their login details are not offline.
        if !Self.testing {
            alerts.begin { [weak self] in
                Dictionary((self?.hosts ?? []).filter { $0.status != .needsSetup }.map { ($0.config.name, $0.status == .live) }, uniquingKeysWith: { a, b in a && b })
            }
        }
    }

    func reload() {
        hosts.forEach { $0.stop() }
        if Self.testing, CommandLine.arguments.contains("--demo") { hosts = Demo.machines(); redrawIcon(); return }
        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: Self.configURL.path), let seed = Bundle.main.url(forResource: "hosts.example", withExtension: "json") {
                try fm.createDirectory(at: Self.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: seed, to: Self.configURL)
            }
            let configs = try JSONDecoder().decode([HostConfig].self, from: Data(contentsOf: Self.configURL))
            hosts = configs.map(HostMonitor.init)
            configError = nil
        } catch {
            hosts = []
            configError = "Could not read hosts.json: \(error.localizedDescription)"
        }
        for h in hosts { h.onChange = { [weak self] in self?.redrawIcon() }; h.start() }
        redrawIcon()
    }

    /// Moves a machine one place and saves the order in hosts.json. Connections stay as they are.
    func move(_ host: HostMonitor, by step: Int) {
        guard let from = hosts.firstIndex(where: { $0.id == host.id }), hosts.indices.contains(from + step) else { return }
        var order = hosts
        order.swapAt(from, from + step)
        do {
            let file = Self.configURL.resolvingSymlinksInPath()
            try MachineList.reordered(Data(contentsOf: file), order.map(\.config.name)).write(to: file, options: .atomic)
            hosts = order
            configError = nil
            redrawIcon()
        } catch { configError = "Could not save the order in hosts.json: \(error.localizedDescription)" }
    }

    func redrawIcon() { icon = menuBarIcon(hosts, options, dark: menuBarIsDark()) }
}
