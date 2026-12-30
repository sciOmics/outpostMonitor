// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ServiceManagement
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
    let label: String, value: Double?, detail: String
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
            Text(detail).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).frame(width: 112, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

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

struct HostCard: View {
    @ObservedObject var host: HostMonitor
    let options: MenuBarOptions
    private func shows(_ i: PanelItem) -> Bool { options.shows(i, host.config.name) }
    private var dot: Color {
        switch host.status { case .live: .green; case .connecting: .yellow; case .offline, .needsSetup: .gray; case .denied: .red }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(dot).frame(width: 7, height: 7)
                Text(host.config.name).font(.headline)
                Spacer()
                if host.status == .live, let s = host.sample {
                    Text("up \(duration(s.uptime))").foregroundStyle(.secondary)
                }
            }
            switch host.status {
            case .live: if let s = host.sample { stats(s) }
            case .connecting: Text("Connecting…").foregroundStyle(.secondary)
            case .offline(let m): problem("Offline, retrying", m)
            case .denied(let m):
                problem(m, nil)
                if host.config.snmp != nil { setupForm }
            case .needsSetup: setupForm
            }
        }
        .font(.system(size: 11))
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(0.05)))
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

    private var setupForm: some View {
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

    @ViewBuilder private func diskIO(_ s: Sample) -> some View {
        HStack {
            Text("Disk I/O"); Spacer()
            Text("peak \(bytes(host.ioHistory.max() ?? 0))/s").foregroundStyle(.secondary).monospacedDigit()
        }.padding(.top, 2)
        Sparkline(values: host.ioHistory, top: max(1_048_576, host.ioHistory.max() ?? 0), label: "Disk I/O")
        ForEach(s.volumeIO) { v in
            Meter(label: v.name, value: v.busy, detail: "R \(v.read.map(bytes) ?? "–")  W \(v.write.map(bytes) ?? "–")")
        }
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

    @ViewBuilder private func stats(_ s: Sample) -> some View {
        ForEach(s.warnings, id: \.self) { Text($0).foregroundStyle(.red).fontWeight(.medium) }
        if shows(.cpu) {
            Sparkline(values: host.cpuHistory)
            Meter(label: "CPU", value: s.cpu, detail: "\(s.cores) cores" + (s.temp.map { " · \(Int($0))°C" } ?? ""))
        }
        if shows(.memory) {
            Meter(label: "Memory", value: s.memFraction, detail: "\(bytes(s.memTotal - s.memAvail)) / \(bytes(s.memTotal))")
        }
        if shows(.gpu) {
            ForEach(Array(s.gpus.enumerated()), id: \.offset) { _, g in
                Meter(label: "GPU", value: g.util, detail: "\(Int(g.temp))°C", warns: false)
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

struct Panel: View {
    @ObservedObject var store: Store
    private var columns: Int { store.hosts.count > 3 ? 2 : 1 }
    var body: some View {
        VStack(spacing: 8) {
            if let e = store.configError { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
            // Two columns from four machines up, so the panel fits a laptop screen.
            HStack(alignment: .top, spacing: 8) {
                ForEach(0..<columns, id: \.self) { c in
                    VStack(spacing: 8) {
                        ForEach(Array(store.hosts.enumerated()).filter { $0.offset % columns == c }.map(\.element)) { HostCard(host: $0, options: store.options) }
                    }.frame(width: 380)
                }
            }
            if store.showOptions { OptionsView(store: store, alerts: store.alerts) }
            HStack {
                Toggle("Open at login", isOn: Binding(get: { store.opensAtLogin }, set: { store.setOpensAtLogin($0) }))
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Options") { store.showOptions.toggle() }
                Button("Edit machines") { NSWorkspace.shared.open([Store.configURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: .init()) }
                Button("Reload") { store.reload() }
                Button("Quit") { NSApp.terminate(nil) }
            }.controlSize(.small).font(.system(size: 11))
        }
        .padding(10)
        .fixedSize(horizontal: true, vertical: false)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        Store.shared.begin()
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
        Image(nsImage: menuBarIcon(s.hosts, s.options, dark: false)).foregroundStyle(.black).padding(6).background(.white)
        Image(nsImage: menuBarIcon(s.hosts, s.options, dark: true)).foregroundStyle(.white).padding(6).background(.black)
    }, "icon.png", scale: 4)
    let b = Banner()
    b.items = [.init(title: "Desktop and NAS are back online", body: ""), .init(title: "Desktop and NAS are offline", body: "No answer for over a minute.")]
    save(BannerView(banner: b).padding(20), "banner.png")
    s.alerts.blocked = !CommandLine.arguments.contains("--demo")
    s.showOptions = true
    for panel in [false, true] {
        s.optionsForPanel = panel
        save(OptionsView(store: s, alerts: s.alerts).frame(width: s.hosts.count > 3 ? 768 : 380).padding(10).background(Color(nsColor: .windowBackgroundColor)), panel ? "options-panel.png" : "options.png")
    }
    for h in s.hosts {
        let x = h.sample
        print(h.config.name, h.status, "cpu", percent(x?.cpu), "avg of last 5", percent(h.cpuHistory.isEmpty ? nil : h.cpuHistory.suffix(5).reduce(0, +) / Double(min(5, h.cpuHistory.count))),
              "readings", h.cpuHistory.count, "mem", percent(x?.memFraction), "rx", x?.rx ?? -1, "io", x?.volumeIO.map { "\($0.name) r=\(bytes($0.read ?? -1)) w=\(bytes($0.write ?? -1)) busy=\(percent($0.busy))" } ?? [], "disks", x?.disks.map { "\($0.mount)=\(percent($0.fraction))" } ?? [])
    }
}

@main struct OutpostApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @ObservedObject var store = Store.shared
    var body: some Scene {
        MenuBarExtra { Panel(store: store) } label: { Image(nsImage: store.icon).accessibilityLabel("Outpost Monitor") }
            .menuBarExtraStyle(.window)
    }
}
