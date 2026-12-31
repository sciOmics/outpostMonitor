// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

func bytes(_ v: Double) -> String {
    var v = v, i = 0
    let units = ["B", "KB", "MB", "GB", "TB"]
    while v >= 1000, i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: v < 10 && i > 0 ? "%.1f %@" : "%.0f %@", v, units[i])
}
func percent(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }
func duration(_ s: Double) -> String {
    let m = Int(s) / 60
    return m >= 1440 ? "\(m / 1440)d \(m % 1440 / 60)h" : "\(m / 60)h \(m % 60)m"
}
func level(_ v: Double) -> Color { v >= 0.9 ? .red : v >= 0.75 ? .orange : .accentColor }

struct Meter: View {
    let label: String, value: Double?, detail: Text
    var warns = true
    var body: some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(width: 62, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.1))
                    Capsule().fill(warns ? level(value ?? 0) : .accentColor).frame(width: g.size.width * min(1, value ?? 0))
                }
            }.frame(height: 5)
            Text(percent(value)).monospacedDigit().frame(width: 36, alignment: .trailing)
            detail.foregroundStyle(.secondary).monospacedDigit().lineLimit(1).frame(width: 112, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

extension Meter { init(label: String, value: Double?, detail: String) { self.init(label: label, value: value, detail: Text(verbatim: detail)) } }

struct Sparkline: View {
    let values: [Double]
    var top = 1.0, label = "CPU"
    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1 else { return }
            let step = size.width / Double(HostMonitor.historyLength - 1)
            let x0 = size.width - step * Double(values.count - 1)
            var line = Path()
            for (i, v) in values.enumerated() {
                let p = CGPoint(x: x0 + step * Double(i), y: 1 + (size.height - 2) * (1 - min(1, v / top)))
                if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: x0, y: size.height))
            area.closeSubpath()
            ctx.fill(area, with: .color(.accentColor.opacity(0.18)))
            ctx.stroke(line, with: .color(.accentColor), lineWidth: 1.2)
        }
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.04)))
        .accessibilityLabel("\(label) over the last three minutes")
    }
}

extension HostMonitor {
    var color: Color { switch status { case .live: .green; case .connecting: .yellow; case .offline, .needsSetup: .gray; case .denied: .red } }
}

struct SetupForm: View {
    @ObservedObject var host: HostMonitor
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Enter the SNMPv3 login you created in DSM. It is saved in your Mac's keychain.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Username", text: $host.form.user)
            SecureField("Authentication password (SHA)", text: $host.form.auth)
            SecureField("Privacy password (AES)", text: $host.form.priv)
            if let e = host.formError { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Button("Save and connect") { host.saveForm() }.controlSize(.small)
        }.textFieldStyle(.roundedBorder)
    }
}

struct HostCard: View {
    let host: HostMonitor
    @ObservedObject var updates: Updates
    let options: MenuBarOptions
    @ObservedObject var alerts: Alerts
    @Binding var expanded: Set<String>
    @Binding var collapsed: Set<String>
    @Binding var dismissed: [String: Set<String>]
    /// Every machine, for collapsing them all at once.
    let names: [String]
    private var isCollapsed: Bool { collapsed.contains(host.config.name) }
    private func toggleCollapsed() {
        let n = host.config.name, all = NSEvent.modifierFlags.contains(.option)
        if isCollapsed { if all { collapsed = [] } else { collapsed.remove(n) } } else if all { collapsed.formUnion(names) } else { collapsed.insert(n) }
    }
    /// What a collapsed machine still says when something is wrong.
    private var trouble: String? {
        switch host.status {
        case .live: messages.first { $0.urgent }?.text
        case .connecting: nil
        case .offline: "Offline"
        case .denied: "Can't connect"
        case .needsSetup: "Needs its login"
        }
    }
    private var isOpen: Bool { options.click == .expand && expanded.contains(host.config.name) }
    private func click() {
        let n = host.config.name
        if options.click == .window { Windows.shared.machine(n) } else if isCollapsed { collapsed.remove(n) } else if isOpen { expanded.remove(n) } else { expanded.insert(n) }
    }
    private func shows(_ i: PanelItem) -> Bool { options.shows(i, host.config.name) }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button(action: toggleCollapsed) {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(isCollapsed ? 0 : 90)).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 12, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("\(isCollapsed ? "Show" : "Show only the name of") \(host.config.name). Hold Option for all machines.")
                .accessibilityLabel("\(isCollapsed ? "Expand" : "Collapse") \(host.config.name)")
                Button(action: click) {
                    HStack(spacing: 6) {
                        Circle().fill(host.color).frame(width: 7, height: 7)
                        Text(host.config.name).font(.headline).lineLimit(1)
                        if host.status == .live { marks }
                        Spacer()
                        if isCollapsed {
                            if let trouble { Text(trouble).foregroundStyle(host.color == .gray ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red)).lineLimit(1) }
                        } else if host.status == .live, let s = host.sample {
                            Text("up \(duration(s.uptime))").foregroundStyle(.secondary)
                        }
                        Image(systemName: "ellipsis").foregroundStyle(isOpen ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary)).font(.system(size: 12, weight: .semibold)).frame(height: 13)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(isOpen ? "Hide details" : "Details: programs, containers and health")
                if !isCollapsed { HistoryButton(name: host.config.name).buttonStyle(.plain).foregroundStyle(.secondary) }
                if host.config.ssh != nil, !isCollapsed { TerminalButton(config: host.config).buttonStyle(.plain).foregroundStyle(.secondary) }
            }
            if !isCollapsed {
                switch host.status {
                case .live: if let s = host.sample { stats(s); if isOpen { details(s) } }
                case .connecting: Text("Connecting…").foregroundStyle(.secondary)
                case .offline(let m): problem("Offline, retrying", m)
                case .denied(let m):
                    problem(m, nil)
                    if host.config.snmp != nil { SetupForm(host: host) }
                case .needsSetup: SetupForm(host: host)
                }
            }
        }
        .font(.system(size: 11))
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.05)))
    }

    private var messages: [Message] { host.messages(dismissed[host.config.name]).filter { $0.urgent || shows(.upkeep) } }

    /// Red for something wrong, orange for something to do. What it is appears on hover, and below when the card is open.
    @ViewBuilder private var marks: some View {
        let w = messages.filter(\.urgent).map(\.text), n = messages.filter { !$0.urgent }.map(\.text)
        if !w.isEmpty { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(w.joined(separator: "\n")).accessibilityLabel("Warning: \(w.joined(separator: ", "))") }
        if !n.isEmpty { Image(systemName: "wrench.adjustable.fill").foregroundStyle(.orange).help(n.joined(separator: "\n")).accessibilityLabel("To do: \(n.joined(separator: ", "))") }
    }

    private func problem(_ title: String, _ detail: String?) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer()
            Button("Retry") { host.start() }.controlSize(.small)
        }
    }

    private func list(_ title: String, _ programs: [Program], _ value: @escaping (Program) -> String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.secondary)
            ForEach(programs.prefix(5)) { p in
                HStack(spacing: 4) {
                    Text(p.count > 1 ? "\(p.name) ×\(p.count)" : p.name).lineLimit(1).truncationMode(.middle).help(p.name)
                    Spacer(minLength: 2)
                    Text(value(p)).monospacedDigit().foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The short version of the machine's window.
    @ViewBuilder private func details(_ s: Sample) -> some View {
        Divider()
        if !s.programs.isEmpty {
            HStack(alignment: .top, spacing: 14) {
                list("Most CPU", s.programs.sorted { ($0.cpu ?? 0) > ($1.cpu ?? 0) }) { String(format: "%.1f%%", ($0.cpu ?? 0) * 100) }
                list("Most memory", s.programs.sorted { $0.memory > $1.memory }) { bytes($0.memory) }
            }
            if !s.gpuPrograms.isEmpty { list("GPU memory", s.gpuPrograms.sorted { $0.memory > $1.memory }) { bytes($0.memory) } }
        }
        HStack {
            if !s.containers.isEmpty {
                let running = s.containers.filter { $0.state == "running" }.count
                Text("Containers: \(running) running, \(s.containers.count - running) not").foregroundStyle(.secondary)
            }
            Spacer()
            Button("More") { Windows.shared.machine(host.config.name) }.controlSize(.small).help("Open its window")
        }
    }

    @ViewBuilder private func diskIO(_ s: Sample) -> some View {
        HStack {
            Text("Disk I/O"); Spacer()
            Text("peak \(bytes(host.ioHistory.max() ?? 0))/s").foregroundStyle(.secondary).monospacedDigit()
        }.padding(.top, 2)
        Sparkline(values: host.ioHistory, top: max(1_048_576, host.ioHistory.max() ?? 0), label: "Disk I/O")
        ForEach(s.volumeIO) { v in
            Meter(label: v.name, value: v.busy, detail: "R \(v.read.map(bytes) ?? "–")  W \(v.write.map(bytes) ?? "–")")
        }
        // Without volumes, as on Linux, a few drives fit with their speeds.
        if s.volumeIO.isEmpty, s.driveIO.count <= 3 {
            ForEach(s.driveIO) { d in Meter(label: d.name, value: d.busy, detail: "R \(d.read.map(bytes) ?? "–")  W \(d.write.map(bytes) ?? "–")") }
        } else { drives(s) }
    }

    private func drives(_ s: Sample) -> some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(s.driveIO) { d in
                VStack(spacing: 2) {
                    Text(percent(d.busy)).monospacedDigit()
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.primary.opacity(0.1))
                            Capsule().fill(level(d.busy ?? 0)).frame(width: g.size.width * (d.busy ?? 0))
                        }
                    }.frame(height: 4)
                    Text(d.name).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                }.frame(maxWidth: .infinity)
                .help("\(d.name): read \(d.read.map(bytes) ?? "–")/s, write \(d.write.map(bytes) ?? "–")/s")
                .accessibilityElement(children: .combine)
            }
        }.font(.system(size: 10))
    }

    private func heat(_ l: Limit, _ t: Double) -> Text { alerts.text(l, t, host.config.name) }
    private func driveText(_ d: String, _ t: [Double]) -> Text {
        switch t.count { case 0: Text(d); case 1: Text("\(d) · \(heat(.driveTemp, t[0]))"); default: Text("\(d) · \(heat(.driveTemp, t[0])) to \(heat(.driveTemp, t[1]))") }
    }

    @ViewBuilder private func stats(_ s: Sample) -> some View {
        MessageList(messages: messages) { dismissed[host.config.name, default: []].formUnion($0) }
        if shows(.upkeep) {
            if let d = driveSummary(s.drives) { driveText(d, driveTemps(s.drives)).foregroundStyle(.secondary).monospacedDigit() }
        }
        if shows(.cpu) {
            Sparkline(values: host.cpuHistory)
            Meter(label: "CPU", value: s.cpu, detail: s.temp.map { Text("\(String(s.cores)) cores · \(heat(.cpuTemp, $0))") } ?? Text("\(String(s.cores)) cores"))
        }
        if shows(.memory) {
            Meter(label: "Memory", value: s.memFraction, detail: "\(bytes(s.memTotal - s.memAvail)) / \(bytes(s.memTotal))")
        }
        if shows(.gpu) {
            ForEach(Array(s.gpus.enumerated()), id: \.offset) { _, g in
                Meter(label: "GPU", value: g.util, detail: heat(.gpuTemp, g.temp), warns: false)
                Meter(label: "GPU mem", value: g.memTotal > 0 ? g.memUsed / g.memTotal : 0, detail: "\(bytes(g.memUsed)) / \(bytes(g.memTotal))")
            }
        }
        if shows(.space) {
            ForEach(s.disks) { d in
                Meter(label: d.mount, value: d.fraction, detail: "\(bytes(d.avail)) free")
            }
        }
        if shows(.disk), !s.volumeIO.isEmpty || !s.driveIO.isEmpty { diskIO(s) }
        if shows(.network) {
            HStack {
                Text("↓ \(s.rx.map(bytes) ?? "–")/s   ↑ \(s.tx.map(bytes) ?? "–")/s")
                Spacer()
                Text("load \(s.load)")
            }.monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// Messages about a machine, each with an x. Those that are not urgent share a line if they fit.
struct MessageList: View {
    let messages: [Message], dismiss: ([String]) -> Void
    private func line(_ m: Message) -> some View {
        HStack(spacing: 3) {
            Text(m.text).foregroundStyle(m.urgent ? .red : .orange).fontWeight(m.urgent ? .medium : .regular)
            Button { dismiss(m.keys) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary).frame(width: 14, height: 14).contentShape(Rectangle()) }
                .buttonStyle(.plain).help("Dismiss until it changes").accessibilityLabel("Dismiss: \(m.text)")
        }
    }
    var body: some View {
        let todo = messages.filter { !$0.urgent }
        ForEach(messages.filter(\.urgent)) { line($0) }
        if !todo.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { ForEach(todo) { line($0).fixedSize() } }
                VStack(alignment: .leading, spacing: 2) { ForEach(todo) { line($0) } }
            }
        }
    }
}

struct Tight: LabelStyle { func makeBody(configuration c: Configuration) -> some View { HStack(alignment: .firstTextBaseline, spacing: 4) { c.icon; c.title } } }

/// The machines' cards, dealt out over columns.
struct Cards: View {
    @ObservedObject var store: Store
    let columns: Int
    private func card(_ h: HostMonitor) -> some View {
        HostCard(host: h, updates: width == nil ? h.inWindow : h.inMenu, options: store.options, alerts: store.alerts, expanded: $store.expanded, collapsed: $store.options.collapsed, dismissed: $store.dismissed, names: store.hosts.map(\.config.name))
    }
    /// Of one column, in the menu bar panel; nil fills the window it is in.
    var width: CGFloat?
    var body: some View {
        let place = cardColumns(collapsed: store.hosts.map { store.options.collapsed.contains($0.config.name) }, count: columns)
        HStack(alignment: .top, spacing: 8) {
            ForEach(0..<columns, id: \.self) { c in
                VStack(spacing: 8) {
                    ForEach(Array(store.hosts.enumerated()).filter { place[$0.offset] == c }.map(\.element)) { card($0) }
                }.frame(width: width).frame(maxWidth: .infinity)
            }
        }
    }
}

struct HistoryButton: View {
    let name: String
    var body: some View {
        Button { Windows.shared.machine(name, tab: .history) } label: { Image(systemName: "chart.xyaxis.line").font(.system(size: 11)) }
            .help("Usage over time").accessibilityLabel("Usage over time of \(name)")
    }
}

struct TerminalButton: View {
    let config: HostConfig
    var body: some View {
        Button { Windows.shared.terminal(config) } label: { Image(systemName: "terminal").font(.system(size: 11)) }
            .help("Open a terminal on \(config.name)").accessibilityLabel("Open a terminal on \(config.name)")
    }
}
struct SettingsButton: View {
    var body: some View { Button { Windows.shared.settings() } label: { Image(systemName: "gearshape") }.help("Settings").accessibilityLabel("Settings") }
}
struct NoMachines: View {
    var body: some View { VStack(spacing: 8) { Text("No machines yet").foregroundStyle(.secondary); Button("Add machine…") { Windows.shared.add() } }.padding(24).frame(width: 300) }
}

/// Says that there is a newer version, until it is dismissed.
struct ReleaseNote: View {
    @ObservedObject var releases: ReleaseChecker
    var body: some View {
        if let v = releases.news {
            HStack(spacing: 5) {
                Text("Version \(v) is out").lineLimit(1)
                Link("What’s new", destination: Release.page).help("Opens GitHub in your browser")
                Button { releases.skip() } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary).frame(width: 14, height: 14).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help("Hide until the next version").accessibilityLabel("Hide until the next version")
            }.fixedSize()
        }
    }
}

/// What a click on the menu bar icon shows.
struct Panel: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    static let column = 380.0
    /// Automatic is two columns from four machines up, so the panel fits a laptop screen.
    private var columns: Int { min(store.options.columns == 0 ? (store.hosts.count > 3 ? 2 : 1) : store.options.columns, max(1, store.hosts.count)) }
    private var tallest: Double { (NSScreen.main?.visibleFrame.height ?? 900) - 70 }
    var body: some View {
        VStack(spacing: 8) {
            if let e = store.configError { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
            if store.hosts.isEmpty { NoMachines() }
            // Scrolls when it is taller than the screen.
            ScrollView { Cards(store: store, columns: columns, width: Self.column) }
                .scrollBounceBehavior(.basedOnSize).frame(maxHeight: tallest).fixedSize(horizontal: true, vertical: true)
            HStack {
                ReleaseNote(releases: store.releases)
                Spacer()
                Button { dismiss(); Windows.shared.panel() } label: { Image(systemName: "pin") }.help("Keep open as a window").accessibilityLabel("Keep open as a window")
                SettingsButton()
                Button("Quit") { NSApp.terminate(nil) }
            }.controlSize(.small).font(.system(size: 11))
        }
        .padding(10)
        .background(PanelWindowFinder())
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// The same cards in a window that can stay beside other programs. Its width decides the number of columns.
struct PinnedPanel: View {
    @ObservedObject var store: Store
    static func columns(_ width: Double, _ machines: Int) -> Int { min(max(1, machines), max(1, Int((width - 12) / (Panel.column + 8)))) }
    var body: some View {
        VStack(spacing: 8) {
            if let e = store.configError { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
            if store.hosts.isEmpty { NoMachines().frame(maxHeight: .infinity) } else {
                GeometryReader { g in
                    ScrollView { Cards(store: store, columns: Self.columns(g.size.width + 20, store.hosts.count)) }.scrollBounceBehavior(.basedOnSize)
                }
            }
            ReleaseNote(releases: store.releases).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Toggle("Stay in front of other windows", isOn: $store.pinInFront)
                Spacer()
                SettingsButton()
            }.controlSize(.small).font(.system(size: 11))
        }
        .padding(10)
        .frame(minWidth: Panel.column + 20, maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        // Opened twice, for example at login and by hand: keep the first one.
        if !Store.testing, let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
            // Only the later one quits, so two that start together do not both give way.
            $0 != .current && $0.bundleURL == Bundle.main.bundleURL && $0.processIdentifier < getpid()
        }) { NSApp.terminate(nil); return }
        Store.shared.begin()
        if !Store.testing { Windows.shared.reopenPanel() }
        // `OutpostMonitor --test-alert`: show an alert after a moment, as the Test button does.
        if CommandLine.arguments.contains("--test-alert") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Store.shared.alerts.sendTest() }
        }
        // `OutpostMonitor --snapshot <folder> [seconds]`: save the panel and icon as images, then quit.
        // With `--demo` they show made-up machines, for the README.
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--snapshot"), i + 1 < a.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + (i + 2 < a.count ? Double(a[i + 2]) ?? 10 : 10)) { snapshot(to: a[i + 1]); NSApp.terminate(nil) }
        }
    }
}

@MainActor func snapshot(to dir: String) {
    // Drawn in a window that is never shown, because ImageRenderer leaves out pickers and text fields.
    func save(_ v: some View, _ name: String, dark: Bool = false, scale: Double = 2) {
        let view = NSHostingView(rootView: v.environment(\.controlActiveState, .key)), size = view.fittingSize
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date() + 0.2)
        guard let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        r.size = size
        view.cacheDisplay(in: view.bounds, to: r)
        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
    let s = Store.shared
    save(Panel(store: s).background(Color(nsColor: .windowBackgroundColor)), "panel.png")
    save(Panel(store: s).background(Color(nsColor: .windowBackgroundColor)), "panel-dark.png", dark: true)
    save(VStack(spacing: 0) {
        Image(nsImage: menuBarIcon(s.hosts, s.options, limit: s.alerts.limit, dark: false, first: s.firstShown, trouble: s.trouble)).foregroundStyle(.black).padding(6).background(.white)
        Image(nsImage: menuBarIcon(s.hosts, s.options, limit: s.alerts.limit, dark: true, first: s.firstShown, trouble: s.trouble)).foregroundStyle(.white).padding(6).background(.black)
    }, "icon.png", scale: 4)
    let b = Banner()
    b.items = [.init(title: "Desktop and NAS are back online", body: ""), .init(title: "Desktop and NAS are offline", body: "No answer for over a minute.")]
    save(BannerView(banner: b).padding(20), "banner.png")
    s.alerts.blocked = !CommandLine.arguments.contains("--demo")
    for t in Store.Table.allCases {
        s.table = t
        save(SettingsView(store: s, alerts: s.alerts).background(Color(nsColor: .windowBackgroundColor)), "settings-\(t).png")
    }
    // Expanded cards, without changing the saved choice.
    s.expanded = Set(s.hosts.prefix(1).map(\.config.name))
    if s.options.click == .expand { save(Panel(store: s).background(Color(nsColor: .windowBackgroundColor)), "panel-expanded.png") }
    save(PinnedPanel(store: s).frame(width: 400, height: 640).background(Color(nsColor: .windowBackgroundColor)), "pinned.png")
    save(PinnedPanel(store: s).frame(width: 1240, height: 420).background(Color(nsColor: .windowBackgroundColor)), "pinned-wide.png")
    for k in NewMachine.Kind.allCases {
        let m = AddModel(s)
        m.new.kind = k; m.new.name = "Render box"
        if k == .ssh { m.new.address = "render.example.com"; m.result = .key(ServerKey(line: "", fingerprint: "SHA256:" + String(repeating: "x7Kq", count: 10) + "abc", file: "")) }
        save(AddMachineView(model: m).background(Color(nsColor: .windowBackgroundColor)), "add-\(k).png")
    }
    for h in s.hosts {
        for t in MachineModel.Tab.allCases {
            let m = MachineModel(h.config.name, t)
            let limit = Date() + 20
            while !m.loaded, Date() < limit { RunLoop.main.run(until: Date() + 0.05) }
            save(MachineDetail(host: h, store: s, model: m).frame(width: 640, height: 560).background(Color(nsColor: .windowBackgroundColor)), "machine-\(h.config.name)-\(t.rawValue).png")
            guard t == .history else { continue }
            // Last night, from 10 PM to 8 AM.
            let now = Date().timeIntervalSince1970, eight = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 8 * 3600
            m.period.choose(.custom, now); m.loaded = false
            m.period.end(at: eight < now ? eight : eight - 86400, now); m.period.start(at: m.period.end! - 10 * 3600, now)
            while !m.loaded, Date() < limit { RunLoop.main.run(until: Date() + 0.05) }
            save(MachineDetail(host: h, store: s, model: m).frame(width: 640, height: 560).background(Color(nsColor: .windowBackgroundColor)), "machine-\(h.config.name)-Night.png")
        }
    }
    for h in s.hosts {
        let x = h.sample
        print(h.config.name, h.status, "cpu", percent(x?.cpu), "avg of last 5", percent(h.cpuHistory.isEmpty ? nil : h.cpuHistory.suffix(5).reduce(0, +) / Double(min(5, h.cpuHistory.count))),
              "readings", h.cpuHistory.count, "mem", percent(x?.memFraction), "rx", x?.rx ?? -1, "io", x?.volumeIO.map { "\($0.name) r=\(bytes($0.read ?? -1)) w=\(bytes($0.write ?? -1)) busy=\(percent($0.busy))" } ?? [], "disks", x?.disks.map { "\($0.mount)=\(percent($0.fraction))" } ?? [],
              "drives", x?.drives.map { "\($0.name) \($0.trouble ?? "ok") \($0.temp ?? -1) bad=\($0.badSectors ?? -1) life=\($0.life ?? -1)" } ?? [], "upkeep", x?.upkeep?.notes ?? [], "containers with use", x?.containers.filter { $0.cpu != nil }.count ?? 0)
    }
}

struct IconLabel: View {
    @ObservedObject var icon: MenuBarImage
    var body: some View { Image(nsImage: icon.image).accessibilityLabel("Outpost Monitor") }
}

@main struct OutpostApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        MenuBarExtra { Panel(store: .shared) } label: { IconLabel(icon: Store.shared.icon) }
            .menuBarExtraStyle(.window)
    }
}
