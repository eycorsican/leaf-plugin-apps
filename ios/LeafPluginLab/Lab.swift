import Foundation
import NetworkExtension

/// What the lab does: keeps the conf, runs it as a VPN -- leaf in the packet
/// tunnel extension, on the device's traffic -- and sends a request, which
/// the VPN carries. iOS loads no code it downloads, so every plugin the conf
/// names is one linked into the extension (builtin=).
@MainActor
final class Lab: ObservableObject {
    @Published var conf: String
    @Published var confURL: String
    @Published var testURL: String
    @Published var insecure: Bool {
        didSet { UserDefaults.standard.set(insecure, forKey: "insecure") }
    }
    @Published var status = "空闲"
    @Published var vpnStatus: NEVPNStatus = .invalid
    @Published var testResult = ""
    @Published var log = ""
    @Published var outbounds: [PluginOutbound] = []

    private let confFile: URL
    private var manager: NETunnelProviderManager?
    private var timer: Timer?
    private var observer: NSObjectProtocol?

    var running: Bool { vpnStatus == .connected }
    var busy: Bool { [.connecting, .disconnecting, .reasserting].contains(vpnStatus) }

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LeafPluginLab", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        confFile = dir.appendingPathComponent("lab.conf")
        let defaults = UserDefaults.standard
        conf = (try? String(contentsOf: confFile, encoding: .utf8)) ?? Lab.placeholderConf
        confURL = defaults.string(forKey: "confURL") ?? Lab.built("LabConfURL")
        testURL = defaults.string(forKey: "testURL") ?? Lab.built("LabTestURL")
        insecure = defaults.object(forKey: "insecure") as? Bool ?? true

        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.statusChanged() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshLog()
                await self?.refreshOutbounds()
            }
        }
        Task { _ = await loadManager(creating: false) }
    }

    // MARK: conf

    func saveConf() {
        try? conf.write(to: confFile, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(confURL, forKey: "confURL")
        UserDefaults.standard.set(testURL, forKey: "testURL")
    }

    func loadConfFromServer() {
        Task { await fetchConf() }
    }

    /// Fetches the conf the dev server rendered.
    @discardableResult
    func fetchConf() async -> Bool {
        guard let url = URL(string: confURL) else {
            status = "conf 地址无效"
            return false
        }
        status = "正在加载 conf…"
        let session = URLSession(
            configuration: .ephemeral,
            delegate: insecure ? TrustAnyCertificate() : nil,
            delegateQueue: nil)
        do {
            let (data, response) = try await session.data(from: url)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let text = String(data: data, encoding: .utf8) else {
                status = "加载 conf 失败：HTTP \(code)"
                return false
            }
            conf = text
            saveConf()
            status = "已从服务器加载 conf"
            return true
        } catch {
            status = "加载 conf 失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: the VPN

    /// The app's VPN configuration, made and saved the first time (which is
    /// when iOS asks the user to allow it).
    private func loadManager(creating: Bool) async -> NETunnelProviderManager? {
        if let manager { return manager }
        let existing = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        if let found = existing.first {
            manager = found
            vpnStatus = found.connection.status
            return found
        }
        guard creating else { return nil }
        let made = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Shared.tunnelBundleID
        proto.serverAddress = "Leaf Plugin Lab"
        proto.providerConfiguration = [Shared.confKey: conf]
        made.protocolConfiguration = proto
        made.localizedDescription = "Leaf Lab"
        made.isEnabled = true
        do {
            try await made.saveToPreferences()
            // Saved configurations have to be loaded again before they start.
            try await made.loadFromPreferences()
        } catch {
            status = "添加 VPN 配置失败：\(error.localizedDescription)"
            return nil
        }
        manager = made
        return made
    }

    func start() {
        Task { await startVPN() }
    }

    /// Starts the VPN with the current conf; true once it is connected.
    @discardableResult
    func startVPN() async -> Bool {
        saveConf()
        guard let manager = await loadManager(creating: true) else { return false }
        // Kept in the configuration too, for a start from Settings, which has
        // no options to carry it.
        let proto = manager.protocolConfiguration as? NETunnelProviderProtocol
        if !manager.isEnabled || proto?.providerConfiguration?[Shared.confKey] as? String != conf {
            proto?.providerConfiguration = [Shared.confKey: conf]
            manager.isEnabled = true
            do {
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            } catch {
                status = "保存 VPN 配置失败：\(error.localizedDescription)"
                return false
            }
        }
        outbounds = []
        status = "VPN 连接中…"
        do {
            try manager.connection.startVPNTunnel(options: [Shared.confKey: conf as NSString])
        } catch {
            status = "启动 VPN 失败：\(error.localizedDescription)"
            return false
        }
        return await waitFor(.connected, within: 20)
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    @discardableResult
    func stopVPN() async -> Bool {
        stop()
        return await waitFor(.disconnected, within: 10)
    }

    private func waitFor(_ wanted: NEVPNStatus, within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        var underway = false
        while Date() < deadline {
            if let manager { vpnStatus = manager.connection.status }
            if vpnStatus == wanted { return true }
            // Connecting, then disconnected: the tunnel failed to start.
            if wanted == .connected {
                if vpnStatus == .connecting || vpnStatus == .reasserting {
                    underway = true
                } else if underway && vpnStatus == .disconnected {
                    status = "VPN 启动失败，详见日志"
                    return false
                }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return vpnStatus == wanted
    }

    private func statusChanged() {
        guard let manager else { return }
        vpnStatus = manager.connection.status
        switch vpnStatus {
        case .connected: status = "VPN 已连接"
        case .connecting: status = "VPN 连接中…"
        case .disconnecting: status = "VPN 断开中…"
        case .disconnected: status = "VPN 已断开"; outbounds = []
        case .reasserting: status = "VPN 重连中…"
        case .invalid: status = "VPN 配置无效"
        @unknown default: status = "VPN 状态 \(vpnStatus.rawValue)"
        }
    }

    // MARK: plugin outbounds

    /// Asks the tunnel where each plugin outbound stands.
    func refreshOutbounds() async {
        guard running, let session = manager?.connection as? NETunnelProviderSession else { return }
        outbounds = await Lab.pluginOutbounds(session)
    }

    static func pluginOutbounds(_ session: NETunnelProviderSession) async -> [PluginOutbound] {
        await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Shared.outboundsMessage) { data in
                    let rows = data.flatMap { try? JSONDecoder().decode([PluginOutbound].self, from: $0) }
                    continuation.resume(returning: rows ?? [])
                }
            } catch {
                continuation.resume(returning: [])
            }
        }
    }

    func currentOutbounds() async -> [PluginOutbound] {
        guard let session = manager?.connection as? NETunnelProviderSession else { return [] }
        return await Lab.pluginOutbounds(session)
    }

    // MARK: test

    func test() {
        Task { await runTest() }
    }

    /// Fetches the test url as any app would; with the VPN on, it goes through
    /// leaf. True for HTTP 200.
    @discardableResult
    func runTest() async -> Bool {
        guard let url = URL(string: testURL) else {
            testResult = "测试地址无效"
            return false
        }
        saveConf()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        // One session per request: let it go, or each keeps its connection open.
        defer { session.finishTasksAndInvalidate() }
        testResult = "请求中：\(url.absoluteString)"
        let began = Date()
        do {
            let (data, response) = try await session.data(from: url)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data.prefix(2048), as: UTF8.self)
            let ms = Int(Date().timeIntervalSince(began) * 1000)
            testResult = "HTTP \(code)，\(data.count) 字节，\(ms) ms\n\n\(body)"
            return code == 200
        } catch {
            testResult = "请求失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: log

    /// The tail of leaf's log, from the tunnel while it runs; the last one
    /// fetched stays on screen after it stops.
    func refreshLog() async {
        guard running, let session = manager?.connection as? NETunnelProviderSession else { return }
        let data: Data? = await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Shared.logMessage) { continuation.resume(returning: $0) }
            } catch {
                continuation.resume(returning: nil)
            }
        }
        guard let data else { return }
        // ANSI colours are for terminals.
        log = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    func clearLog() {
        log = ""
    }

    // MARK: helpers

    /// A url build.sh wrote into Info.plist: the dev server on manage.
    private static func built(_ key: String) -> String {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? ""
    }

    static let placeholderConf = """
        # 点「从服务器加载」获取 dev server 渲染好的 conf（ios.conf），
        # 或者直接在这里编辑。{LOG_FILE} 会被替换成日志视图显示的文件。
        # VPN 启动时会自动加上 tun-fd 和 FakeDNS。

        [General]
        loglevel = debug
        logoutput = {LOG_FILE}
        """
}

/// Accepts any server certificate: for fetching the conf from the dev server,
/// whose certificate is self-signed. Development only.
final class TrustAnyCertificate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
