// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Network
import UserNotifications

/// Decides when a machine counts as offline. Kept free of clocks and system calls so it can be tested.
struct OfflineTracker {
    /// Long enough to ignore a dropped connection or a quick restart of the network.
    static let grace = 60.0
    private struct State { var seenLive = false, since: Double?, alerted = false }
    private var states: [String: State] = [:]
    private var lastTick: Double?
    mutating func rename(_ old: String, _ new: String) { states.rename(old, new) }

    /// - Parameters:
    ///   - live: every watched machine, and whether it is answering.
    ///   - online: whether this Mac has a network connection.
    /// - Returns: machines to announce as offline, and as back.
    mutating func tick(_ now: Double, live: [String: Bool], online: Bool) -> (down: [String], back: [String]) {
        // After sleep, give everything time to reconnect before judging it.
        let slept = lastTick.map { now - $0 > 30 } ?? false
        lastTick = now
        states = states.filter { live[$0.key] != nil }
        var down: [String] = [], back: [String] = []
        for (name, isLive) in live {
            var s = states[name] ?? State()
            if isLive {
                if s.alerted { back.append(name) }
                s = State(seenLive: true)
            } else if s.seenLive, !s.alerted {  // never seen since launch: the panel already shows it
                if !online || slept { s.since = nil }
                if online {
                    let since = s.since ?? now
                    s.since = since
                    if now - since >= Self.grace { s.alerted = true }
                }
            }
            if s.alerted, states[name]?.alerted != true { down.append(name) }
            states[name] = s
        }
        // Leaving home takes several machines away within moments. Announce those together.
        if !down.isEmpty {
            for (name, s) in states where !s.alerted && s.since != nil && live[name] == false {
                states[name]?.alerted = true; down.append(name)
            }
        }
        return (down.sorted(), back.sorted())
    }
}

/// Sends the notifications.
final class Alerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var enabled = UserDefaults.standard.object(forKey: "offlineAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "offlineAlerts"); if enabled { askPermission() } }
    }
    /// Machines not to be told about, such as a laptop that sleeps a lot.
    @Published var muted = Set(UserDefaults.standard.stringArray(forKey: "offlineAlertsMuted") ?? []) {
        didSet { UserDefaults.standard.set(Array(muted), forKey: "offlineAlertsMuted") }
    }
    /// Machines whose RAID, drives, containers and services are not watched.
    @Published var healthMuted = Set(UserDefaults.standard.stringArray(forKey: "healthAlertsMuted") ?? []) {
        didSet { UserDefaults.standard.set(Array(healthMuted), forKey: "healthAlertsMuted") }
    }
    /// Limits that differ from the usual ones, by machine and `Limit`.
    @Published var limits = UserDefaults.standard.dictionary(forKey: "alertLimits") as? [String: [String: Int]] ?? [:] {
        didSet { UserDefaults.standard.set(limits, forKey: "alertLimits") }
    }
    func rename(_ old: String, _ new: String) {
        muted.rename(old, new); healthMuted.rename(old, new); limits.rename(old, new)
        tracker.rename(old, new); problems.rename(old, new); watches.rename(old, new); services.rename(old, new)
    }
    func limit(_ l: Limit, _ machine: String) -> Int { limits[machine]?[l.rawValue] ?? l.usual }
    /// Notifications are not allowed for this app, so `banner` shows alerts instead.
    @Published var blocked = false
    let banner = Banner()

    private var tracker = OfflineTracker(), timer: Timer?, online = true
    private let path = NWPathMonitor()
    private var problems = ProblemTracker(), watches: [String: ContainerWatch] = [:], services: [String: ServiceWatch] = [:]
    private var statuses: () -> [String: Bool] = { [:] }, samples: () -> [String: Sample] = { [:] }
    /// Called with what the panel should say about a machine, such as a limit it is over.
    var show: (_ machine: String, _ problems: [Message]) -> Void = { _, _ in }
    /// Called for every event, also when no alert is sent for it.
    var log: (_ machine: String, _ text: String) -> Void = { _, _ in }

    /// - Parameters:
    ///   - statuses: every machine, and whether it is answering.
    ///   - samples: the latest reading of those that are.
    func begin(_ statuses: @escaping () -> [String: Bool], _ samples: @escaping () -> [String: Sample]) {
        self.statuses = statuses; self.samples = samples
        UNUserNotificationCenter.current().delegate = self
        if enabled { askPermission() }
        path.pathUpdateHandler = { [weak self] p in DispatchQueue.main.async { self?.online = p.status == .satisfied } }
        path.start(queue: .global())
        timer = .scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
    }

    func askPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in
            DispatchQueue.main.async { self?.blocked = !ok }
        }
    }

    private func tick() {
        let now = Date().timeIntervalSinceReferenceDate
        let r = tracker.tick(now, live: statuses(), online: online)
        r.down.forEach { log($0, "Offline") }
        r.back.forEach { log($0, "Back online") }
        let down = r.down.filter { !muted.contains($0) }, back = r.back.filter { !muted.contains($0) }
        if enabled, !down.isEmpty { send(Self.sentence(down, "offline"), "No answer for over a minute.") }
        if enabled, !back.isEmpty { send(Self.sentence(back, "back online"), "") }

        var conditions: [String: [Condition]] = [:]
        for (name, s) in samples() {
            conditions[name] = Problems.conditions(s, limits: { limit($0, name) }, health: !healthMuted.contains(name), containers: &watches[name, default: ContainerWatch()], services: &services[name, default: ServiceWatch()])
        }
        let events = problems.tick(now, conditions)
        for (name, c) in conditions { show(name, Problems.toShow(c, going: problems.going(name))) }
        for e in events { log(e.machine, String(e.title.dropFirst(e.machine.count + 2))) }
        // Several at once, for example when Docker stops, are one alert for each machine.
        if enabled {
            for (machine, es) in Dictionary(grouping: events, by: \.machine).sorted(by: { $0.key < $1.key }) {
                if es.count == 1 { send(es[0].title, es[0].detail) } else {
                    let texts = es.map { String($0.title.dropFirst(machine.count + 2)) }
                    send("\(machine): \(es.count) changes", texts.prefix(4).joined(separator: "\n") + (texts.count > 4 ? "\nand \(texts.count - 4) more" : ""))
                }
            }
        }
    }

    static func sentence(_ names: [String], _ what: String) -> String {
        "\(ListFormatter.localizedString(byJoining: names)) \(names.count == 1 ? "is" : "are") \(what)"
    }

    func sendTest() { send("This is a test alert", "Problems are announced like this.") }

    /// Asks macOS each time, and falls back to `banner`, so an alert is never silently lost.
    private func send(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        let fallback = { DispatchQueue.main.async { self.blocked = true; self.banner.show(title, body) } }
        center.getNotificationSettings { s in
            guard s.authorizationStatus == .authorized || s.authorizationStatus == .provisional else { fallback(); return }
            DispatchQueue.main.async { self.blocked = false }
            let c = UNMutableNotificationContent()
            c.title = title; c.body = body; c.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { if $0 != nil { fallback() } }
        }
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
}
