import Foundation

/// One plugin of a prefetch, as its events left it.
struct PluginRow: Identifiable {
    let id: Int
    var name: String
    var state: String
    var downloaded: Int64 = 0
    var total: Int64 = -1
    var error: String?

    var progress: Double? {
        total > 0 ? Double(downloaded) / Double(total) : nil
    }
}

/// What the lab does: keeps the conf, downloads the plugins it names, runs
/// leaf on it, and sends a request through leaf's SOCKS inbound.
@MainActor
final class Lab: ObservableObject {
    @Published var conf: String
    @Published var confURL: String
    @Published var testURL: String
    @Published var insecure: Bool {
        didSet { UserDefaults.standard.set(insecure, forKey: "insecure") }
    }
    @Published var plugins: [PluginRow] = []
    @Published var overall = ""
    @Published var status = "空闲"
    @Published var running = false
    @Published var prefetching = false
    @Published var testResult = ""
    @Published var log = ""
    @Published var cacheListing = ""
    private(set) var lastExit: Int32 = 0

    let supportDir: URL
    let cacheDir: URL
    let logFile: URL
    private let confFile: URL
    private var prefetchBox: PrefetchBox?
    private var logTimer: Timer?
    nonisolated private static let runtimeID: UInt16 = 1

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        supportDir = base.appendingPathComponent("LeafPluginLab", isDirectory: true)
        cacheDir = supportDir.appendingPathComponent("plugin-cache", isDirectory: true)
        logFile = supportDir.appendingPathComponent("leaf.log")
        confFile = supportDir.appendingPathComponent("lab.conf")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        conf = (try? String(contentsOf: confFile, encoding: .utf8)) ?? Lab.placeholderConf
        confURL = defaults.string(forKey: "confURL") ?? "https://127.0.0.1:8443/macos.conf"
        testURL = defaults.string(forKey: "testURL") ?? "http://127.0.0.1:8080/"
        insecure = defaults.object(forKey: "insecure") as? Bool ?? true

        refreshCache()
        logTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshLog() }
        }
    }

    // MARK: conf

    func saveConf() {
        try? conf.write(to: confFile, atomically: true, encoding: .utf8)
        UserDefaults.standard.set(confURL, forKey: "confURL")
        UserDefaults.standard.set(testURL, forKey: "testURL")
        status = "conf 已保存"
    }

    /// The conf as leaf gets it: {LOG_FILE} becomes the file the log view shows.
    private var effectiveConf: String {
        conf.replacingOccurrences(of: "{LOG_FILE}", with: logFile.path)
    }

    /// Fetches the conf the dev server rendered, with its plugins' current
    /// sha256 and size.
    func loadConfFromServer() {
        Task { await fetchConf() }
    }

    @discardableResult
    func fetchConf() async -> Bool {
        guard let url = URL(string: confURL) else {
            status = "conf 地址无效"
            return false
        }
        status = "正在从 \(url.absoluteString) 加载 conf…"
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

    // MARK: environment

    /// What leaf reads from the environment when it downloads: where the cache
    /// is, and -- in this development build only -- whether to check the
    /// server's certificate.
    private func applyEnvironment() {
        setenv("PLUGIN_CACHE_DIR", cacheDir.path, 1)
        setenv("PLUGIN_FETCH_INSECURE", insecure ? "1" : "0", 1)
    }

    // MARK: prefetch

    func prefetch() {
        Task { await runPrefetch() }
    }

    /// Downloads what the conf names and the cache lacks; returns leaf's code.
    @discardableResult
    func runPrefetch() async -> Int32 {
        guard !prefetching else { return -1 }
        saveConf()
        applyEnvironment()
        plugins = []
        overall = ""
        prefetching = true
        status = "正在下载插件…"
        let box = PrefetchBox(lab: self)
        prefetchBox = box
        let conf = effectiveConf
        let code: Int32 = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let context = Unmanaged.passRetained(box).toOpaque()
                let code = conf.withCString { leaf_prefetch_plugins($0, 0, context, prefetchCallback) }
                Unmanaged<PrefetchBox>.fromOpaque(context).release()
                continuation.resume(returning: code)
            }
        }
        // Events are delivered to the main actor as they come; let the last
        // of them land before reporting.
        await Task.yield()
        prefetching = false
        prefetchBox = nil
        status = "下载结束：\(Lab.describe(code))"
        refreshCache()
        return code
    }

    func cancelPrefetch() {
        prefetchBox?.cancel()
        status = "正在取消…"
    }

    fileprivate func apply(_ event: FetchEvent) {
        while plugins.count < Int(event.count) {
            plugins.append(PluginRow(id: plugins.count, name: "", state: ""))
        }
        guard Int(event.index) < plugins.count else { return }
        var row = plugins[Int(event.index)]
        row.name = event.plugin
        row.downloaded = event.downloaded
        row.total = event.total
        switch event.kind {
        case Int32(LEAF_FETCH_QUEUED): row.state = "排队"
        case Int32(LEAF_FETCH_CACHED): row.state = "已在缓存"
        case Int32(LEAF_FETCH_STARTED): row.state = "开始"
        case Int32(LEAF_FETCH_PROGRESS): row.state = "下载中"
        case Int32(LEAF_FETCH_DONE): row.state = "完成"
        case Int32(LEAF_FETCH_FAILED):
            row.state = "失败"
            row.error = event.error
        default: row.state = "事件 \(event.kind)"
        }
        plugins[Int(event.index)] = row
        overall = event.allTotal > 0
            ? "共 \(Lab.bytes(event.allDownloaded)) / \(Lab.bytes(event.allTotal))"
            : "共 \(Lab.bytes(event.allDownloaded))"
    }

    // MARK: run

    func start() {
        guard !running else { return }
        saveConf()
        applyEnvironment()
        try? Data().write(to: logFile)
        running = true
        status = "leaf 启动中（缺的插件会在启动时下载）…"
        let conf = effectiveConf
        Thread.detachNewThread {
            // Blocks until leaf stops; returns at once on a failed start.
            let code = conf.withCString { leaf_run_with_config_string(Lab.runtimeID, $0) }
            Task { @MainActor in
                self.running = false
                self.lastExit = code
                self.status = code == 0 ? "leaf 已停止" : "leaf 启动失败：\(Lab.describe(code))，详见日志"
                self.refreshCache()
            }
        }
        Task {
            if await waitForSocks(within: 15), running {
                status = "leaf 运行中，SOCKS 127.0.0.1:\(socksPort)"
            }
        }
    }

    func stop() {
        _ = leaf_shutdown(Lab.runtimeID)
    }

    /// Whether leaf's SOCKS inbound accepts a connection within `seconds`,
    /// giving up early if leaf stops.
    func waitForSocks(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !running { return false }
            if Lab.canConnect(port: UInt16(socksPort)) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    func waitForStop(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while running && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !running
    }

    nonisolated static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    // MARK: test

    /// The conf's socks-port, which the test request goes through.
    var socksPort: Int {
        let pattern = #"(?m)^\s*socks-port\s*=\s*(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: conf, range: NSRange(conf.startIndex..., in: conf)),
              let range = Range(match.range(at: 1), in: conf)
        else { return 1086 }
        return Int(conf[range]) ?? 1086
    }

    func test() {
        Task { await runTest() }
    }

    /// Fetches the test url through leaf's SOCKS inbound; true for HTTP 200.
    @discardableResult
    func runTest() async -> Bool {
        guard let url = URL(string: testURL) else {
            testResult = "测试地址无效"
            return false
        }
        saveConf()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: socksPort,
        ]
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        // One session per request: let it go, or each keeps its connection open.
        defer { session.finishTasksAndInvalidate() }
        testResult = "请求中：\(url.absoluteString)（经 SOCKS 127.0.0.1:\(socksPort)）"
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

    // MARK: cache and log

    func clearCache() {
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        refreshCache()
        status = "缓存已清空"
    }

    func refreshCache() {
        let fm = FileManager.default
        var lines: [String] = []
        for digest in (try? fm.contentsOfDirectory(atPath: cacheDir.path))?.sorted() ?? [] {
            let dir = cacheDir.appendingPathComponent(digest)
            for file in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                let size = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(file).path)[.size] as? Int64) ?? 0
                lines.append("\(digest.prefix(12))…/\(file)  \(Lab.bytes(size))")
            }
        }
        cacheListing = lines.isEmpty ? "（空）" : lines.joined(separator: "\n")
    }

    func refreshLog() {
        guard let handle = try? FileHandle(forReadingFrom: logFile) else {
            log = ""
            return
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tail: UInt64 = 64 * 1024
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        // ANSI colours are for terminals.
        log = text.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
    }

    func clearLog() {
        try? Data().write(to: logFile)
        refreshLog()
    }

    // MARK: helpers

    static func describe(_ code: Int32) -> String {
        let names: [Int32: String] = [
            0: "成功 (ERR_OK)", 1: "conf 路径错误", 2: "conf 错误 (ERR_CONFIG)", 3: "IO 错误",
            7: "运行时错误", 10: "有插件下载失败 (ERR_PLUGIN_FETCH)", 11: "已取消 (ERR_CANCELLED)",
            12: "此构建不支持 (ERR_UNSUPPORTED)",
        ]
        return names[code] ?? "错误码 \(code)"
    }

    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static let placeholderConf = """
        # 点「从服务器加载」获取 dev server 渲染好的 conf（leaf-plugin-apps/dev-server/run.sh），
        # 或者直接在这里编辑。{LOG_FILE} 会被替换成日志视图显示的文件。

        [General]
        loglevel = debug
        logoutput = {LOG_FILE}
        socks-interface = 127.0.0.1
        socks-port = 1086
        """
}

/// A prefetch event copied out of the C struct, whose strings live only for
/// the callback.
fileprivate struct FetchEvent {
    let kind: Int32
    let index: UInt32
    let count: UInt32
    let plugin: String
    let downloaded: Int64
    let total: Int64
    let allDownloaded: Int64
    let allTotal: Int64
    let error: String?
}

/// Handed to leaf_prefetch_plugins as its context: where events go, and
/// whether the user asked to cancel.
final class PrefetchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    weak var lab: Lab?

    init(lab: Lab) { self.lab = lab }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// leaf calls this on the prefetching thread, never after the call returns.
private func prefetchCallback(_ raw: UnsafePointer<LeafFetchEvent>?, _ context: UnsafeMutableRawPointer?) -> Bool {
    guard let raw, let context else { return true }
    let box = Unmanaged<PrefetchBox>.fromOpaque(context).takeUnretainedValue()
    let e = raw.pointee
    let event = FetchEvent(
        kind: e.event,
        index: e.index,
        count: e.count,
        plugin: e.plugin.map { String(cString: $0) } ?? "?",
        downloaded: e.downloaded,
        total: e.total,
        allDownloaded: e.all_downloaded,
        allTotal: e.all_total,
        error: e.error.map { String(cString: $0) })
    Task { @MainActor in box.lab?.apply(event) }
    return !box.isCancelled
}

/// Accepts any server certificate: for fetching the conf from the dev server,
/// whose certificate comes from a CA made for the run. Development only, like
/// the PLUGIN_FETCH_INSECURE it goes with.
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
