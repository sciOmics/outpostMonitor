// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// What is typed into the Add machine window, and what it means.
struct NewMachine: Equatable {
    enum Kind: String, CaseIterable, Identifiable { case ssh = "Linux or Mac", synology = "Synology NAS", local = "This Mac"; var id: String { rawValue } }
    var kind = Kind.ssh
    var name = "", address = "", user = "", port = "", key = ""
    var login = SNMPCredentials(user: "", auth: "", priv: "")

    private static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func plain(_ s: String) -> Bool { !s.isEmpty && !s.hasPrefix("-") && !s.contains(where: { $0.isWhitespace || $0.isNewline }) }

    /// What to change before it can be used, or nil.
    func problem(taken: [HostConfig]) -> String? {
        let n = Self.trim(name), a = Self.trim(address), u = Self.trim(user), p = Self.trim(port)
        if n.isEmpty { return "Give it a name." }
        if taken.contains(where: { $0.name.caseInsensitiveCompare(n) == .orderedSame }) { return "There already is a machine named \(n)." }
        if kind == .local { return taken.contains { $0.local == true } ? "This Mac is already in the list." : nil }
        // ssh would read a leading "-" as one of its options.
        if !Self.plain(a) { return a.isEmpty ? "Enter its address." : "The address can't start with \"-\" or contain spaces." }
        if !p.isEmpty, !(Int(p).map { (1...65535).contains($0) } ?? false) { return "The port is a number from 1 to 65535." }
        switch kind {
        case .ssh:
            if !u.isEmpty, !Self.plain(u) || u.contains("@") { return "The user name can't start with \"-\" or contain spaces or \"@\"." }
        case .synology:
            if a.contains(":") { return "Enter the address without a port." }
            if login.user.isEmpty || login.auth.count < 8 || login.priv.count < 8 { return "Enter the username and both passwords (at least 8 characters each)." }
        case .local: break
        }
        return nil
    }

    /// What is wrong with a new name for a machine that is in the list, or nil.
    static func problem(renaming old: String, to new: String, taken: [String]) -> String? {
        if trim(new).isEmpty { return "Give it a name." }
        if taken.contains(where: { $0 != old && $0.caseInsensitiveCompare(trim(new)) == .orderedSame }) { return "There already is a machine named \(trim(new))." }
        return nil
    }

    var config: HostConfig {
        let n = Self.trim(name), a = Self.trim(address), u = Self.trim(user), p = Self.trim(port), k = Self.trim(key)
        switch kind {
        case .local: return HostConfig(name: n, local: true)
        case .synology: return HostConfig(name: n, snmp: p.isEmpty || p == "161" ? a : "\(a):\(p)")
        case .ssh: return HostConfig(name: n, ssh: (k.isEmpty ? [] : ["-i", k]) + (p.isEmpty ? [] : ["-p", p]) + [u.isEmpty ? a : "\(u)@\(a)"])
        }
    }
}

/// The key a server shows the first time. It is saved only after the user has seen it.
struct ServerKey: Equatable { var line: String, fingerprint: String, file: String }

enum ServerKeys {
    enum Failure: Error, Equatable { case useTerminal, notFound }

    /// Runs a tool and returns what it prints. It is stopped after `seconds`.
    private static func run(_ tool: String, _ args: [String], input: String = "", seconds: Double = 12) -> String {
        let p = Process(), out = Pipe(), inp = Pipe()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = out; p.standardInput = inp; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let stop = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: stop)
        try? inp.fileHandleForWriting.write(contentsOf: Data(input.utf8)); try? inp.fileHandleForWriting.close()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); stop.cancel()
        return String(decoding: d, as: UTF8.self)
    }

    /// Asks the server for its key. Call this off the main thread.
    static func fetch(_ ssh: [String]) -> Result<ServerKey, Failure> {
        // ssh itself says which address, port and file it would use, including ~/.ssh/config.
        var s: [String: String] = [:]
        for l in run("/usr/bin/ssh", ["-G"] + ssh.map { ($0 as NSString).expandingTildeInPath }).split(separator: "\n") {
            let p = l.split(separator: " ", maxSplits: 1).map(String.init)
            if p.count == 2, s[p[0]] == nil { s[p[0]] = p[1] }
        }
        guard let host = s["hostname"], !host.hasPrefix("-") else { return .failure(.notFound) }
        // These need a connection through another machine, which ssh-keyscan can't make.
        guard ["proxyjump", "proxycommand", "hostkeyalias"].allSatisfy({ s[$0] == nil || s[$0] == "none" }) else { return .failure(.useTerminal) }
        let scan = run("/usr/bin/ssh-keyscan", ["-T", "8", "-p", s["port"] ?? "22", "-t", "ed25519,ecdsa,rsa", host]).split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
        guard let line = ["ssh-ed25519", "ecdsa-", "ssh-rsa"].lazy.compactMap({ t in scan.first { $0.split(separator: " ").count == 3 && $0.split(separator: " ")[1].hasPrefix(t) } }).first else { return .failure(.notFound) }
        let print = run("/usr/bin/ssh-keygen", ["-lf", "-"], input: line + "\n").split(separator: " ").first { $0.hasPrefix("SHA256:") }
        guard let print else { return .failure(.notFound) }
        let file = (s["userknownhostsfile"] ?? "~/.ssh/known_hosts").split(separator: " ").first.map(String.init) ?? "~/.ssh/known_hosts"
        return .success(ServerKey(line: line, fingerprint: String(print), file: (file as NSString).expandingTildeInPath))
    }

    static func save(_ k: ServerKey) throws {
        let fm = FileManager.default, url = URL(fileURLWithPath: k.file).resolvingSymlinksInPath()
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let h = try FileHandle(forUpdating: url); defer { try? h.close() }
        let end = try h.seekToEnd()
        var text = k.line + "\n"
        if end > 0 { try h.seek(toOffset: end - 1); if try h.read(upToCount: 1) != Data("\n".utf8) { text = "\n" + text } }
        try h.seekToEnd()
        try h.write(contentsOf: Data(text.utf8))
    }
}

/// A terminal connected to a machine. What is typed there is between the user and the machine; the app takes no part in it.
enum TerminalSession {
    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// A script for the terminal app. It deletes itself first, so nothing is left behind.
    static func script(_ ssh: [String], tool: String = "/usr/bin/ssh") -> String {
        // With a key file, only that key is offered: servers ban addresses after a few wrong ones.
        let args = (ssh.contains { $0.hasPrefix("-i") } ? ["-o", "IdentitiesOnly=yes"] : []) + ssh.map { ($0 as NSString).expandingTildeInPath }
        return "#!/bin/sh\nrm -f \"$0\"; rmdir \"$(dirname \"$0\")\"\nclear\nexec \(([tool] + args).map(quoted).joined(separator: " "))\n"
    }

    /// The script's file. Its name is the title of the window in some terminal apps.
    static func write(_ name: String, _ ssh: [String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("outpost-terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let safe = String(name.map { "/:\0".contains($0) ? "-" : $0 })
        let file = folder.appendingPathComponent((safe.hasPrefix(".") ? "_" : "") + safe + ".command")
        try Data(script(ssh).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }
}
