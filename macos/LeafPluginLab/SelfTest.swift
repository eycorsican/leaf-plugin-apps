import Foundation

/// `LeafPluginLab --selftest [conf url [test url]] [--only proxy,proxy] [--repeat n]
/// [--also-url url]`: what a person does in the window,
/// in order, printing each step and exiting 0 if every one worked. Loads the
/// conf from the dev server, empties the cache, downloads the plugins, then
/// for each proxy in the conf's [Proxy] section starts leaf with FINAL set to
/// it, fetches the test url through it and stops it. `--only` limits it to the
/// proxies named; `--repeat` fetches that many times through each;
/// `--also-url` is fetched too each time, a site on the internet say, so a
/// proxy is seen carrying more than the test page.
@MainActor
enum SelfTest {
    private static var only: Set<String> = []
    private static var repeatCount = 1
    private static var alsoURL: String?

    private static func option(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func runIfAsked(_ lab: Lab) {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--selftest") else { return }
        // Starting leaf saves the conf; a test's conf, urls and SOCKS port are
        // not the window's, so what was saved is put back afterwards.
        let saved = (lab.conf, lab.confURL, lab.testURL)
        let positional = args[(flag + 1)...].prefix { !$0.hasPrefix("--") }
        if let conf = positional.first { lab.confURL = conf }
        if positional.count > 1 { lab.testURL = positional[positional.startIndex + 1] }
        only = Set((option(args, "--only") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        repeatCount = max(1, Int(option(args, "--repeat") ?? "") ?? 1)
        alsoURL = option(args, "--also-url")
        Task {
            let ok = await run(lab)
            (lab.conf, lab.confURL, lab.testURL) = saved
            lab.saveConf()
            print(ok ? "SELFTEST PASSED" : "SELFTEST FAILED")
            exit(ok ? 0 : 1)
        }
    }

    private static func step(_ name: String, _ ok: Bool, _ detail: String) -> Bool {
        print("\(ok ? "ok  " : "FAIL") \(name): \(detail)")
        fflush(stdout)
        return ok
    }

    private static func run(_ lab: Lab) async -> Bool {
        var ok = true
        guard step("load conf", await lab.fetchConf(), lab.status) else { return false }
        lab.clearCache()
        let code = await lab.runPrefetch()
        let rows = lab.plugins.map { "\($0.name)=\($0.state)" }.joined(separator: " ")
        ok = step("prefetch", code == 0, "\(Lab.describe(code)); \(rows)") && ok

        // Something else on the conf's SOCKS port, such as the app's own
        // window, would answer the test requests and pass or fail them for
        // its own reasons; leaf, unable to listen there, only logs it.
        if Lab.canConnect(port: UInt16(lab.socksPort)), let port = freePort() {
            print("note: something already listens on SOCKS port \(lab.socksPort); using \(port)")
            lab.conf = lab.conf.replacingOccurrences(
                of: #"(?m)^(\s*socks-port\s*=\s*)\d+"#, with: "$1\(port)",
                options: .regularExpression)
        }

        let original = lab.conf
        let chosen = proxies(in: original).filter { only.isEmpty || only.contains($0) }
        ok = step("proxies", !chosen.isEmpty, chosen.joined(separator: ", ")) && ok
        for proxy in chosen {
            lab.conf = withFinal(original, proxy)
            lab.start()
            let up = await lab.waitForSocks(within: 20)
            guard step("start \(proxy)", up, lab.status) else {
                ok = false
                lab.stop()
                _ = await lab.waitForStop(within: 10)
                continue
            }
            if repeatCount == 1 && alsoURL == nil {
                let fetched = await lab.runTest()
                ok = step("test via \(proxy)", fetched, lab.testResult.replacingOccurrences(of: "\n", with: " ")) && ok
            } else {
                ok = await fetchRepeatedly(lab, proxy) && ok
            }
            lab.stop()
            ok = step("stop \(proxy)", await lab.waitForStop(within: 10), lab.status) && ok
        }
        lab.conf = original
        lab.saveConf()
        return ok
    }

    /// `--repeat` rounds of the test url, and `--also-url` with each; a line per failure.
    private static func fetchRepeatedly(_ lab: Lab, _ proxy: String) async -> Bool {
        let testURL = lab.testURL
        let urls = [testURL] + (alsoURL.map { [$0] } ?? [])
        var passed = [Int](repeating: 0, count: urls.count)
        var millis = [Int](repeating: 0, count: urls.count)
        for round in 1...repeatCount {
            for (i, url) in urls.enumerated() {
                lab.testURL = url
                let began = Date()
                let fetched = await lab.runTest()
                millis[i] += Int(Date().timeIntervalSince(began) * 1000)
                if fetched {
                    passed[i] += 1
                } else {
                    _ = step("test via \(proxy) #\(round) \(url)", false,
                             lab.testResult.replacingOccurrences(of: "\n", with: " "))
                }
            }
        }
        lab.testURL = testURL
        var ok = true
        for (i, url) in urls.enumerated() {
            let which = url == testURL ? "test page" : url
            ok = step("test via \(proxy) x\(repeatCount) \(which)", passed[i] == repeatCount,
                      "\(passed[i])/\(repeatCount) ok, avg \(millis[i] / repeatCount) ms") && ok
        }
        return ok
    }

    /// A loopback port nothing listens on, as the kernel picks it.
    private static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        return bound ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }

    /// The names in the conf's [Proxy] section.
    /// What the test goes through: each proxy and group of the conf, except
    /// the layers a chain is made of (a transport such as ShadowTLS cannot
    /// carry traffic on its own) and the groups that only pick among others.
    static func proxies(in conf: String) -> [String] {
        var section = ""
        var proxies: [String] = []
        var chains: [String] = []
        var layers = Set<String>()
        for line in conf.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                section = line.lowercased()
                continue
            }
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            let fields = line[line.index(after: eq)...].split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if section == "[proxy]" {
                proxies.append(name)
            } else if section == "[proxy group]", fields.first == "chain" {
                chains.append(name)
                layers.formUnion(fields.dropFirst())
            }
        }
        return proxies.filter { !layers.contains($0) } + chains
    }

    static func withFinal(_ conf: String, _ proxy: String) -> String {
        conf.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("FINAL") ? "FINAL, \(proxy)" : String(line)
        }.joined(separator: "\n")
    }
}
