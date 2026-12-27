import AppKit
import Foundation
import Observation
import UserNotifications

struct Client: Identifiable, Hashable {
    var id: String { mac }
    let mac: String
    let name: String
    let ip: String
    let iface: String
    let online: Bool
    let rx: Double   // bytes/s down to client
    let tx: Double   // bytes/s up from client
    let totalRx: Double
    let totalTx: Double
    let vendor: String?

    var isWireless: Bool { !iface.lowercased().contains("cable") && !iface.lowercased().contains("lan") }
    var bandLabel: String {
        let i = iface.lowercased()
        if i.contains("6g") { return "6 GHz" }
        if i.contains("5g") { return "5 GHz" }
        if i.contains("2.4") || i.contains("2g") { return "2.4 GHz" }
        if i.contains("cable") || i.contains("lan") { return "Wired" }
        return iface.isEmpty ? "—" : iface
    }
}

struct WiFiNet: Identifiable, Hashable {
    var id: String { name + band }
    let name: String
    let ssid: String
    let band: String
    let up: Bool
    let guest: Bool
    let channel: String?
}

struct Uplink: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let online: Bool
}

struct SimSlot: Identifiable, Hashable {
    var id: Int { slot }
    let slot: Int
    let carrier: String
    let strength: Int?
    let tech: String?
    let active: Bool
    let esim: Bool
}

/// GL.iNet radio-technology codes as reported by modem.get_cell_info / get_sim_status.
enum RAT {
    static func name(_ code: Int?) -> String? {
        // Mapping taken from GL's own admin UI (signalMode in gl-sdk4-ui-internet).
        switch code {
        case 2: "2G"
        case 3: "3G"
        case 4: "LTE"
        case 41: "LTE-A"
        case 5: "5G SA"
        case 51: "5G NSA"
        default: nil
        }
    }
    static func isNR(_ code: Int?) -> Bool { code == 5 || code == 51 }
}

struct Sample: Identifiable {
    let id = UUID()
    let t: Date
    let down: Double
    let up: Double
}

/// Everything the UI shows, derived from the raw RPC results.
struct Snapshot {
    var model: String?
    var firmware: String?
    var mac: String?
    var uptime: Double?
    var cpuTemp: Double?
    var load: [Double] = []
    var memUsedPct: Double?

    // Cellular
    var carrier: String?
    var netType: String?
    var band: String?
    var rsrp: Double?
    var rsrq: Double?
    var sinr: Double?
    var rssi: Double?
    var bars: Int?
    var simState: String?
    var iccid: String?
    var imei: String?
    var modemModel: String?
    var cellIP: String?
    var cellID: String?
    var modemTemp: Double?
    var cellConnected: Bool?
    var caCount = 0
    var bandwidth: String?
    var apn: String?
    var pci: String?
    var tac: String?
    var activeSlot: Int?
    var selectedSlot: Int?
    var autoFailover: Bool?
    var sims: [SimSlot] = []
    var extras = Extras()

    // Power
    var battery: Int?
    var charging: Bool?
    var batteryTemp: Double?

    var uplinks: [Uplink] = []
    var wifi: [WiFiNet] = []
    var clients: [Client] = []
    var vpn: [(String, Bool)] = []

    var activeUplink: String? { uplinks.first(where: \.online)?.name }
    var online: Bool { uplinks.contains(where: \.online) }
    var downRate: Double { clients.reduce(0) { $0 + $1.rx } }
    var upRate: Double { clients.reduce(0) { $0 + $1.tx } }
}

@MainActor
@Observable
final class RouterStore {
    // Settings (persisted)
    var host: String { didSet { UserDefaults.standard.set(host, forKey: "host"); reconfigure() } }
    var username: String { didSet { UserDefaults.standard.set(username, forKey: "username"); reconfigure() } }
    /// Second address for the Mudi (Tailscale / ZeroTier), used when the LAN address doesn't answer.
    var remoteHost: String { didSet { UserDefaults.standard.set(remoteHost, forKey: "remoteHost"); reconfigure() } }
    /// Address actually in use right now.
    var connectedHost: String?
    var onRemote: Bool { connectedHost != nil && connectedHost != host }
    var tailscaleAddress: String? { J.str(J.path(raw["tailscale.get_status"], "address_v4")).flatMap { $0.isEmpty ? nil : $0.components(separatedBy: "/").first } }
    var interval: Double { didSet { UserDefaults.standard.set(interval, forKey: "interval") } }
    var showBatteryInBar: Bool { didSet { UserDefaults.standard.set(showBatteryInBar, forKey: "showBattery") } }
    var showTypeInBar: Bool { didSet { UserDefaults.standard.set(showTypeInBar, forKey: "showType") } }
    var showRateInBar: Bool { didSet { UserDefaults.standard.set(showRateInBar, forKey: "showRate") } }
    var notify: Bool { didSet { UserDefaults.standard.set(notify, forKey: "notify") } }
    var hasPassword: Bool

    // State
    var snap = Snapshot()
    var raw: [String: Any] = [:]
    var supported: [String: Bool] = [:]
    var history: [Sample] = []
    var error: String?
    var lastUpdate: Date?
    var reachable = false
    var loading = false

    private let client: GLClient
    private var loop: Task<Void, Never>?
    private var lastNotifiedLowBattery = false
    private var lastOnline: Bool?
    private var dumpedOnce = false
    private var pendingFull = false
    var errors: [String: String] = [:]

    // Features
    @ObservationIgnored var signalLog: SignalLog?
    @ObservationIgnored var knownMACs: Set<String> = []
    @ObservationIgnored var seenSMS: Set<String> = []
    @ObservationIgnored var lastActiveSlot: Int?
    @ObservationIgnored var capAlerted: [String: Int] = [:]
    @ObservationIgnored var notifiedFull = false
    @ObservationIgnored var finderTask: Task<Void, Never>?
    @ObservationIgnored let tone = SignalTone()
    var battery = BatteryEstimator()
    var speedResults: [SpeedResult] = []
    var speedStatus: String?
    var actionMessage: String?
    var finderActive = false
    var finderToneOn = true
    var finderSamples: [(t: Date, rsrp: Double?, sinr: Double?)] = []
    var loginItemTick = 0
    var notifyNewDevices: Bool { didSet { UserDefaults.standard.set(notifyNewDevices, forKey: "notifyNewDevices") } }
    var hotkeyEnabled: Bool { didSet { UserDefaults.standard.set(hotkeyEnabled, forKey: "hotkey"); if hotkeyEnabled { HotKey.register() } } }

    var recentManualSwitch: Bool { lastSwitch.map { -$0.timeIntervalSinceNow < 180 } ?? false }
    var modemBusValue: String { modemBus }
    func clientCall(_ m: String, _ f: String, _ p: [String: Any], timeout: TimeInterval) async throws -> Any {
        try await client.call(m, f, p, timeout: timeout)
    }
    func pendingFullRefresh() { pendingFull = true }

    // SIM switching
    var switchingTo: Int?
    var switchMessage: String?
    private var lastSwitch: Date?
    static let switchCooldown: TimeInterval = 60
    var switchCooldownLeft: Int {
        guard let t = lastSwitch else { return 0 }
        return max(0, Int(Self.switchCooldown + t.timeIntervalSinceNow))
    }

    /// Bus id of the built-in modem ("cpu" on the Mudi 7); most modem calls take it as a parameter.
    private var modemBus: String {
        J.str(J.path(raw["system.get_info"], "hardware_feature.build_in_modem"))
            ?? J.str(J.find(raw["modem.get_sim_info"], ["bus"])) ?? "cpu"
    }

    /// Read calls polled every cycle. Unsupported ones are dropped after the first "method not found".
    static let probes: [(String, String)] = [
        ("system", "get_info"), ("system", "get_status"),
        ("modem", "get_status"), ("modem", "get_info"), ("modem", "get_sim_info"), ("modem", "get_sim_signal"),
        ("modem", "get_cells_info"), ("modem", "get_signal"), ("modem", "get_signal_info"), ("modem", "get_net_info"),
        ("modem", "get_network_info"), ("modem", "get_cell_info"), ("modem", "get_modem_info"), ("modem", "get_connect_status"),
        ("modem", "get_cellular_info"), ("modem", "get_sim_status"), ("modem", "get_data_usage"), ("modem", "get_traffic"),
        ("modem", "get_operator"), ("modem", "get_band"), ("modem", "get_current_sim"), ("cellular", "get_status"),
        ("modem", "get_slot_failover_config"), ("modem", "get_traffic_config"), ("modem", "get_sms_list"),
        ("modem", "get_sim_config"), ("modem", "get_signals"), ("modem", "get_slot_config"),
        ("adguardhome", "get_config"), ("tailscale", "get_config"), ("black_white_list", "get_config"),
        ("led", "get_config"), ("lpm", "get_status"), ("ui", "get_menu_list"), ("modem", "get_band_config"),
        ("clients", "get_list"), ("wifi", "get_config"),
        ("cable", "get_status"), ("repeater", "get_status"), ("tethering", "get_status"),
        ("vpn-client", "get_status"), ("wg-client", "get_status"), ("tailscale", "get_status"),
        ("mcu", "get_status"), ("mcu", "get_info"), ("battery", "get_status"), ("power", "get_status"),
        ("system", "get_battery"),
    ]
    /// Calls that rarely change — fetched every 10th cycle.
    static let slow: Set<String> = ["system.get_info", "modem.get_info", "modem.get_sim_info", "wifi.get_config", "modem.get_cellular_info", "ui.get_menu_list", "led.get_config", "black_white_list.get_config", "adguardhome.get_config", "tailscale.get_config", "modem.get_band_config", "modem.get_sim_config", "modem.get_traffic_config", "modem.get_sms_list", "lpm.get_status"]

    init(demo: Bool = false) {
        let d = UserDefaults.standard
        let h = d.string(forKey: "host") ?? "192.168.8.1"
        let u = d.string(forKey: "username") ?? "root"
        host = h
        username = u
        let r = d.string(forKey: "remoteHost") ?? ""
        remoteHost = r
        interval = d.object(forKey: "interval") as? Double ?? 5
        showBatteryInBar = d.object(forKey: "showBattery") as? Bool ?? true
        showTypeInBar = d.object(forKey: "showType") as? Bool ?? true
        showRateInBar = d.object(forKey: "showRate") as? Bool ?? false
        notify = d.object(forKey: "notify") as? Bool ?? true
        notifyNewDevices = d.object(forKey: "notifyNewDevices") as? Bool ?? true
        hotkeyEnabled = d.object(forKey: "hotkey") as? Bool ?? true
        let pw = Keychain.get("password") ?? ""
        hasPassword = !pw.isEmpty
        client = GLClient(host: h, remoteHost: r, username: u, password: pw)
        if demo { loadDemo() } else {
            start(); setupMacFeatures()
            // After sleep, check the session (alive) and poll right away instead of waiting out the interval.
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    await self.client.keepAlive()
                    await self.refresh(full: true)
                }
            }
        }
    }

    func setPassword(_ pw: String) {
        Keychain.set(pw, for: "password")
        hasPassword = !pw.isEmpty
        reconfigure()
    }

    private func reconfigure() {
        let pw = Keychain.get("password") ?? ""
        let h = host, u = username, r = remoteHost
        supported = [:]
        Task {
            await client.update(host: h, remoteHost: r, username: u, password: pw)
            await refresh(full: true)
        }
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            var n = 0
            while !Task.isCancelled {
                guard let self else { return }
                let full = n % 10 == 0 || self.pendingFull
                self.pendingFull = false
                await self.refresh(full: full)
                n += 1
                try? await Task.sleep(for: .seconds(max(2, self.interval)))
            }
        }
    }

    func refresh(full: Bool = true) async {
        guard !loading else { if full { pendingFull = true }; return }
        loading = true
        defer { loading = false }

        guard hasPassword else {
            reachable = await client.ping()
            error = reachable ? "Add your Mudi admin password in Settings."
                : "Mudi not reachable at \(host)\(remoteHost.isEmpty ? "" : " or \(remoteHost)"). Join its Wi-Fi or LAN\(remoteHost.isEmpty ? "" : ", or connect to your tailnet / ZeroTier network")."
            return
        }

        let todo = Self.probes.filter { m, f in
            let key = "\(m).\(f)"
            if supported[key] == false { return false }
            return full || raw[key] == nil || !Self.slow.contains(key)
        }

        // Log in once up front so the parallel calls share one session.
        do {
            _ = try await client.call("system", "get_status")
        } catch {
            if case GLError.unreachable = error {
                reachable = false
                self.error = "Mudi not reachable at \(host)\(remoteHost.isEmpty ? "" : " or \(remoteHost)"). MudiBar needs this Mac on the Mudi's Wi-Fi or LAN\(remoteHost.isEmpty ? ", or a Tailscale/ZeroTier address in Settings" : ", or on the same tailnet / ZeroTier network")."
            } else {
                reachable = true
                self.error = error.localizedDescription
            }
            connectedHost = nil
            writeStatus("error: \(error.localizedDescription)")
            checkOnline(false)
            return
        }
        reachable = true
        connectedHost = await client.activeHost
        if full { await client.keepAlive() }

        let results: [(String, Result<Any, Error>)] = await withTaskGroup(of: (String, Result<Any, Error>).self) { group in
            let bus = modemBus
            let slot = snap.activeSlot ?? 1
            for (m, f) in todo {
                var params: [String: Any] = (m == "modem" && f != "get_sim_info") ? ["bus": bus] : [:]
                if f == "get_band_config" { params["slot"] = slot }
                group.addTask { [client] in
                    do { return ("\(m).\(f)", .success(try await client.call(m, f, params))) }
                    catch { return ("\(m).\(f)", .failure(error)) }
                }
            }
            var out: [(String, Result<Any, Error>)] = []
            for await r in group { out.append(r) }
            return out
        }

        for (key, r) in results {
            switch r {
            case .success(let v):
                raw[key] = v
                supported[key] = true
                errors[key] = nil
            case .failure(let e):
                errors[key] = e.localizedDescription
                if case GLError.rpc(let code, let msg) = e,
                   code == -32601 || msg.localizedCaseInsensitiveContains("not found") || msg.localizedCaseInsensitiveContains("method") {
                    supported[key] = false
                    raw[key] = nil
                }
            }
        }

        error = nil
        lastUpdate = Date()
        snap = Self.parse(raw)
        if let target = switchingTo, snap.activeSlot == target, snap.cellConnected == true {
            switchingTo = nil
            switchMessage = "Now on SIM \(target)."
        }
        history.append(Sample(t: Date(), down: snap.downRate, up: snap.upRate))
        if history.count > 120 { history.removeFirst(history.count - 120) }
        checkOnline(snap.online)
        checkBattery()
        afterRefresh()
        if full || !dumpedOnce { writeDump(); dumpedOnce = true }
        await fetchUIViewsIfRequested()
        writeStatus("ok via=\(connectedHost ?? "?") \(await client.aliveLog ?? "alive: not run")")
    }

    // MARK: Parsing

    static func parse(_ raw: [String: Any]) -> Snapshot {
        var s = Snapshot()
        let info = raw["system.get_info"]
        let status = raw["system.get_status"]
        let sys = J.path(status, "system")

        s.model = J.str(J.path(info, "board_info.model")) ?? J.str(J.find(info, ["model"]))
        s.firmware = J.str(J.find(info, ["firmware_version", "version"]))
        s.mac = J.str(J.path(info, "mac"))
        s.uptime = J.dbl(J.path(sys, "uptime"))
        s.cpuTemp = J.dbl(J.path(sys, "cpu.temperature")) ?? J.dbl(J.find(sys, ["temperature", "cpu_temp"]))
        s.load = (J.path(sys, "load_average") as? [Any])?.compactMap(J.dbl) ?? []
        if let total = J.dbl(J.path(sys, "memory_total")), let free = J.dbl(J.path(sys, "memory_free")), total > 0 {
            let cache = J.dbl(J.path(sys, "memory_buff_cache")) ?? 0
            s.memUsedPct = max(0, min(100, (total - free - cache) / total * 100))
        }

        // Uplinks
        if let nets = J.path(status, "network") as? [[String: Any]] {
            s.uplinks = nets.compactMap { n in
                guard let name = J.str(n["interface"]), !name.hasSuffix("6") else { return nil }
                return Uplink(name: name, online: (J.bool(n["up"]) ?? true) && (J.bool(n["online"]) ?? false))
            }.sorted { $0.online && !$1.online }
        }

        // Wi-Fi
        let wifiCfg = raw["wifi.get_config"]
        if let list = J.path(status, "wifi") as? [[String: Any]] {
            s.wifi = list.map { w in
                WiFiNet(name: J.str(w["name"]) ?? "", ssid: J.str(w["ssid"]) ?? "—", band: J.str(w["band"]) ?? "",
                        up: J.bool(w["up"]) ?? false, guest: J.bool(w["guest"]) ?? false, channel: J.str(w["channel"]))
            }
        } else if let res = J.findContainer(wifiCfg, ["res"]) as? [[String: Any]] {
            for dev in res {
                let band = J.str(dev["band"]) ?? ""
                for i in (dev["ifaces"] as? [[String: Any]]) ?? [] {
                    s.wifi.append(WiFiNet(name: J.str(i["name"]) ?? "", ssid: J.str(i["ssid"]) ?? "—", band: band,
                                          up: J.bool(i["enabled"]) ?? false, guest: J.bool(i["guest"]) ?? false,
                                          channel: J.str(dev["channel"])))
                }
            }
        }

        // Cellular. Firmware 4.10 (Mudi 7) splits this across get_cell_info, get_network_info,
        // get_sim_status and get_cellular_info; older firmware used get_status/get_info, kept as fallback.
        let valid: (Any?) -> Double? = { v in J.dbl(v).flatMap { $0 <= -32000 ? nil : $0 } }
        let cell = raw["modem.get_cell_info"] as? [String: Any]
        let net = (J.path(raw["modem.get_network_info"], "networks") as? [[String: Any]])?.first
        let simStatus = (J.path(raw["modem.get_sim_status"], "sims") as? [[String: Any]]) ?? []
        let modemHW = (J.path(raw["modem.get_cellular_info"], "modems") as? [[String: Any]])?.first

        s.activeSlot = J.int(net?["slot"]) ?? J.int(cell?["slot"])
        s.selectedSlot = J.int(J.path(raw["modem.get_slot_failover_config"], "current_sim")) ?? s.activeSlot
        s.autoFailover = J.bool(J.path(raw["modem.get_slot_failover_config"], "enable_switch"))
        let activeSim = simStatus.first { J.int($0["slot"]) == s.activeSlot }
        let signals = (cell?["signal"] as? [[String: Any]] ?? []).sorted { (J.int($0["ca"]) ?? 0) < (J.int($1["ca"]) ?? 0) }
        let primary = signals.first
        let ratCode = J.int(cell?["network_type"]) ?? J.int(primary?["network_type"]) ?? J.int(activeSim?["technology"])

        s.carrier = J.str(net?["carrier"]) ?? J.str(activeSim?["carrier"])
        s.netType = RAT.name(ratCode)
        if !signals.isEmpty {
            var seen: [String] = []
            for sg in signals {
                let prefix = RAT.isNR(J.int(sg["network_type"]) ?? ratCode) ? "n" : "B"
                if let b = J.str(sg["band"]) { let l = prefix + b; if !seen.contains(l) { seen.append(l) } }
            }
            s.band = seen.joined(separator: "+")
            s.caCount = signals.count
        }
        s.bandwidth = J.str(net?["dl_bandwidth"]) ?? J.int(primary?["bandwidth"]).map { "\($0)MHz" }
        s.rsrp = valid(primary?["rsrp"])
        s.rsrq = valid(primary?["rsrq"])
        s.sinr = valid(primary?["sinr"]) ?? valid(primary?["snr"])
        s.rssi = valid(primary?["rssi"])
        if let st = J.int(primary?["strength"]) ?? J.int(activeSim?["strength"]) { s.bars = max(0, min(4, st)) }
        s.cellID = J.str(cell?["cell_id"])
        s.pci = J.str(primary?["pci"])
        s.tac = J.str(cell?["tac"])
        s.apn = J.str(net?["apn"])
        s.cellIP = J.str(J.path(net, "ipv4.ip"))
        s.iccid = J.str(activeSim?["iccid"])
        s.simState = activeSim.flatMap { J.int($0["status"]) }.map { $0 == 6 ? "Ready" : "Status \($0)" }
        if let imeis = modemHW?["imei"] as? [[String: Any]] {
            s.imei = J.str(imeis.first { J.int($0["slot"]) == s.activeSlot }?["imei"]) ?? J.str(imeis.first?["imei"])
        }
        if let name = J.str(modemHW?["name"]) { s.modemModel = [J.str(modemHW?["vendor"]), name].compactMap { $0 }.joined(separator: " ") }
        let esimSlots = (modemHW?["slot_support_esim"] as? [Any])?.compactMap(J.int) ?? []
        s.sims = simStatus.compactMap { sim in
            guard let slot = J.int(sim["slot"]) else { return nil }
            return SimSlot(slot: slot, carrier: J.str(sim["carrier"]) ?? J.str(sim["name"]) ?? "SIM \(slot)",
                           strength: J.int(sim["strength"]), tech: RAT.name(J.int(sim["technology"])),
                           active: slot == s.activeSlot, esim: esimSlots.contains(slot))
        }.sorted { $0.slot < $1.slot }

        // Fallback for firmware with the older modem.get_status shape.
        let legacy: Any = raw.filter { ["modem.get_status", "modem.get_info"].contains($0.key) }.map(\.value)
        s.carrier = s.carrier ?? J.str(J.find(legacy, ["carrier", "operator"]))
        s.netType = s.netType ?? J.str(J.find(legacy, ["network_type", "net_type"]))
        s.rsrp = s.rsrp ?? valid(J.find(legacy, ["rsrp"]))
        s.rsrq = s.rsrq ?? valid(J.find(legacy, ["rsrq"]))
        s.sinr = s.sinr ?? valid(J.find(legacy, ["sinr"]))
        s.imei = s.imei ?? J.str(J.find(legacy, ["imei"]))
        if s.bars == nil, let r = s.rsrp { s.bars = r >= -80 ? 4 : r >= -90 ? 3 : r >= -100 ? 2 : r >= -110 ? 1 : 0 }
        if let up = s.uplinks.first(where: { $0.name.lowercased().hasPrefix("modem") }) {
            s.cellConnected = up.online
        } else if net != nil {
            s.cellConnected = true
        }

        // Battery — search the dedicated power modules first, then system status.
        let power: [Any] = ["mcu.get_status", "mcu.get_info", "battery.get_status", "power.get_status", "system.get_battery", "system.get_status"]
            .compactMap { raw[$0] }
        let p: Any = power
        s.battery = J.find(p, ["charge_percent", "battery_percent", "battery_level", "capacity", "percent", "battery", "soc", "charge"]).flatMap(J.int)
        if let b = s.battery, !(0...100).contains(b) { s.battery = nil }
        s.charging = J.find(p, ["charging", "is_charging", "charge_status", "charging_status", "charger"]).flatMap(J.bool)
        s.batteryTemp = J.find(p, ["battery_temp", "bat_temp", "battery_temperature"]).flatMap(J.dbl)
        if let mcu = J.path(status, "system.mcu") as? [String: Any] {
            s.battery = J.int(mcu["charge_percent"]) ?? s.battery
            if let cs = J.int(mcu["charging_status"]) { s.charging = cs != 0 }
            s.batteryTemp = J.dbl(mcu["temperature"]) ?? s.batteryTemp
        }

        // Clients
        if let list = (J.path(raw["clients.get_list"], "clients") as? [[String: Any]]) {
            s.clients = list.compactMap { c in
                guard let mac = J.str(c["mac"]) else { return nil }
                let name = J.str(c["alias"]) ?? J.str(c["name"]) ?? J.str(c["vendor"]) ?? mac
                return Client(mac: mac, name: name, ip: J.str(c["ip"]) ?? "", iface: J.str(c["iface"]) ?? "",
                              online: J.bool(c["online"]) ?? false,
                              rx: J.dbl(c["rx"]) ?? 0, tx: J.dbl(c["tx"]) ?? 0,
                              totalRx: J.dbl(c["total_rx"]) ?? 0, totalTx: J.dbl(c["total_tx"]) ?? 0,
                              vendor: J.str(c["vendor"]))
            }
            .sorted { ($0.online ? 0 : 1, -($0.rx + $0.tx), $0.name) < ($1.online ? 0 : 1, -($1.rx + $1.tx), $1.name) }
        }

        // VPN / services
        if let svcs = J.path(status, "service") as? [[String: Any]] {
            let names = ["wgclient": "WireGuard client", "ovpnclient": "OpenVPN client", "wgserver": "WireGuard server",
                         "ovpnserver": "OpenVPN server", "tailscale": "Tailscale", "zerotier": "ZeroTier", "tor": "Tor"]
            s.vpn = svcs.compactMap { sv in
                guard let n = J.str(sv["name"]), let label = names[n] else { return nil }
                return (label, (J.int(sv["status"]) ?? 0) != 0)
            }
        }
        s.extras = Extras.parse(raw)
        return s
    }

    /// Sample data used only by `--render` for layout checks.
    func loadDemo() {
        hasPassword = true; reachable = true; error = nil; lastUpdate = Date()
        let GB = 1_073_741_824.0
        let demo: [String: Any] = [
            "system.get_info": ["board_info": ["model": "GL.iNet GL-E5800"], "firmware_version": "4.10.4", "mac": "94:83:C4:00:00:01"],
            "system.get_status": ["system": ["uptime": 93_784.0, "cpu": ["temperature": 52.0], "load_average": [0.41, 0.36, 0.30],
                                             "memory_total": 1_000_000_000, "memory_free": 520_000_000, "memory_buff_cache": 120_000_000,
                                             "mcu": ["charge_percent": 78, "charging_status": 0, "temperature": 31]],
                                  "network": [["interface": "modem_cpu", "online": true, "up": true], ["interface": "wan", "online": false, "up": false],
                                              ["interface": "wwan", "online": false, "up": false], ["interface": "tethering", "online": false, "up": false]]],
            "modem.get_cell_info": ["bus": "cpu", "cell_id": "1A2B3C004", "network_type": 5, "slot": 2, "tac": "123400", "signal": [
                ["band": 41, "bandwidth": 100, "ca": 0, "network_type": 5, "pci": 412, "rsrp": -86, "rsrq": -11, "sinr": 18, "rssi": -32768, "strength": 4],
                ["band": 25, "bandwidth": 20, "ca": 1, "network_type": 5, "pci": 412, "rsrp": -92, "rsrq": -12, "sinr": 12, "rssi": -32768, "strength": 3]]],
            "modem.get_network_info": ["networks": [["apn": "fast.t-mobile.com", "bus": "cpu", "carrier": "T-Mobile", "dl_bandwidth": "120MHz",
                                                     "ipv4": ["ip": "100.64.12.34"], "slot": "2"]]],
            "modem.get_sim_status": ["sims": [
                ["slot": 1, "carrier": "Verizon", "status": 6, "strength": 3, "technology": 4, "type": 0, "iccid": "89148000000000000001"],
                ["slot": 2, "carrier": "T-Mobile", "status": 6, "strength": 4, "technology": 5, "type": 1, "iccid": "89012600000000000002"]]],
            "modem.get_cellular_info": ["modems": [["name": "RG650V-NA", "vendor": "Quectel", "imei": ["356938035643809", "356938035643817"],
                                                    "slot_support_esim": [2],
                                                    "band": ["LTE": [2, 4, 5, 12, 13, 14, 25, 26, 30, 41, 48, 66, 71],
                                                             "NR-NSA": [2, 5, 25, 41, 48, 66, 71, 77], "NR-SA": [2, 5, 25, 41, 48, 66, 71, 77]]]]],
            "modem.get_slot_failover_config": ["current_sim": 2, "enable_switch": true, "slot_priority": [2, 1]],
            "modem.get_band_config": ["band_enable": false, "network_mode": "AUTO"],
            "modem.get_traffic_config": [
                "traffic": [["slot": 1, "type": 0, "traffic_total": String(Int(4.2 * GB))], ["slot": 2, "type": 1, "traffic_total": String(Int(41.7 * GB))]],
                "limit": [["slot": 1, "type": 0, "enable": false], ["slot": 2, "type": 1, "enable": true, "threshold": String(Int(50 * GB)), "day": "1"]]],
            "modem.get_sms_list": ["list": [
                ["name": "sms1", "slot": 2, "phone_number": "T-Mobile", "date": "26-12-27 09:14:02", "status": 0,
                 "body": "Your verification code is 482913. Don't share it with anyone."],
                ["name": "sms2", "slot": 2, "phone_number": "456", "date": "26-12-26 18:02:44", "status": 1,
                 "body": "You've used 80% of your high-speed data for this cycle. Visit the app to add more."],
                ["name": "sms3", "slot": 1, "phone_number": "Verizon", "date": "26-12-24 11:30:10", "status": 1,
                 "body": "Welcome! Your international travel pass is active for 24 hours."]]],
            "modem.get_signals": ["signals": [
                ["slot": 1, "signal": [["ca": 0, "rsrp": -104, "sinr": 6, "network_type": 4]]],
                ["slot": 2, "signal": [["ca": 0, "rsrp": -86, "sinr": 18, "network_type": 5]]]]],
            "wifi.get_config": ["res": [
                ["band": "2G", "ifaces": [["name": "wifi2g", "ssid": "Mudi7", "enabled": true, "guest": false, "key": "demo-password", "encryption": "psk2"],
                                          ["name": "guest2g", "ssid": "Mudi7-Guest", "enabled": true, "guest": true, "key": "guest-demo", "encryption": "psk2"]]],
                ["band": "5G", "ifaces": [["name": "wifi5g", "ssid": "Mudi7", "enabled": true, "guest": false, "key": "demo-password", "encryption": "psk2"],
                                          ["name": "guest5g", "ssid": "Mudi7-Guest", "enabled": false, "guest": true, "key": "guest-demo", "encryption": "psk2"]]]]],
            "adguardhome.get_config": ["enabled": true, "dns_enabled": true],
            "tailscale.get_config": ["enabled": true],
            "vpn-client.get_status": ["status_list": [["tunnel_id": 1, "name": "WireGuard · Home", "enabled": false]]],
            "black_white_list.get_config": ["mode": "black", "black_mac": ["AA:BB:CC:00:00:04"]],
            "clients.get_list": ["clients": [
                ["mac": "AA:BB:CC:00:00:01", "alias": "MacBook Pro", "ip": "192.168.8.152", "iface": "5G", "online": true, "rx": 2_400_000, "tx": 310_000, "total_rx": 9e9, "total_tx": 1.2e9],
                ["mac": "AA:BB:CC:00:00:02", "name": "iPhone", "ip": "192.168.8.171", "iface": "5G", "online": true, "rx": 120_000, "tx": 20_000, "total_rx": 2e9, "total_tx": 3e8],
                ["mac": "AA:BB:CC:00:00:03", "name": "iPad", "ip": "192.168.8.180", "iface": "2.4G", "online": true, "rx": 40_000, "tx": 6_000, "total_rx": 1.4e10, "total_tx": 9e8],
                ["mac": "AA:BB:CC:00:00:04", "name": "Smart TV", "ip": "192.168.8.190", "iface": "2.4G", "online": true, "rx": 0, "tx": 0, "total_rx": 3e8, "total_tx": 1e7],
                ["mac": "AA:BB:CC:00:00:05", "name": "Kindle", "ip": "192.168.8.201", "iface": "2.4G", "online": false]]],
        ]
        raw = demo
        snap = Self.parse(raw)
        let now = Date()
        history = (0..<60).map { i in Sample(t: now.addingTimeInterval(Double(i - 60) * 5), down: 4_500_000 + sin(Double(i) / 5) * 2_400_000, up: 600_000 + cos(Double(i) / 4) * 250_000) }
        signalLog = SignalLog.demo()
        speedResults = [
            SpeedResult(date: now.addingTimeInterval(-1800), down: 312e6, up: 41e6, ping: 38, carrier: "T-Mobile"),
            SpeedResult(date: now.addingTimeInterval(-86400), down: 187e6, up: 22e6, ping: 44, carrier: "T-Mobile"),
            SpeedResult(date: now.addingTimeInterval(-2 * 86400), down: 64e6, up: 11e6, ping: 52, carrier: "Verizon")]
    }

    // MARK: Actions

    /// Same path as GL's own admin UI: read-modify-write of the slot failover config with `current_sim` set.
    func switchSim(to slot: Int) async {
        guard switchingTo == nil, switchCooldownLeft == 0 else { return }
        switchingTo = slot
        switchMessage = "Switching to SIM \(slot)…"
        lastSwitch = Date()
        let bus = modemBus
        do {
            guard var cfg = try await client.call("modem", "get_slot_failover_config", ["bus": bus], timeout: 30) as? [String: Any] else {
                throw GLError.badResponse
            }
            cfg["bus"] = bus
            cfg["current_sim"] = slot
            if J.bool(cfg["enable_switch"]) == true { cfg["slot_priority"] = [slot, slot == 1 ? 2 : 1] }
            _ = try await client.call("modem", "set_slot_failover_config", cfg, timeout: 30)
        } catch GLError.unreachable {
            // The request can time out while the modem re-registers; treat as in progress.
        } catch {
            switchingTo = nil
            switchMessage = "Switch failed: \(error.localizedDescription)"
            return
        }
        pendingFull = true
        // Give up waiting after 2 minutes; the poll loop clears `switchingTo` on success.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, self.switchingTo == slot else { return }
            self.switchingTo = nil
            self.switchMessage = "SIM \(slot) hasn't connected yet — check the Mudi."
        }
    }

    func reboot() async {
        _ = try? await client.call("system", "reboot", ["delay": 0])
        error = "Rebooting…"
    }

    func openAdmin() {
        let target = connectedHost ?? host
        let h = target.hasPrefix("http") ? target : "http://\(target)"
        if let u = URL(string: h) { NSWorkspace.shared.open(u) }
    }

    var dumpURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MudiBar")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("rpc-dump.json")
    }

    /// Redacted copy of every raw response — useful for mapping fields on new firmware.
    func writeDump() {
        var obj: [String: Any] = ["_supported": supported, "_errors": errors, "_time": ISO8601DateFormatter().string(from: Date())]
        for (k, v) in raw { obj[k] = J.redact(v) }
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dumpURL)
        }
    }

    /// Diagnostic: when a `fetch-ui` marker file exists, save GL's admin view bundles next to the dump
    /// (used to confirm exact write-call parameters). Runs once, then removes the marker.
    private func fetchUIViewsIfRequested() async {
        let dir = dumpURL.deletingLastPathComponent()
        let marker = dir.appendingPathComponent("fetch-ui")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        try? FileManager.default.removeItem(at: marker)
        let out = dir.appendingPathComponent("ui-views")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var names: [String] = []
        if let menu = raw["ui.get_menu_list"],
           let d = try? JSONSerialization.data(withJSONObject: menu), let text = String(data: d, encoding: .utf8) {
            let re = try! NSRegularExpression(pattern: "\"(?:component|view|name|path|url)\": ?\"([a-z0-9_-]+)\"")
            names = re.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { Range($0.range(at: 1), in: text).map { "gl-sdk4-ui-" + String(text[$0]) } }
        }
        let guesses = ["internet", "home", "clients", "wireless", "sms", "cellular", "vpndashboard", "adguardhome", "tailscale", "applications", "system", "network"]
        var log = ""
        for n in Array(Set(names + guesses.map { "gl-sdk4-ui-\($0)" })).sorted() {
            if let data = await client.fetchAsset("views/\(n).common.js") {
                try? data.write(to: out.appendingPathComponent("\(n).js"))
                log += "ok \(n) \(data.count)\n"
            } else { log += "miss \(n)\n" }
        }
        try? log.write(to: out.appendingPathComponent("_index.txt"), atomically: true, encoding: .utf8)
    }

    /// One-line health record (no secrets) next to the dump.
    func writeStatus(_ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg) supported=\(supported.filter(\.value).keys.sorted())\n"
        try? line.write(to: dumpURL.deletingLastPathComponent().appendingPathComponent("status.txt"), atomically: true, encoding: .utf8)
    }

    func copyDump() {
        writeDump()
        if let s = try? String(contentsOf: dumpURL, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(s, forType: .string)
        }
    }

    // MARK: Notifications

    func post(_ title: String, _ body: String) {
        guard notify, Bundle.main.bundleIdentifier != nil else { return }
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = title; n.body = body
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: n, trigger: nil))
        }
    }

    private func checkOnline(_ online: Bool) {
        defer { lastOnline = online }
        guard let prev = lastOnline, prev != online else { return }
        post(online ? "Mudi back online" : "Mudi lost internet",
             online ? "Connected via \(snap.activeUplink ?? "uplink")." : "No uplink is online.")
    }

    private func checkBattery() {
        guard let b = snap.battery else { return }
        let low = b <= 20 && snap.charging != true
        if low && !lastNotifiedLowBattery { post("Mudi battery low", "\(b)% remaining.") }
        lastNotifiedLowBattery = low
    }
}
