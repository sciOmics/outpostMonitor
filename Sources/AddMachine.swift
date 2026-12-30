// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

final class AddModel: ObservableObject {
    enum Result: Equatable {
        case none, testing, works(String), failed(String)
        /// The server's key is not known yet.
        case unknownKey, key(ServerKey)
        /// Something to run in Terminal, and why.
        case command(String, String)
    }
    @Published var new = NewMachine() { didSet { if new != oldValue { cancel() } } }
    @Published var result = Result.none
    @Published var error: String?
    private var test: HostMonitor?, attempt = 0, timer: Timer?
    let store: Store
    init(_ store: Store) { self.store = store }
    deinit { test?.stop(); timer?.invalidate() }

    var problem: String? { new.problem(taken: store.hosts.map(\.config)) }

    func cancel() { attempt += 1; test?.stop(); test = nil; timer?.invalidate(); result = .none; error = nil }

    /// Connects once, with what was typed. Nothing is saved.
    func run() {
        cancel()
        let h = HostMonitor(new.config, login: new.kind == .synology ? new.login : nil), mine = attempt
        test = h; result = .testing
        h.onChange = { [weak self] in
            // Not from inside the machine's own update.
            RunLoop.main.perform(inModes: [.common]) { if let self, self.attempt == mine { self.check(h) } }
        }
        timer = .scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in self?.finish(.failed("No answer after 25 seconds.")) }
        h.start()
    }

    private func finish(_ r: Result) { cancel(); result = r }

    private func check(_ h: HostMonitor) {
        switch h.status {
        case .live:
            guard let s = h.sample else { return }
            finish(.works(["\(s.cores) cores", "\(bytes(s.memTotal)) memory", s.gpus.isEmpty ? nil : "\(s.gpus.count) GPU", "up \(duration(s.uptime))"].compactMap { $0 }.joined(separator: ", ")))
        case .offline(let m): finish(.failed(m))
        case .denied(let m):
            let ssh = new.config.ssh ?? [], shown = ssh.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
            if h.lastError.contains("IDENTIFICATION HAS CHANGED") {
                finish(.failed("This server's key is not the one your Mac has saved. That happens after a reinstall, but it can also mean something is intercepting the connection. Check before you go on."))
            } else if h.lastError.contains("Host key verification failed") { finish(.unknownKey) } else if !ssh.isEmpty {
                finish(.command("ssh-copy-id \(shown)", "It answered, but did not accept your SSH key. Run this in Terminal to allow it, then test again. Keys that need a passphrase can't be used."))
            } else { finish(.failed(m)) }
        case .connecting, .needsSetup: break
        }
    }

    func fetchKey() {
        let ssh = new.config.ssh ?? [], shown = ssh.joined(separator: " ")
        attempt += 1; let mine = attempt
        result = .testing
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = ServerKeys.fetch(ssh)
            RunLoop.main.perform(inModes: [.common]) {
                guard let self, self.attempt == mine else { return }
                switch r {
                case .success(let k): self.result = .key(k)
                case .failure(.useTerminal): self.result = .command("ssh \(shown)", "This machine is reached through another one. Connect once in Terminal and accept its key there, then test again.")
                case .failure(.notFound): self.result = .failed("Could not read the server's key.")
                }
            }
        }
    }

    func trust(_ k: ServerKey) {
        do { try ServerKeys.save(k); run() } catch { result = .failed("Could not save the key: \(error.localizedDescription)") }
    }

    /// Returns true once it is in the list.
    func add() -> Bool {
        guard problem == nil else { return false }
        cancel()
        error = store.add(new.config, login: new.kind == .synology ? new.login : nil)
        return error == nil
    }
}

struct AddMachineView: View {
    @StateObject private var model: AddModel
    let done: () -> Void
    init(store: Store, done: @escaping () -> Void) { _model = StateObject(wrappedValue: AddModel(store)); self.done = done }
    init(model: AddModel) { _model = StateObject(wrappedValue: model); done = {} }

    private func field(_ title: String, _ hint: String, _ text: Binding<String>) -> some View {
        GridRow { Text(title).gridColumnAlignment(.trailing); TextField(hint, text: text).accessibilityLabel(title) }
    }
    private func secret(_ title: String, _ text: Binding<String>) -> some View {
        GridRow { Text(title).gridColumnAlignment(.trailing); SecureField("", text: text).accessibilityLabel(title) }
    }
    private func note(_ s: String) -> some View { Text(s).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Type", selection: Binding(get: { model.new.kind }, set: { k in
                model.new.kind = k
                if k == .local, model.new.name.isEmpty { model.new.name = "This Mac" }
            })) { ForEach(NewMachine.Kind.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                field("Name", "Desktop", $model.new.name)
                switch model.new.kind {
                case .ssh:
                    field("Address", "server.example.com, or a name from ~/.ssh/config", $model.new.address)
                    field("User", "same as on this Mac", $model.new.user)
                    field("Port", "22", $model.new.port)
                    field("Key file", "optional, such as ~/.ssh/id_ed25519", $model.new.key)
                case .synology:
                    field("Address", "192.168.1.10", $model.new.address)
                    field("Username", "", $model.new.login.user)
                    secret("Authentication password (SHA)", $model.new.login.auth)
                    secret("Privacy password (AES)", $model.new.login.priv)
                case .local: EmptyView()
                }
            }.textFieldStyle(.roundedBorder)
            switch model.new.kind {
            case .ssh: note("Outpost logs in with your SSH key, only reads, and installs nothing there.")
            case .synology: note("Turn on SNMPv3 in DSM first: Control Panel → Terminal & SNMP → SNMP, with SHA and AES. The login is saved in your Mac's keychain.")
            case .local: note("Read directly, without SSH.")
            }
            result
            if let e = model.error { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if let p = model.problem, !model.new.name.isEmpty || !model.new.address.isEmpty { note(p) }
                Spacer()
                Button("Test connection") { model.run() }.disabled(model.problem != nil || model.result == .testing)
                Button("Add") { if model.add() { done() } }.keyboardShortcut(.defaultAction).disabled(model.problem != nil)
            }
        }.font(.system(size: 12)).padding(16).frame(width: 460)
    }

    @ViewBuilder private var result: some View {
        switch model.result {
        case .none: EmptyView()
        case .testing: HStack(spacing: 6) { ProgressView().controlSize(.small); note("Connecting…") }
        case .works(let s): Label { Text("It works: \(s)") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        case .failed(let m): Label { Text(m).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "xmark.circle.fill").foregroundStyle(.red) }
        case .unknownKey:
            VStack(alignment: .leading, spacing: 6) {
                note("Your Mac has not connected to this server before.")
                Button("Show its key") { model.fetchKey() }
            }
        case .key(let k):
            VStack(alignment: .leading, spacing: 6) {
                Text("The server's key is:")
                Text(k.fingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                note("To be sure it is your server, compare this with what it prints for: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
                Button("Trust this key and test again") { model.trust(k) }
            }
        case .command(let c, let why):
            VStack(alignment: .leading, spacing: 6) {
                note(why)
                HStack {
                    Text(c).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c, forType: .string) }.controlSize(.small)
                }
            }
        }
    }
}
