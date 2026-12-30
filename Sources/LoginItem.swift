// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Opens the app at login with a launch agent. SMAppService ties the login item to one exact
/// build of an app without a developer signature, and refuses it after every rebuild.
enum LoginItem {
    static func file(_ id: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(id).plist")
    }
    static func agent(_ id: String, _ executable: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "Label": id, "ProgramArguments": [executable], "RunAtLoad": true, "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua", "AssociatedBundleIdentifiers": [id],
        ] as [String: Any], format: .xml, options: 0)
    }
    /// On only when it would open this copy of the app.
    static func isOn(_ id: String, _ executable: String) -> Bool {
        guard let d = try? Data(contentsOf: file(id)), let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return false }
        return p["ProgramArguments"] as? [String] == [executable]
    }
    /// Takes effect at the next login.
    static func set(_ on: Bool, _ id: String, _ executable: String) throws {
        let f = file(id)
        if on {
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try agent(id, executable).write(to: f, options: .atomic)
        } else if FileManager.default.fileExists(atPath: f.path) { try FileManager.default.removeItem(at: f) }
    }
}
