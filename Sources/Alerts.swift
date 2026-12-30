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
    /// Notifications are not allowed for this app, so `banner` shows alerts instead.
    @Published var blocked = false
    let banner = Banner()

    private var tracker = OfflineTracker(), timer: Timer?, online = true
    private let path = NWPathMonitor()
    private var statuses: () -> [String: Bool] = { [:] }

    func begin(_ statuses: @escaping () -> [String: Bool]) {
        self.statuses = statuses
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
        let watched = enabled ? statuses().filter { !muted.contains($0.key) } : [:]
        let r = tracker.tick(Date().timeIntervalSinceReferenceDate, live: watched, online: online)
        if !r.down.isEmpty { send(Self.sentence(r.down, "offline"), "No answer for over a minute.") }
        if !r.back.isEmpty { send(Self.sentence(r.back, "back online"), "") }
    }

    static func sentence(_ names: [String], _ what: String) -> String {
        "\(ListFormatter.localizedString(byJoining: names)) \(names.count == 1 ? "is" : "are") \(what)"
    }

    func sendTest() { send("This is a test alert", "Offline machines are announced like this.") }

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
