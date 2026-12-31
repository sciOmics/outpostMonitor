// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Combine
import SwiftUI

/// Tells the cards in one place that a machine has news, but only while they can be seen. The menu bar
/// panel and covered windows stay in memory, and drawing them for nobody would take most of the app's time.
final class Updates: ObservableObject {
    private var missed = false
    var paused = false { didSet { if !paused, missed { missed = false; objectWillChange.send() } } }
    func tell() { if paused { missed = true } else { objectWillChange.send() } }
}

/// Keeps one SSH connection to one machine. Main-thread only.
final class HostMonitor: ObservableObject, Identifiable {
    enum Status: Equatable { case connecting, live, needsSetup, offline(String), denied(String) }
    let id = UUID()
    /// Only the name changes while connected.
    @Published fileprivate(set) var config: HostConfig
    @Published var status = Status.connecting
    @Published var sample: Sample?
    /// Limits it is over, and containers that stopped. Set by `Alerts`, so they show for as long as the alert lasts.
    @Published var problems: [Message] = []
    func messages(_ dismissed: Set<String>?) -> [Message] { sample?.messages(problems, dismissed: dismissed ?? []) ?? [] }
    @Published var cpuHistory: [Double] = []
    @Published var ioHistory: [Double] = []
    /// What is typed into the SNMP form; cleared once saved.
    @Published var form = SNMPCredentials(user: "", auth: "", priv: "")
    @Published var formError: String?
    /// The last minute, for line graphs in the menu bar.
    private(set) var recent: [Sample] = []
    static var recentLength: Int { 60 / every }
    /// Seconds between readings.
    static let choices = [2, 5, 10]
    static var every = { let e = UserDefaults.standard.integer(forKey: "updateEvery"); return choices.contains(e) ? e : 2 }()
    /// Seconds between lists of programs and containers' use, as in collector.sh.
    static var listsEvery: Int { (5 + every) / every * every }
    let inMenu = Updates(), inWindow = Updates()
    private var telling: AnyCancellable?
    var onChange: () -> Void = {}
    var onSample: (Sample) -> Void = { _ in }

    private var process: Process?, output: FileHandle?
    private var parser = Parser()
    private var outBuf = Data(), errText = ""
    private var generation = 0, failures = 0
    private var retry: DispatchWorkItem?
    /// Three minutes.
    static var historyLength: Int { 180 / every }

    /// - Parameter login: an SNMP login to try. Without it, the saved one is used.
    init(_ config: HostConfig, login: SNMPCredentials? = nil) {
        self.config = config; self.login = login
        telling = objectWillChange.sink { [inMenu, inWindow] in inMenu.tell(); inWindow.tell() }
    }
    private let login: SNMPCredentials?
    /// What ssh said when it last failed.
    var lastError: String { errText }

    func start() {
        stop()
        generation += 1
        let gen = generation
        parser = Parser(); outBuf = Data(); errText = ""
        if status != .live { status = .connecting }
        if let address = config.snmp { startSNMP(address, gen); return }
        let local = config.local == true
        guard local || !(config.ssh ?? []).isEmpty else { status = .denied("Needs \"ssh\", \"snmp\" or \"local\" in hosts.json"); onChange(); return }

        let p = Process(), out = Pipe(), err = Pipe(), input = Pipe()
        p.executableURL = URL(fileURLWithPath: local ? "/bin/sh" : "/usr/bin/ssh")
        // BatchMode and IdentityAgent=none: never prompt. ControlMaster=no: reuse a
        // shared connection if there is one, but never own it.
        p.arguments = local ? ["-s"] : ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "StrictHostKeyChecking=yes",
                       "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes", "-o", "ControlMaster=no",
                       "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "LogLevel=ERROR"]
            + (config.ssh ?? []).map { ($0 as NSString).expandingTildeInPath } + ["sh -s"]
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
            process = p; output = out.fileHandleForReading
            try? input.fileHandleForWriting.write(contentsOf: Data("every=\(Self.every)\n".utf8) + Store.collector)
            try? input.fileHandleForWriting.close()
        } catch { errText = error.localizedDescription; ended(gen) }
    }

    func stop() {
        retry?.cancel(); retry = nil
        generation += 1
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        // Programs started by a local collector stop once nothing reads what they print.
        output?.readabilityHandler = nil
        try? output?.close()
        output = nil
    }

    /// Readings from now on come at another pace. A NAS is asked from here, so only the others need a new connection.
    func paceChanged() {
        cpuHistory = []; ioHistory = []; recent = []
        if process != nil { start() }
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
        onSample(s)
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
            guard let self else { return }
            let creds = self.login ?? Store.testCredentials ?? Keychain.load(address)
            let parts = address.split(separator: ":")
            let reader = creds.map { SynologyReader(host: String(parts.first ?? ""), port: parts.count == 2 ? UInt16(parts[1]) ?? 161 : 161, credentials: $0) }
            DispatchQueue.main.async {
                guard self.generation == gen else { return }
                self.polls = 0
                if let reader { self.poll(reader, gen) } else { self.status = .needsSetup; self.onChange() }
            }
        }
    }

    private func poll(_ reader: SynologyReader, _ gen: Int) {
        let every = Self.every, step = SynologyReader.step(every)
        queue.async { [weak self] in
            if reader.every != every { reader.every = every }
            let result = Result { try reader.poll() }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                switch result {
                case .success(let s):
                    if self.polls % (every / step) == 0 { self.accept(s) }
                    self.polls += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(step)) { [weak self] in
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

/// The menu bar icon. Kept apart from `Store`, so that a new icon does not redraw everything else.
final class MenuBarImage: ObservableObject { @Published var image = NSImage() }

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

    @Published var hosts: [HostMonitor] = [] { didSet { for h in hosts { h.inMenu.paused = !menuIsOpen; h.inWindow.paused = !windowIsSeen } } }
    @Published var configError: String?
    let icon = MenuBarImage()
    /// Seconds between readings.
    @Published var every = HostMonitor.every {
        didSet {
            guard every != oldValue else { return }
            UserDefaults.standard.set(every, forKey: "updateEvery")
            HostMonitor.every = every
            hosts.forEach { $0.paceChanged() }
        }
    }
    @Published var options = MenuBarOptions() { didSet { redrawIcon() } }
    /// What the machine table in Settings is about.
    enum Table: String, CaseIterable, Identifiable { case menuBar = "Menu bar", panel = "Panel", alerts = "Alerts"; var id: String { rawValue } }
    @Published var table = Table.menuBar
    /// Machines whose cards are expanded in the panel.
    @Published var expanded: Set<String> = []
    /// Messages that were dismissed, by machine: the `keys` of `Message`.
    @Published var dismissed = (UserDefaults.standard.dictionary(forKey: "dismissedMessages") as? [String: [String]] ?? [:]).mapValues { Set($0) } {
        didSet { UserDefaults.standard.set(dismissed.mapValues { $0.sorted() }, forKey: "dismissedMessages") }
    }
    /// Forgets dismissed messages that no longer apply, so they are shown if they come up again.
    private func forgetDismissed(_ h: HostMonitor) {
        guard let d = dismissed[h.config.name], let s = h.sample else { return }
        let left = d.intersection(s.messages(h.problems).flatMap(\.keys))
        if left != d { dismissed[h.config.name] = left.isEmpty ? nil : left }
    }
    /// Whether the pinned panel stays in front of other windows.
    @Published var pinInFront = UserDefaults.standard.object(forKey: "panelInFront") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pinInFront, forKey: "panelInFront"); let on = pinInFront; MainActor.assumeIsolated { Windows.shared.keepInFront(on) } }
    }
    /// Whether the menu bar panel opens where it was last dragged to.
    @Published var remembersPlace = UserDefaults.standard.bool(forKey: "rememberPanelPlace") { didSet { PanelMover.shared.setRemembers(remembersPlace) } }
    /// Days of history to keep; 0 is off.
    @Published var keepDays = UserDefaults.standard.object(forKey: "historyDays") as? Int ?? 30 { didSet { UserDefaults.standard.set(keepDays, forKey: "historyDays") } }
    /// Nil in tests, unless they name a folder.
    let history: HistoryStore? = testing ? testValue("OUTPOST_HISTORY").map { HistoryStore(root: URL(fileURLWithPath: $0)) }
        : HistoryStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Outpost Monitor/History"))
    private var pruner: Timer?
    func showHistoryFiles() {
        guard let h = history else { return }
        try? FileManager.default.createDirectory(at: h.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(h.root)
    }
    let alerts = Alerts()
    let releases = ReleaseChecker(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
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
        if !Self.testing {
            alerts.show = { [weak self] name, p in if let h = self?.hosts.first(where: { $0.config.name == name }), h.problems != p { h.problems = p } }
            alerts.log = { [weak self] in if let self, self.keepDays > 0 { self.history?.log($0, $1) } }
            history?.prune(days: keepDays)
            releases.begin()
            pruner = .scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in if let self { self.history?.prune(days: self.keepDays) } }
        }
        // Machines still waiting for their login details are not offline.
        if !Self.testing {
            alerts.begin({ [weak self] in
                Dictionary((self?.hosts ?? []).filter { $0.status != .needsSetup }.map { ($0.config.name, $0.status == .live) }, uniquingKeysWith: { a, b in a && b })
            }, { [weak self] in
                Dictionary((self?.hosts ?? []).compactMap { h in h.status == .live ? h.sample.map { (h.config.name, $0) } : nil }, uniquingKeysWith: { a, _ in a })
            })
        }
    }

    func reload() {
        let before = hosts.map(\.config)
        hosts.forEach { $0.stop() }
        if Self.testing, CommandLine.arguments.contains("--demo") { hosts = Demo.machines(); if let h = history { Demo.history(h) }; redrawIcon(); return }
        do {
            let fm = FileManager.default
            if !fm.fileExists(atPath: Self.configURL.path) {
                try fm.createDirectory(at: Self.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("[\n]\n".utf8).write(to: Self.configURL)
            }
            let configs = try JSONDecoder().decode([HostConfig].self, from: Data(contentsOf: Self.configURL))
            // A machine renamed in the file: the same connection, under a name that was not there before.
            for c in configs where !before.contains(where: { $0.name == c.name }) {
                var same = c
                if let old = before.first(where: { b in same.name = b.name; return b == same && !configs.contains { $0.name == b.name } }) { carry(old.name, c.name) }
            }
            hosts = configs.map { HostMonitor($0) }
            configError = nil
        } catch {
            hosts = []
            configError = "Could not read hosts.json: \(error.localizedDescription)"
        }
        for h in hosts { connect(h) }
        redrawIcon()
    }

    /// Which readings a machine has. The tables in Settings depend on it, and some readings need a moment.
    private static func kinds(_ s: Sample) -> [Bool] {
        PanelItem.allCases.map { $0.available(s) } + Graph.allCases.map { $0.value(s) != nil } + Limit.allCases.map { !$0.values(s).isEmpty } + [SettingsView.hasHealth(s)]
    }

    private func connect(_ h: HostMonitor) {
        var shown = h.status, kinds: [Bool] = []
        h.onChange = { [weak self, weak h] in
            guard let self, let h else { return }
            if h.status != shown { shown = h.status; self.redrawIcon() } else { self.redrawIconSoon() }
        }
        h.onSample = { [weak self, weak h] s in guard let self, let h else { return }
            let k = Self.kinds(s)
            if k != kinds { kinds = k; self.objectWillChange.send() }
            self.forgetDismissed(h)
            if !Self.testing, self.keepDays > 0 { self.history?.add(h.config.name, s) }
        }
        h.start()
    }

    /// Adds a machine at the end and connects to it. Returns what went wrong, if anything.
    func add(_ c: HostConfig, login: SNMPCredentials?) -> String? {
        if let login, let address = c.snmp, let e = Keychain.save(login, address) { return "Could not save the login: \(e)" }
        do {
            let file = Self.configURL.resolvingSymlinksInPath()
            try MachineList.adding(Data(contentsOf: file), c).write(to: file, options: .atomic)
        } catch { return "Could not save hosts.json: \(error.localizedDescription)" }
        let h = HostMonitor(c)
        hosts.append(h); connect(h); redrawIcon()
        return nil
    }

    func remove(_ h: HostMonitor) {
        do {
            let file = Self.configURL.resolvingSymlinksInPath()
            try MachineList.removing(Data(contentsOf: file), h.config.name).write(to: file, options: .atomic)
        } catch { configError = "Could not save hosts.json: \(error.localizedDescription)"; return }
        h.stop()
        hosts.removeAll { $0.id == h.id }
        if let a = h.config.snmp, !hosts.contains(where: { $0.config.snmp == a }) { Keychain.delete(a) }
        redrawIcon()
    }

    /// Gives a machine another name, with its settings and history. Returns what went wrong, if anything.
    func rename(_ h: HostMonitor, to name: String) -> String? {
        let old = h.config.name, new = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if new == old { return nil }
        if let p = NewMachine.problem(renaming: old, to: new, taken: hosts.map(\.config.name)) { return p }
        do {
            let file = Self.configURL.resolvingSymlinksInPath()
            try MachineList.renaming(Data(contentsOf: file), old, new).write(to: file, options: .atomic)
        } catch { return "Could not save hosts.json: \(error.localizedDescription)" }
        h.config.name = new
        carry(old, new)
        redrawIcon()
        return nil
    }

    private func carry(_ old: String, _ new: String) {
        options.rename(old, new); dismissed.rename(old, new); expanded.rename(old, new); alerts.rename(old, new); history?.rename(old, new)
        MainActor.assumeIsolated { Windows.shared.renamed(old, new) }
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

    private var redraw: DispatchWorkItem?, redrawnAt = 0.0
    func redrawIcon() {
        redraw?.cancel(); redraw = nil
        redrawnAt = ProcessInfo.processInfo.systemUptime
        icon.image = menuBarIcon(hosts, options, limit: alerts.limit, dark: menuBarIsDark(), first: firstShown, trouble: trouble)
        scroller.on = !Self.testing && options.most > 0 && inMenuBar > options.most
    }
    /// How far the menu bar is scrolled, when not all machines fit.
    private(set) var firstShown = 0
    private var inMenuBar: Int { hosts.count { !options.hidden.contains($0.config.name) } }
    private lazy var scroller = IconScroller { [weak self] in self?.scroll($0) }
    func scroll(_ n: Int) {
        func start(_ first: Int) -> Int { shownRange(count: inMenuBar, most: options.most, first: first).lowerBound }
        let next = start(start(firstShown) + n)
        if next != firstShown { firstShown = next; redrawIcon() }
    }
    /// For a machine the menu bar does not show: red for something wrong, orange for something to do, like the marks in the panel.
    func trouble(_ h: HostMonitor) -> Heat? {
        let name = h.config.name
        switch h.status {
        case .offline: return alerts.muted.contains(name) ? nil : .hot
        case .denied: return .hot
        case .connecting, .needsSetup: return nil
        case .live:
            let m = h.messages(dismissed[name])
            return m.contains(where: \.urgent) ? .hot : !m.isEmpty && options.shows(.upkeep, name) ? .warm : nil
        }
    }
    /// Machines report one after another, and macOS does a lot of work for each new icon, so there is one for every round.
    private func redrawIconSoon() {
        guard redraw == nil else { return }
        let w = DispatchWorkItem { [weak self] in self?.redrawIcon() }
        redraw = w
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, redrawnAt + Double(every) - ProcessInfo.processInfo.systemUptime), execute: w)
    }
    /// Whether the menu bar panel, or the pinned one, can be seen.
    var menuIsOpen = true { didSet { hosts.forEach { $0.inMenu.paused = !menuIsOpen } } }
    var windowIsSeen = true { didSet { hosts.forEach { $0.inWindow.paused = !windowIsSeen } } }
}
