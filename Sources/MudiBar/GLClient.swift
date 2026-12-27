import Foundation

enum GLError: LocalizedError {
    case unreachable(String)
    case badLogin
    case accessDenied
    case rpc(Int, String)
    case badResponse
    case loginPaused(Int)

    var errorDescription: String? {
        switch self {
        case .unreachable(let m): return "Can't reach the Mudi: \(m)"
        case .badLogin: return "Login failed — check the admin password."
        case .accessDenied: return "Session expired."
        case .rpc(let c, let m): return "Router error \(c): \(m)"
        case .badResponse: return "Unexpected response from the router."
        case .loginPaused(let n): return "Stopped after \(n) failed logins, so the Mudi doesn't lock out its admin page. Save the password again in Settings to retry."
        }
    }
}

/// Minimal client for GL.iNet firmware 4.x JSON-RPC (`POST /rpc`).
actor GLClient {
    var host: String
    /// Optional second address for the same router, e.g. its Tailscale or ZeroTier IP.
    var remoteHost: String
    /// The address requests currently go to (host, or remoteHost when the LAN address is unreachable).
    private(set) var activeHost: String
    var username: String
    var password: String
    private(set) var sid: String?
    private let session: URLSession

    /// GL firmware locks the admin login for 10 minutes after 10 bad passwords, so give up well before that.
    static let maxFailedLogins = 3
    private(set) var failedLogins = 0
    private var loginTask: Task<Void, Error>?
    private var lastSuccess = Date.distantPast
    private var aliveSupported = true
    private var lastPrimaryCheck = Date.distantPast

    init(host: String, remoteHost: String = "", username: String, password: String) {
        self.host = host
        self.remoteHost = remoteHost
        self.activeHost = host
        self.username = username
        self.password = password
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 40
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    /// Called whenever settings are saved; also clears the failed-login stop.
    func update(host: String, remoteHost: String, username: String, password: String) {
        if host != self.host || username != self.username || password != self.password { sid = nil }
        self.host = host; self.remoteHost = remoteHost; self.username = username; self.password = password
        activeHost = host
        failedLogins = 0
    }

    private static func url(_ host: String) -> URL? {
        let h = host.hasPrefix("http") ? host : "http://\(host)"
        return URL(string: h.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/rpc")
    }
    private var url: URL { Self.url(activeHost) ?? Self.url("192.168.8.1")! }

    /// Sends to the active address. If it's unreachable and a second address is set, switches over and retries once.
    /// While on the second address, checks the LAN address again at most once a minute and moves back when it answers.
    private func raw(method: String, params: Any, timeout: TimeInterval = 6) async throws -> Any {
        let remote = remoteHost.trimmingCharacters(in: .whitespaces)
        if !remote.isEmpty, activeHost != host, -lastPrimaryCheck.timeIntervalSinceNow > 60 {
            lastPrimaryCheck = Date()
            if (try? await send(to: host, method: "challenge", params: ["username": username], timeout: 1.5)) != nil { activeHost = host }
        }
        do {
            return try await send(to: activeHost, method: method, params: params, timeout: timeout)
        } catch GLError.unreachable(let m) {
            guard !remote.isEmpty else { throw GLError.unreachable(m) }
            let other = activeHost == host ? remote : host
            let result = try await send(to: other, method: method, params: params, timeout: timeout)
            activeHost = other
            lastPrimaryCheck = Date()
            return result
        }
    }

    private func send(to host: String, method: String, params: Any, timeout: TimeInterval) async throws -> Any {
        guard let url = Self.url(host) else { throw GLError.unreachable("bad address \(host)") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["jsonrpc": "2.0", "id": Int.random(in: 1...999_999), "method": method, "params": params]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        do {
            (data, _) = try await session.data(for: req)
        } catch {
            throw GLError.unreachable(error.localizedDescription)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw GLError.badResponse }
        if let err = obj["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? 0
            let msg = err["message"] as? String ?? "unknown"
            if code == -32000 || msg.localizedCaseInsensitiveContains("access denied") { throw GLError.accessDenied }
            throw GLError.rpc(code, msg)
        }
        return obj["result"] ?? NSNull()
    }

    /// One login at a time: parallel calls that all find the session expired share a single attempt,
    /// so one wrong password counts once against the router's lockout.
    func login() async throws {
        if let t = loginTask { return try await t.value }
        guard failedLogins < Self.maxFailedLogins else { throw GLError.loginPaused(failedLogins) }
        let t = Task { try await self.performLogin() }
        loginTask = t
        defer { loginTask = nil }
        do {
            try await t.value
            failedLogins = 0
            lastSuccess = Date()
        } catch GLError.badLogin {
            failedLogins += 1
            throw failedLogins >= Self.maxFailedLogins ? GLError.loginPaused(failedLogins) : GLError.badLogin
        }
    }

    private func performLogin() async throws {
        guard !password.isEmpty else { throw GLError.badLogin }
        let ch = try await raw(method: "challenge", params: ["username": username])
        guard let c = ch as? [String: Any],
              let salt = c["salt"] as? String, let nonce = c["nonce"] as? String else { throw GLError.badResponse }
        let alg = (c["alg"] as? Int) ?? 1
        let method = (c["hash-method"] as? String) ?? "md5"
        guard let cipher = UnixCrypt.crypt(password: password, salt: salt, alg: alg) else { throw GLError.badResponse }
        let hash = UnixCrypt.hexHash("\(username):\(cipher):\(nonce)", method: method)
        do {
            let res = try await raw(method: "login", params: ["username": username, "hash": hash])
            guard let sid = (res as? [String: Any])?["sid"] as? String else { throw GLError.badLogin }
            self.sid = sid
        } catch GLError.accessDenied {
            throw GLError.badLogin
        } catch GLError.rpc {
            throw GLError.badLogin
        }
    }

    /// Authenticated call; logs in (again) on demand.
    func call(_ module: String, _ function: String, _ params: [String: Any] = [:], timeout: TimeInterval = 6) async throws -> Any {
        if sid != nil, -lastSuccess.timeIntervalSinceNow > 60 { await keepAlive() }
        if sid == nil { try await login() }
        let used = sid
        do {
            let r = try await raw(method: "call", params: [used ?? "", module, function, params], timeout: timeout)
            lastSuccess = Date()
            return r
        } catch GLError.accessDenied {
            if sid == used { sid = nil }   // another call may already have logged in again
            try await login()
            let r = try await raw(method: "call", params: [sid ?? "", module, function, params], timeout: timeout)
            lastSuccess = Date()
            return r
        }
    }

    /// After a gap (Mac asleep, network change), check the session with GL's `alive` call
    /// instead of logging in again; only a session the router has dropped gets a new login.
    func keepAlive() async {
        guard let s = sid, aliveSupported else { return }
        do {
            _ = try await raw(method: "alive", params: ["sid": s], timeout: 4)
            lastSuccess = Date()
            aliveLog = "alive ok"
        } catch GLError.accessDenied {
            if sid == s { sid = nil }
            aliveLog = "alive: session expired"
        } catch GLError.rpc(let code, let msg) {
            if code == -32601 { aliveSupported = false }   // firmware without it: fall back to re-login on demand
            aliveLog = "alive: \(code) \(msg)"
        } catch {
            aliveLog = "alive: \(error.localizedDescription)"
        }
    }
    private(set) var aliveLog: String?

    /// Cheap reachability check that needs no auth.
    /// Fetch a static UI asset with this session (how GL's own admin page loads its view code).
    func fetchAsset(_ path: String) async -> Data? {
        if sid == nil { try? await login() }
        guard let sid else { return nil }
        let base = url.deletingLastPathComponent()
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 15)
        req.setValue("Admin-Token=\(sid)", forHTTPHeaderField: "Cookie")
        req.setValue("script", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("no-cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue(base.absoluteString, forHTTPHeaderField: "Referer")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    var onRemote: Bool { activeHost != host }

    func ping() async -> Bool {
        (try? await raw(method: "challenge", params: ["username": username])) != nil
    }
}
