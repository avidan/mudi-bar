import Charts
import SwiftUI

enum Tab: String, CaseIterable { case overview = "Overview", cellular = "Cellular", devices = "Devices", sms = "SMS", settings = "Settings" }

struct PopoverView: View {
    nonisolated(unsafe) static var scrollHeight: CGFloat = 470
    @Environment(RouterStore.self) private var store
    @State private var tab: Tab
    init(initialTab: Tab = .overview) { _tab = State(initialValue: initialTab) }

    var body: some View {
        VStack(spacing: 0) {
            Header()
                .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            Divider()
            ScrollView {
                Group {
                    switch tab {
                    case .overview: OverviewTab()
                    case .devices: DevicesTab()
                    case .cellular: CellularTab()
                    case .sms: SMSTab()
                    case .settings: SettingsTab()
                    }
                }
                .padding(14)
            }
            .frame(height: PopoverView.scrollHeight)
            Divider()
            if let m = store.actionMessage {
                HStack {
                    Image(systemName: m.hasPrefix("Failed") || m.contains("failed") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(m.hasPrefix("Failed") || m.contains("failed") ? .orange : .green)
                    Text(m).font(.caption).lineLimit(2)
                    Spacer()
                    Button { store.actionMessage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.quaternary.opacity(0.5))
                .task(id: m) { try? await Task.sleep(for: .seconds(6)); if store.actionMessage == m { store.actionMessage = nil } }
            }
            Footer().padding(.horizontal, 10).padding(.vertical, 8)
        }
        .frame(width: 400)
        .onAppear { if !store.hasPassword { tab = .settings } }
    }
}

// MARK: - Header

struct Header: View {
    @Environment(RouterStore.self) private var store

    var body: some View {
        let s = store.snap
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(.tint.opacity(0.15))
                Image(systemName: "antenna.radiowaves.left.and.right").font(.title3).foregroundStyle(.tint)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.model.map { $0.contains("E5800") ? "Mudi 7" : $0.replacingOccurrences(of: "GL.iNet ", with: "") } ?? "Mudi 7").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let b = s.battery { BatteryBadge(level: b, charging: s.charging == true) }
        }
    }

    private var statusColor: Color {
        if !store.reachable { return .red }
        if store.error != nil { return .orange }
        return store.snap.online ? .green : .orange
    }

    private var statusText: String {
        if let e = store.error { return e }
        let s = store.snap
        var parts: [String] = []
        if let up = s.activeUplink { parts.append("Online via \(UplinkName.pretty(up))") } else { parts.append("No internet") }
        if let u = s.uptime { parts.append("up \(Fmt.duration(u))") }
        return parts.joined(separator: " · ")
    }
}

struct BatteryBadge: View {
    let level: Int
    let charging: Bool
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: charging ? "battery.100percent.bolt" : symbol)
                .symbolRenderingMode(.palette)
                .foregroundStyle(color, .secondary)
            Text("\(level)%").font(.callout.monospacedDigit().weight(.medium))
        }
    }
    private var symbol: String {
        switch level { case 88...: "battery.100percent"; case 63...: "battery.75percent"; case 38...: "battery.50percent"; case 13...: "battery.25percent"; default: "battery.0percent" }
    }
    private var color: Color { charging ? .green : level <= 20 ? .red : level <= 40 ? .orange : .primary }
}

enum UplinkName {
    static func pretty(_ n: String) -> String {
        switch n.lowercased() {
        case "wan": "Ethernet"
        case "wwan": "Wi-Fi repeater"
        case "tethering": "USB tethering"
        case let x where x.contains("modem"): "Cellular"
        default: n
        }
    }
}

// MARK: - Overview

struct OverviewTab: View {
    @Environment(RouterStore.self) private var store

    var body: some View {
        let s = store.snap
        VStack(spacing: 12) {
            CellularCard(s: s)
            ThroughputCard(history: store.history, s: s)
            if s.battery != nil || s.batteryTemp != nil { PowerCard(s: s) }
            WifiServicesCard()
            NetworkCard(s: s)
            SystemCard(s: s)
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Row: View {
    let k: String
    let v: String?
    var color: Color = .primary
    var mono = false
    var body: some View {
        HStack {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v ?? "—").foregroundStyle(v == nil ? .secondary : color)
                .font(mono ? .callout.monospacedDigit() : .callout)
                .textSelection(.enabled)
                .lineLimit(1)
        }
        .font(.callout)
    }
}

struct CellularCard: View {
    let s: Snapshot
    @State private var showIDs = false

    var body: some View {
        Card(title: "Cellular", icon: "cellularbars") {
            HStack(alignment: .center, spacing: 14) {
                SignalBars(bars: s.bars ?? 0)
                    .frame(width: 44, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.carrier ?? "No carrier").font(.title3.weight(.semibold))
                    HStack(spacing: 6) {
                        if let t = s.netType { Pill(t, .blue) }
                        if let b = s.band { Pill(b, .purple) }
                        if s.caCount > 1 { Pill("\(s.caCount)CA", .teal) }
                        if let bw = s.bandwidth { Pill(bw, .gray) }
                        if let c = s.cellConnected, !c { Pill("Down", .red) }
                    }
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Metric("RSRP", s.rsrp, "dBm", quality: s.rsrp.map { $0 >= -80 ? 3 : $0 >= -90 ? 2 : $0 >= -100 ? 1 : 0 })
                Metric("RSRQ", s.rsrq, "dB", quality: s.rsrq.map { $0 >= -10 ? 3 : $0 >= -15 ? 2 : $0 >= -20 ? 1 : 0 })
                Metric("SINR", s.sinr, "dB", quality: s.sinr.map { $0 >= 20 ? 3 : $0 >= 13 ? 2 : $0 >= 0 ? 1 : 0 })
                Metric("RSSI", s.rssi, "dBm", quality: s.rssi.map { $0 >= -65 ? 3 : $0 >= -75 ? 2 : $0 >= -85 ? 1 : 0 })
            }
            if s.sims.count > 1 { SimList(s: s) }
            DisclosureGroup(isExpanded: $showIDs) {
                VStack(spacing: 4) {
                    Row(k: "SIM", v: [s.activeSlot.map { "Slot \($0)" }, s.simState].compactMap { $0 }.joined(separator: " · "))
                    Row(k: "APN", v: s.apn)
                    Row(k: "WAN IP", v: s.cellIP, mono: true)
                    Row(k: "Cell ID", v: s.cellID, mono: true)
                    Row(k: "PCI / TAC", v: [s.pci, s.tac].compactMap { $0 }.joined(separator: " / "), mono: true)
                    Row(k: "Modem", v: s.modemModel)
                    Row(k: "Modem temp", v: s.modemTemp.map { String(format: "%.0f °C", $0) })
                    Row(k: "ICCID", v: Fmt.mask(s.iccid), mono: true)
                    Row(k: "IMEI", v: Fmt.mask(s.imei), mono: true)
                }
                .padding(.top, 4)
            } label: {
                Text("SIM & modem details").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct SimList: View {
    let s: Snapshot
    @Environment(RouterStore.self) private var store
    @State private var confirm: SimSlot?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(s.sims) { sim in
                HStack(spacing: 8) {
                    Image(systemName: sim.esim ? "simcard.2" : "simcard").foregroundStyle(sim.active ? Color.accentColor : .secondary)
                    Text("SIM \(sim.slot)").foregroundStyle(.secondary)
                    Text(sim.carrier).lineLimit(1)
                    if sim.active { Pill("Active", .green) }
                    else if store.switchingTo == sim.slot { ProgressView().controlSize(.mini) }
                    Spacer()
                    if let t = sim.tech { Text(t).font(.caption).foregroundStyle(.secondary) }
                    SignalBars(bars: sim.strength ?? 0).frame(width: 18, height: 12)
                    if !sim.active {
                        Button("Switch") { confirm = sim }
                            .controlSize(.small)
                            .disabled(store.switchingTo != nil || store.switchCooldownLeft > 0)
                            .help(store.switchCooldownLeft > 0 ? "Wait \(store.switchCooldownLeft)s between switches" : "Move data to SIM \(sim.slot)")
                    }
                }
                .font(.callout)
            }
            if let m = store.switchMessage {
                Text(m).font(.caption).foregroundStyle(m.hasPrefix("Switch failed") || m.contains("hasn't") ? .red : .secondary)
            }
        }
        .confirmationDialog("Switch data to SIM \(confirm?.slot ?? 0)\(confirm.map { " (\($0.carrier))" } ?? "")?",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            presenting: confirm) { sim in
            Button("Switch to SIM \(sim.slot)") { Task { await store.switchSim(to: sim.slot) } }
        } message: { _ in
            Text("Internet on the Mudi drops for about 30 seconds while the modem re-registers. Everyone connected is affected."
                 + (s.autoFailover == true ? " Auto-failover stays on, with this SIM set as preferred." : ""))
        }
    }
}

struct Pill: View {
    let text: String
    let color: Color
    init(_ t: String, _ c: Color) { text = t; color = c }
    var body: some View {
        Text(text).font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

struct SignalBars: View {
    let bars: Int
    var body: some View {
        GeometryReader { g in
            HStack(alignment: .bottom, spacing: max(1, g.size.width / 14)) {
                ForEach(0..<4) { i in
                    RoundedRectangle(cornerRadius: max(1, g.size.width / 22))
                        .fill(i < bars ? color : Color.secondary.opacity(0.25))
                        .frame(height: CGFloat(i + 1) / 4 * g.size.height)
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .bottom)
        }
    }
    private var color: Color { bars >= 3 ? .green : bars == 2 ? .yellow : .orange }
}

struct Metric: View {
    let name: String
    let value: Double?
    let unit: String
    let quality: Int?
    init(_ n: String, _ v: Double?, _ u: String, quality: Int?) { name = n; value = v; unit = u; self.quality = quality }
    var body: some View {
        VStack(spacing: 2) {
            Text(name).font(.caption2).foregroundStyle(.secondary)
            Text(value.map { String(format: "%.0f", $0) } ?? "—").font(.system(.body, design: .rounded).weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
            Text(unit).font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
    }
    private var color: Color {
        switch quality { case 3: .green; case 2: .yellow; case 1: .orange; case 0: .red; default: .secondary }
    }
}

struct ThroughputCard: View {
    let history: [Sample]
    let s: Snapshot
    var body: some View {
        Card(title: "Throughput", icon: "arrow.up.arrow.down") {
            HStack {
                Label(Fmt.rate(s.downRate), systemImage: "arrow.down").foregroundStyle(.blue)
                Spacer()
                Label(Fmt.rate(s.upRate), systemImage: "arrow.up").foregroundStyle(.green)
            }
            .font(.callout.monospacedDigit().weight(.medium))
            Chart {
                ForEach(history) { p in
                    AreaMark(x: .value("t", p.t), y: .value("Down", p.down * 8 / 1_000_000), series: .value("s", "Down"))
                        .foregroundStyle(.blue.opacity(0.25)).interpolationMethod(.monotone)
                    LineMark(x: .value("t", p.t), y: .value("Down", p.down * 8 / 1_000_000), series: .value("s", "Down"))
                        .foregroundStyle(.blue).interpolationMethod(.monotone)
                    LineMark(x: .value("t", p.t), y: .value("Up", p.up * 8 / 1_000_000), series: .value("s", "Up"))
                        .foregroundStyle(.green).interpolationMethod(.monotone)
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                AxisGridLine(); AxisValueLabel { if let d = v.as(Double.self) { Text("\(d, specifier: "%.0f")M").font(.caption2) } }
            } }
            .frame(height: 70)
        }
    }
}

struct PowerCard: View {
    let s: Snapshot
    @Environment(RouterStore.self) private var store
    var body: some View {
        Card(title: "Battery", icon: "battery.75percent") {
            if let b = s.battery {
                Gauge(value: Double(b), in: 0...100) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .tint(b <= 20 ? .red : b <= 40 ? .orange : .green)
            }
            Row(k: "Level", v: s.battery.map { "\($0)%" })
            Row(k: "State", v: s.charging.map { $0 ? "Charging" : "On battery" })
            if let est = store.battery.minutesRemaining {
                Row(k: est.charging ? "Full in" : "Time left", v: Fmt.duration(est.minutes * 60))
            } else if s.charging != nil {
                Row(k: s.charging == true ? "Full in" : "Time left", v: "Estimating…")
            }
            if let t = s.batteryTemp { Row(k: "Temperature", v: String(format: "%.0f °C", t)) }
        }
    }
}

struct NetworkCard: View {
    let s: Snapshot
    var body: some View {
        Card(title: "Network", icon: "network") {
            if !s.uplinks.isEmpty {
                HStack(spacing: 6) {
                    ForEach(s.uplinks) { u in Pill(UplinkName.pretty(u.name), u.online ? .green : .gray) }
                }
            }
            let online = s.clients.filter(\.online)
            Row(k: "Clients", v: "\(online.count) online · \(online.filter(\.isWireless).count) wireless")
            ForEach(s.vpn.filter(\.1), id: \.0) { v in Row(k: v.0, v: "Connected", color: .green) }
        }
    }
}

struct SystemCard: View {
    let s: Snapshot
    var body: some View {
        Card(title: "System", icon: "cpu") {
            Row(k: "CPU temperature", v: s.cpuTemp.map { String(format: "%.0f °C", $0) },
                color: (s.cpuTemp ?? 0) > 80 ? .red : (s.cpuTemp ?? 0) > 65 ? .orange : .primary)
            Row(k: "Load (1/5/15m)", v: s.load.isEmpty ? nil : s.load.map { String(format: "%.2f", $0) }.joined(separator: " / "), mono: true)
            Row(k: "Memory used", v: s.memUsedPct.map { String(format: "%.0f%%", $0) })
            Row(k: "Firmware", v: s.firmware)
            Row(k: "Uptime", v: s.uptime.map(Fmt.duration))
        }
    }
}

// MARK: - Devices

struct DevicesTab: View {
    @Environment(RouterStore.self) private var store
    @State private var showOffline = false
    @State private var query = ""
    @State private var sortByTotal = false

    var body: some View {
        let all = store.snap.clients
        let filtered = all.filter { (showOffline || $0.online) && (query.isEmpty || "\($0.name) \($0.ip) \($0.mac)".localizedCaseInsensitiveContains(query)) }
        let list = sortByTotal ? filtered.sorted { $0.totalRx + $0.totalTx > $1.totalRx + $1.totalTx } : filtered
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search", text: $query).textFieldStyle(.roundedBorder)
                Toggle("Offline", isOn: $showOffline).toggleStyle(.checkbox).font(.caption)
                Picker("", selection: $sortByTotal) { Text("Live").tag(false); Text("Total").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 100).help("Sort by live speed or total data used")
            }
            if list.isEmpty {
                Text(all.isEmpty ? "No client data yet." : "No matching devices.").foregroundStyle(.secondary).padding(.top, 20)
                    .frame(maxWidth: .infinity)
            }
            ForEach(list) { c in ClientRow(c: c) }
        }
    }
}

struct ClientRow: View {
    let c: Client
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(c.online ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(c.name).lineLimit(1).font(.callout.weight(.medium))
                    Text("\(c.ip.isEmpty ? "—" : c.ip) · \(c.bandLabel)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if c.online {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("↓ " + Fmt.rate(c.rx)).foregroundStyle(.blue)
                        Text("↑ " + Fmt.rate(c.tx)).foregroundStyle(.green)
                    }
                    .font(.caption2.monospacedDigit())
                }
            }
            if open {
                VStack(spacing: 2) {
                    Row(k: "MAC", v: c.mac, mono: true)
                    if let v = c.vendor { Row(k: "Vendor", v: v) }
                    Row(k: "Total down", v: Fmt.bytes(c.totalRx))
                    Row(k: "Total up", v: Fmt.bytes(c.totalTx))
                    ClientActions(c: c).padding(.top, 4)
                }
                .padding(.leading, 28)
                .font(.caption)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(open ? 0.6 : 0.3), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy) { open.toggle() } }
        .opacity(c.online ? 1 : 0.6)
    }
    private var icon: String {
        let n = (c.name + " " + (c.vendor ?? "")).lowercased()
        if n.contains("iphone") || n.contains("phone") || n.contains("pixel") || n.contains("android") { return "iphone" }
        if n.contains("ipad") || n.contains("tab") { return "ipad" }
        if n.contains("mac") || n.contains("book") || n.contains("laptop") { return "laptopcomputer" }
        if n.contains("watch") { return "applewatch" }
        if n.contains("tv") || n.contains("roku") || n.contains("chromecast") { return "tv" }
        return c.isWireless ? "wifi" : "cable.connector"
    }
}

// MARK: - Settings

struct SettingsTab: View {
    @Environment(RouterStore.self) private var store
    @State private var password = ""

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 14) {
            Card(title: "Router", icon: "server.rack") {
                LabeledContent("Address") { TextField("192.168.8.1", text: $store.host).textFieldStyle(.roundedBorder).frame(width: 180) }
                LabeledContent("Username") { TextField("root", text: $store.username).textFieldStyle(.roundedBorder).frame(width: 180) }
                LabeledContent("Password") {
                    HStack {
                        SecureField(store.hasPassword ? "•••••••• (saved)" : "Admin password", text: $password)
                            .textFieldStyle(.roundedBorder).frame(width: 120)
                            .onSubmit(save)
                        Button("Save", action: save).disabled(password.isEmpty)
                    }
                }
                Text("Stored in your macOS Keychain. Same password as the Mudi's web admin. After \(GLClient.maxFailedLogins) wrong passwords MudiBar stops trying, well before the Mudi's lockout at 10. Saving the password again resumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Card(title: "Remote access", icon: "point.3.connected.trianglepath.dotted") {
                LabeledContent("Tailscale / ZeroTier") {
                    TextField("100.x.y.z (optional)", text: $store.remoteHost).textFieldStyle(.roundedBorder).frame(width: 180)
                }
                if let ts = store.tailscaleAddress, ts != store.remoteHost {
                    Button("Use the Mudi's Tailscale address (\(ts))") { store.remoteHost = ts }
                        .buttonStyle(.link).font(.caption)
                }
                Text("MudiBar talks to the Mudi at the address above, so this Mac normally has to be on its Wi-Fi or LAN. If the Mudi and this Mac are on the same tailnet or ZeroTier network, enter the Mudi's address there; MudiBar switches to it when the LAN address doesn't answer and switches back when it does.")
                    .font(.caption).foregroundStyle(.secondary)
                if store.onRemote, let h = store.connectedHost {
                    Label("Connected remotely via \(h)", systemImage: "network").font(.caption).foregroundStyle(.green)
                }
            }
            Card(title: "Menu bar", icon: "menubar.rectangle") {
                Toggle("Network type (5G / LTE)", isOn: $store.showTypeInBar)
                Toggle("Battery percentage", isOn: $store.showBatteryInBar)
                Toggle("Download speed", isOn: $store.showRateInBar)
                LabeledContent("Refresh every") {
                    Picker("", selection: $store.interval) {
                        Text("2 s").tag(2.0); Text("5 s").tag(5.0); Text("10 s").tag(10.0); Text("30 s").tag(30.0); Text("60 s").tag(60.0)
                    }.labelsHidden().frame(width: 90)
                }
                Toggle("Notify on low battery / lost internet", isOn: $store.notify)
                Toggle("Notify when a new device joins", isOn: $store.notifyNewDevices)
            }
            Card(title: "Mac", icon: "laptopcomputer") {
                let _ = store.loginItemTick
                Toggle("Open MudiBar at login", isOn: Binding(get: { store.launchAtLogin }, set: { store.launchAtLogin = $0 }))
                Toggle("⌥⌘M opens MudiBar from anywhere", isOn: $store.hotkeyEnabled)
            }
            Card(title: "Diagnostics", icon: "stethoscope") {
                let sup = store.supported.filter(\.value).keys.sorted()
                Text(sup.isEmpty ? "No API data yet." : "Supported calls: " + sup.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("Copy raw data") { store.copyDump() }
                    Button("Show dump file") { store.writeDump(); NSWorkspace.shared.activateFileViewerSelecting([store.dumpURL]) }
                }
                Text("Passwords and keys are redacted.").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func save() {
        guard !password.isEmpty else { return }
        store.setPassword(password)
        password = ""
    }
}

// MARK: - Footer

struct Footer: View {
    @Environment(RouterStore.self) private var store
    @State private var confirmReboot = false

    var body: some View {
        HStack(spacing: 4) {
            Button { Task { await store.refresh(full: true) } } label: {
                if store.loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .help("Refresh now")
            if let t = store.lastUpdate {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text("Updated \(Int(-t.timeIntervalSinceNow))s ago").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button { store.openAdmin() } label: { Image(systemName: "safari") }.help("Open Mudi admin page")
            Button { confirmReboot = true } label: { Image(systemName: "arrow.counterclockwise.circle") }.help("Reboot Mudi")
                .disabled(!store.reachable || !store.hasPassword)
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Quit MudiBar")
        }
        .buttonStyle(.borderless)
        .confirmationDialog("Reboot the Mudi 7?", isPresented: $confirmReboot) {
            Button("Reboot", role: .destructive) { Task { await store.reboot() } }
        } message: {
            Text("Everyone connected will lose internet for about a minute.")
        }
    }
}
