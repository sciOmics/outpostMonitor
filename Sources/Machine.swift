// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Charts
import SwiftUI

/// What is chosen in a machine's window, and the history it shows.
final class MachineModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable { case programs = "Programs", containers = "Containers", health = "Health", history = "History", events = "Events"; var id: String { rawValue } }
    enum Order: String, CaseIterable, Identifiable { case cpu = "CPU", memory = "Memory", gpu = "GPU memory"; var id: String { rawValue } }
    enum ContainerOrder: String, CaseIterable, Identifiable { case state = "Status", cpu = "CPU", memory = "Memory"; var id: String { rawValue } }
    let name: String
    @Published var tab: Tab?
    @Published var containerOrder = ContainerOrder.state
    @Published var order = Order.cpu
    @Published var period = Period() { didSet { if period != oldValue { load() } } }
    @Published var hover: Date?
    @Published var charts: [(Metric, [Point])] = []
    @Published var range = Date.distantPast...Date()
    @Published var bucket = 300.0
    /// The first day with readings.
    @Published var oldest: Double?
    @Published var events: [LogEvent] = []
    @Published var loaded = false
    private var timer: Timer?, asked = 0

    /// Of the open windows, so that a button can change the tab of one.
    static let open = NSMapTable<NSString, MachineModel>.strongToWeakObjects()

    init(_ name: String, _ tab: Tab? = nil) {
        self.name = name; self.tab = tab
        Self.open.setObject(self, forKey: name as NSString)
        load()
        timer = .scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.load() }
    }
    deinit { timer?.invalidate() }
    /// Its window is closed. The system may keep the view, and with it this, for longer.
    func stop() {
        timer?.invalidate(); asked += 1; charts = []; events = []
        if Self.open.object(forKey: name as NSString) === self { Self.open.removeObject(forKey: name as NSString) }
    }

    func load() {
        guard let h = Store.shared.history else { loaded = true; return }
        asked += 1
        let ask = asked, name = name, bucket = period.bucket, range = period.range(Date().timeIntervalSince1970)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = h.readings(name, from: range.lowerBound, to: range.upperBound), oldest = h.oldest(name)
            let charts = Metric.shown.map { ($0, HistoryStore.points(r, $0, bucket: bucket)) }.filter { !$0.1.isEmpty }
            let events = Array(h.events(name).reversed().prefix(500))
            RunLoop.main.perform(inModes: [.common]) {
                guard let self, self.asked == ask else { return }
                self.charts = charts; self.events = events; self.bucket = bucket; self.oldest = oldest; self.loaded = true
                self.range = Date(timeIntervalSince1970: range.lowerBound)...Date(timeIntervalSince1970: range.upperBound)
            }
        }
    }

    func export() {
        guard let h = Store.shared.history else { return }
        let p = NSSavePanel(), range = period.range(Date().timeIntervalSince1970)
        let days = [range.lowerBound, range.upperBound].map { Date(timeIntervalSince1970: $0).formatted(.iso8601.year().month().day().dateSeparator(.dash)) }
        p.nameFieldStringValue = "\(name) \(days[0] == days[1] ? days[0] : "\(days[0]) to \(days[1])").csv"
        p.allowedContentTypes = [.commaSeparatedText]
        guard p.runModal() == .OK, let url = p.url else { return }
        do { try Data(h.export(name, from: range.lowerBound, to: range.upperBound).utf8).write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }
}

struct MachineView: View {
    @ObservedObject var store: Store
    @StateObject private var model: MachineModel
    init(store: Store, name: String, tab: MachineModel.Tab? = nil) { self.store = store; _model = StateObject(wrappedValue: MachineModel(name, tab)) }
    var body: some View {
        if let h = store.hosts.first(where: { $0.config.name == model.name }) { MachineDetail(host: h, store: store, model: model) } else {
            Text("\(model.name) is no longer in the machine list.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct MachineDetail: View {
    @ObservedObject var host: HostMonitor
    @ObservedObject var store: Store
    @ObservedObject var model: MachineModel

    private var tabs: [MachineModel.Tab] {
        MachineModel.Tab.allCases.filter {
            switch $0 {
            case .programs: host.sample.map { !$0.programs.isEmpty } ?? (host.config.ssh != nil)
            case .containers: !(host.sample?.containers.isEmpty ?? true)
            case .health: host.sample.map { $0.upkeep != nil || !$0.drives.isEmpty || !$0.arrays.isEmpty } ?? false
            default: true
            }
        }
    }
    private var tab: MachineModel.Tab { model.tab.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(host.color).frame(width: 8, height: 8)
                summary.foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if host.config.ssh != nil { Button("Open terminal") { Windows.shared.terminal(host.config) } }
            }
            let name = host.config.name, dismissed = store.dismissed[name] ?? []
            MessageList(messages: host.messages(dismissed)) { store.dismissed[name, default: []].formUnion($0) }
            if !dismissed.isEmpty { Button("Show dismissed messages again") { store.dismissed[name] = nil }.buttonStyle(.link).font(.system(size: 11)) }
            Picker("Show", selection: Binding(get: { tab }, set: { model.tab = $0 })) { ForEach(tabs) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab {
            case .programs: programs
            case .containers: containers
            case .health: health
            case .history: history
            case .events: events
            }
        }
        .font(.system(size: 12)).padding(16)
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity, alignment: .topLeading)
    }

    private var summary: Text {
        switch host.status {
        case .live:
            guard let s = host.sample else { return Text("Connected") }
            let start = ["\(s.cores) cores", "CPU \(percent(s.cpu))", "memory \(bytes(s.memTotal - s.memAvail)) of \(bytes(s.memTotal))"]
                .joined(separator: " · "), up = "up \(duration(s.uptime))"
            return s.temp.map { Text("\(start) · \(store.alerts.text(.cpuTemp, $0, host.config.name)) · \(up)") } ?? Text("\(start) · \(up)")
        case .connecting: return Text("Connecting…")
        case .offline(let m): return Text("Offline: \(m)")
        case .denied(let m): return Text(m)
        case .needsSetup: return Text("Needs its SNMP login")
        }
    }

    // MARK: Programs

    private var programs: some View {
        let s = host.sample, hasGPU = !(s?.gpuPrograms.isEmpty ?? true), order = model.order == .gpu && !hasGPU ? .cpu : model.order
        let list = order == .gpu ? (s?.gpuPrograms ?? []).sorted { $0.memory > $1.memory }
            : (s?.programs ?? []).filter { order == .cpu ? ($0.cpu ?? 0) >= 0.0005 : $0.memory > 0 }.sorted { order == .cpu ? ($0.cpu ?? 0) > ($1.cpu ?? 0) : $0.memory > $1.memory }
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Sort by", selection: Binding(get: { order }, set: { model.order = $0 })) {
                ForEach(MachineModel.Order.allCases.filter { $0 != .gpu || hasGPU }) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).fixedSize()
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                    GridRow {
                        Text("Program").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Running").gridColumnAlignment(.trailing)
                        if order != .gpu { Text("CPU").gridColumnAlignment(.trailing) }
                        Text(order == .gpu ? "GPU memory" : "Memory").gridColumnAlignment(.trailing)
                    }.foregroundStyle(.secondary)
                    ForEach(list.prefix(20)) { p in
                        GridRow {
                            Text(p.name).lineLimit(1).truncationMode(.middle)
                            Text("\(p.count)").foregroundStyle(.secondary)
                            if order != .gpu { Text(String(format: "%.1f%%", (p.cpu ?? 0) * 100)).fontWeight(order == .cpu ? .medium : .regular) }
                            Text(bytes(p.memory)).fontWeight(order == .cpu ? .regular : .medium)
                        }.monospacedDigit()
                    }
                }.padding(.trailing, 12)
            }
            Text("Programs with the same name are added up. CPU is the share of the whole machine. Updated every \(HostMonitor.listsEvery) seconds.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    // MARK: Containers

    private var containers: some View {
        func rank(_ c: Container) -> Int { c.trouble != nil ? 0 : c.state == "running" ? 1 : 2 }
        let order = model.containerOrder
        let list = (host.sample?.containers ?? []).sorted { a, b in
            switch order {
            case .state: (rank(a), a.name) < (rank(b), b.name)
            case .cpu: (a.cpu ?? -1, b.name) > (b.cpu ?? -1, a.name)
            case .memory: (a.memory ?? -1, b.name) > (b.memory ?? -1, a.name)
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Sort by", selection: $model.containerOrder) { ForEach(MachineModel.ContainerOrder.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).fixedSize()
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                    GridRow {
                        Text("Container").frame(maxWidth: .infinity, alignment: .leading)
                        Text("CPU").gridColumnAlignment(.trailing)
                        Text("Memory").gridColumnAlignment(.trailing)
                        Text("Status")
                    }.foregroundStyle(.secondary)
                    ForEach(list) { c in
                        GridRow {
                            HStack(spacing: 6) {
                                Circle().fill(rank(c) == 0 ? Color.red : rank(c) == 1 ? .green : .gray).frame(width: 7, height: 7)
                                Text(c.name).lineLimit(1).truncationMode(.middle)
                            }
                            Text(c.cpu.map { String(format: "%.1f%%", $0 * 100) } ?? "–").fontWeight(order == .cpu ? .medium : .regular)
                            Text(c.memory.map(bytes) ?? "–").fontWeight(order == .memory ? .medium : .regular)
                            Text(c.status).foregroundStyle(rank(c) == 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(1)
                        }.monospacedDigit().accessibilityElement(children: .combine)
                    }
                }.padding(.trailing, 12)
            }
            Text("CPU is the share of the whole machine. Updated every \(HostMonitor.listsEvery) seconds, status every 30.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    // MARK: Health

    private func block(_ title: String, @ViewBuilder _ content: () -> some View) -> some View { VStack(alignment: .leading, spacing: 5) { Text(title).fontWeight(.semibold); content() } }
    private func state(_ ok: Bool, _ s: String) -> some View {
        Label { Text(s).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(ok ? .green : .orange) }.labelStyle(Tight())
    }

    private var health: some View {
        let s = host.sample ?? Sample()
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let u = s.upkeep { upkeep(u) }
                if !s.drives.isEmpty { drives(s.drives) }
                if !s.arrays.isEmpty {
                    block("RAID") { ForEach(s.arrays, id: \.name) { a in state(!a.fault, "\(a.name): \(a.state ?? "healthy")") } }
                }
            }.padding(.trailing, 12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func upkeep(_ u: Upkeep) -> some View {
        if host.config.snmp != nil { block("DSM") { state(!u.system, u.system ? "An update is ready. Install it in DSM: Control Panel → Update & Restore." : "Up to date, or DSM has not checked.") } } else {
            block("Restart") { state(u.restart == nil, u.restart.map { "Needed" + ($0.isEmpty ? "" : ", for \($0.joined(separator: ", "))") } ?? "Not needed") }
            block("Updates") {
                if let n = u.updates { state(u.security == 0, n == 0 ? "None waiting" : "\(n) waiting, \(u.security) of them for security") } else { Text("This machine does not say. Only Ubuntu does.").foregroundStyle(.secondary) }
            }
            if let f = u.failed {
                block("Failed services and jobs") {
                    if f.isEmpty { state(true, "None") } else {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                            ForEach(f.sorted { ($0.since ?? 0) > ($1.since ?? 0) }) { x in
                                GridRow {
                                    state(false, x.name + (x.program.map { " (\($0))" } ?? "")).textSelection(.enabled)
                                    Text(x.since.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? "").foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                        }
                        Text("The machine keeps these until it restarts, or until you run systemctl reset-failed there. For your own jobs, add --user.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func drives(_ d: [Drive]) -> some View {
        block("Drives") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                GridRow {
                    Text("Drive").frame(maxWidth: .infinity, alignment: .leading); Text("Health"); Text("Temperature").gridColumnAlignment(.trailing); Text("Bad sectors").gridColumnAlignment(.trailing)
                    if d.contains(where: { $0.life != nil }) { Text("Life left").gridColumnAlignment(.trailing) }
                }.foregroundStyle(.secondary)
                ForEach(d) { x in
                    GridRow {
                        Text("\(x.name)  \(Text(x.model).foregroundStyle(.secondary))").lineLimit(1)
                        Text(x.trouble ?? "Healthy").foregroundStyle(x.trouble == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                        x.temp.map { store.alerts.text(.driveTemp, $0, host.config.name) } ?? Text("–")
                        Text(x.badSectors.map { "\($0)" } ?? "–").foregroundStyle((x.badSectors ?? 0) > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                        if d.contains(where: { $0.life != nil }) { Text(x.life.map { "\($0)%" } ?? "–") }
                    }.monospacedDigit().accessibilityElement(children: .combine)
                }
            }
        }
    }

    // MARK: History

    private func text(_ m: Metric, _ v: Double) -> String {
        switch m.unit { case .percent: "\(Int(v.rounded()))%"; case .celsius: "\(Int(v.rounded()))°C"; case .bytesPerSecond: "\(bytes(v))/s" }
    }

    /// Blue, orange where it is high and red where it is critical, by height. `strong` is for the last two.
    private func paint(_ m: Metric, _ top: Double, _ opacity: Double = 1, _ strong: Double = 1) -> LinearGradient {
        let blue = Color.accentColor.opacity(opacity), orange = Color(nsColor: ColorSlot.high.usual).opacity(strong), red = Color(nsColor: ColorSlot.critical.usual).opacity(strong)
        let at = m.levels { store.alerts.limit($0, host.config.name) }.map { [$0.high, $0.critical] } ?? [top, top], h = at.map { min(1, $0 / top) }
        return LinearGradient(stops: [.init(color: blue, location: 0), .init(color: blue, location: h[0]), .init(color: orange, location: h[0]),
                                      .init(color: orange, location: h[1]), .init(color: red, location: h[1]), .init(color: red, location: 1)], startPoint: .bottom, endPoint: .top)
    }

    private func chart(_ m: Metric, _ points: [Point]) -> some View {
        let at = model.hover.flatMap { h in points.min { abs($0.time.timeIntervalSince(h)) < abs($1.time.timeIntervalSince(h)) } }
            .flatMap { p in abs(p.time.timeIntervalSince(model.hover!)) <= model.bucket * 2 ? p : nil }
        let peak = points.map(\.peak).max() ?? 0, top = m.unit == .bytesPerSecond ? HistoryStore.roundTop(peak) : max(100, peak)
        let peaks = model.bucket > 60
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(m.title).fontWeight(.medium)
                Spacer()
                if model.hover != nil { Text(at.map { text(m, $0.mean) + (peaks ? ", peak \(text(m, $0.peak))" : "") } ?? "no reading").foregroundStyle(.secondary) }
                else { Text("average \(text(m, points.map(\.mean).reduce(0, +) / Double(points.count))), peak \(text(m, points.map(\.peak).max() ?? 0))").foregroundStyle(.secondary) }
            }.font(.system(size: 11)).monospacedDigit()
            Chart {
                ForEach(points) { p in
                    if peaks { AreaMark(x: .value("Time", p.time), yStart: .value("Average", p.mean), yEnd: .value("Peak", p.peak), series: .value("Part", p.part)).foregroundStyle(paint(m, top, 0.2, 0.45)).alignsMarkStylesWithPlotArea() }
                    LineMark(x: .value("Time", p.time), y: .value(m.title, p.mean), series: .value("Part", p.part)).foregroundStyle(paint(m, top)).alignsMarkStylesWithPlotArea().lineStyle(StrokeStyle(lineWidth: 1.5, lineJoin: .round))
                }
                if let at { RuleMark(x: .value("Time", at.time)).foregroundStyle(.secondary).lineStyle(StrokeStyle(lineWidth: 1)) }
            }
            .chartXScale(domain: model.range).chartYScale(domain: 0...top)
            .chartXSelection(value: $model.hover)
            .chartYAxis { AxisMarks(position: .leading, values: [0, top / 2, top]) { v in AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text(d == 0 && m.unit == .bytesPerSecond ? "0" : text(m, d).replacingOccurrences(of: "/s", with: "")) } } } }
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisGridLine(); AxisValueLabel(format: model.range.upperBound.timeIntervalSince(model.range.lowerBound) <= 86400 ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day()) } }
            .frame(height: 90)
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Period", selection: Binding(get: { model.period.choice }, set: { model.period.choose($0, Date().timeIntervalSince1970) })) { ForEach(Period.Choice.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                if let h = model.hover { Text(h.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                Spacer()
                Button("Export CSV…") { model.export() }.disabled(model.charts.isEmpty)
            }
            when
            if model.charts.isEmpty {
                Text(store.keepDays == 0 ? "History is switched off in Settings." : !model.loaded ? "Loading…" : model.oldest == nil ? "Nothing saved yet. Outpost saves a reading every minute while it is running." : "Nothing saved for this time. Outpost saves readings only while it is running.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 20, alignment: .top)], spacing: 16) { ForEach(model.charts, id: \.0) { chart($0.0, $0.1) } }.padding(.trailing, 12)
                }
                Text("Orange from 75% and red from 90%. Temperatures: orange near this machine’s alert limit, red at it.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    /// The time that is shown, with buttons to go back and forward.
    private var when: some View {
        let now = Date().timeIntervalSince1970, range = model.period.range(now), dates = Date(timeIntervalSince1970: range.lowerBound)..<Date(timeIntervalSince1970: range.upperBound)
        func date(_ title: String, _ d: Date, _ set: @escaping (Double) -> Void) -> some View {
            DatePicker(title, selection: Binding(get: { d }, set: { set($0.timeIntervalSince1970) }), in: ...Date(), displayedComponents: [.date, .hourAndMinute]).fixedSize()
        }
        return HStack(spacing: 6) {
            Button { model.period.earlier(Date().timeIntervalSince1970) } label: { Image(systemName: "chevron.left") }
                .help("Earlier").accessibilityLabel("Earlier").disabled(range.lowerBound <= model.oldest ?? .infinity)
            Button { model.period.later(Date().timeIntervalSince1970) } label: { Image(systemName: "chevron.right") }
                .help("Later").accessibilityLabel("Later").disabled(model.period.isLatest(now))
            if model.period.choice == .custom {
                date("From", dates.lowerBound) { model.period.start(at: $0, Date().timeIntervalSince1970) }
                date("to", dates.upperBound) { model.period.end(at: $0, Date().timeIntervalSince1970) }
            } else { Text(dates.formatted(.interval.month(.abbreviated).day().hour().minute())).monospacedDigit() }
            if !model.period.isLatest(now) { Button("Latest") { model.period.latest(Date().timeIntervalSince1970) } }
        }
    }

    // MARK: Events

    private var events: some View {
        Group {
            if model.events.isEmpty { Text("Nothing has happened yet. Outages, limits, and problems with drives, containers and services are listed here.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) } else {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                        ForEach(model.events) { e in
                            GridRow {
                                Text(Date(timeIntervalSince1970: e.time).formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary).monospacedDigit()
                                Text(e.text).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }
}
