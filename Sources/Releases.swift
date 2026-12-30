// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// What GitHub says about the newest published version. Versions are year.month.count, such as 26.12.1.
enum Release: Equatable {
    case version(String), none, failed(String)
    static let api = URL(string: "https://api.github.com/repos/sciOmics/outpostMonitor/releases/latest")!
    /// Where people are sent. Always this address, never one from the answer.
    static let page = URL(string: "https://github.com/sciOmics/outpostMonitor/releases/latest")!

    /// Three numbers, with or without a "v" in front. Nil for anything else.
    static func numbers(_ s: String) -> [Int]? {
        let parts = (s.hasPrefix("v") ? s.dropFirst() : s[...]).split(separator: ".", omittingEmptySubsequences: false)
        let n = parts.compactMap { $0.count <= 4 && $0.allSatisfy { ("0"..."9").contains($0) } ? Int($0) : nil }
        return parts.count == 3 && n.count == 3 ? n : nil
    }
    static func newer(_ a: String, than b: String) -> Bool {
        guard let a = numbers(a), let b = numbers(b) else { return false }
        return b.lexicographicallyPrecedes(a)
    }
    static func read(_ status: Int, _ data: Data) -> Release {
        switch status {
        case 200:
            let tag = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["tag_name"] as? String
            return tag.flatMap(numbers).map { .version($0.map(String.init).joined(separator: ".")) } ?? .failed("GitHub's answer was not understood.")
        case 404: return .none
        case 403, 429: return .failed("GitHub is getting too many requests from your network. Try again later.")
        default: return .failed("GitHub answered with error \(status).")
        }
    }
    /// A clock that was set back does not stop the checks.
    static func due(_ now: Double, last: Double) -> Bool { now - last >= 86400 || last > now + 60 }
}

/// Asks GitHub for the newest version: when the user clicks, or once a day if they turned that on.
/// It only says that there is one, and never downloads or installs anything.
final class ReleaseChecker: ObservableObject {
    let current: String
    private let url: URL, d: UserDefaults
    private var timer: Timer?
    @Published var daily: Bool { didSet { d.set(daily, forKey: "checkForUpdates"); tick() } }
    /// The newest version the last time GitHub answered.
    @Published private(set) var found: String? { didSet { d.set(found, forKey: "updateFound") } }
    @Published private(set) var skipped: String? { didSet { d.set(skipped, forKey: "updateSkipped") } }
    @Published private(set) var checking = false
    @Published private(set) var answer: Release?

    init(_ current: String, url: URL = Release.api, defaults: UserDefaults = .standard) {
        self.current = current; self.url = url; d = defaults
        daily = d.bool(forKey: "checkForUpdates"); found = d.string(forKey: "updateFound"); skipped = d.string(forKey: "updateSkipped")
    }
    var available: String? { found.flatMap { Release.newer($0, than: current) ? $0 : nil } }
    /// What the panel mentions: a newer version that was not dismissed.
    var news: String? { available == skipped ? nil : available }
    func skip() { skipped = available }
    var status: String {
        if checking { return "Checking…" }
        if case .failed(let why) = answer { return why }
        if let v = available { return "Version \(v) is available." }
        switch answer { case .version: return "You have the newest version."; case .none?: return "No version has been published yet."; default: return "" }
    }

    func begin() {
        tick()
        timer = .scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 300
    }
    private func tick() { if daily, Release.due(Date().timeIntervalSince1970, last: d.double(forKey: "updateCheckedAt")) { check() } }

    func check() {
        if checking { return }
        checking = true
        // Nothing that tells one user from another: no cookies, and the same few headers for everyone.
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 15; c.timeoutIntervalForResource = 30
        c.httpAdditionalHeaders = ["User-Agent": "OutpostMonitor", "Accept-Language": "en", "Accept": "application/vnd.github+json"]
        let s = URLSession(configuration: c)
        s.dataTask(with: url) { [weak self] data, r, error in
            let a: Release = (r as? HTTPURLResponse).map { .read($0.statusCode, data ?? Data()) } ?? .failed("Could not reach GitHub: \(error?.localizedDescription ?? "no answer")")
            DispatchQueue.main.async { self?.got(a) }
        }.resume()
        s.finishTasksAndInvalidate()
    }
    /// After a failure, the daily check tries again in an hour.
    func got(_ a: Release) {
        checking = false; answer = a
        switch a { case .version(let v): found = v; case .none: found = nil; case .failed: return }
        d.set(Date().timeIntervalSince1970, forKey: "updateCheckedAt")
    }
}
