import Foundation

/// `xcrun simctl launch --console <device> dev.leaf.pluginlab --selftest
/// [conf url [test url]] [--only proxy,proxy] [--repeat n] [--also-url url]`:
/// what a person does on the screen, in order, printing each step and exiting
/// 0 if every one worked. Loads the conf from the dev server, checks it
/// downloads nothing, then for each proxy and chain in it connects the VPN
/// with FINAL set to it, checks its plugin outbounds are ready at once (a
/// builtin needs no download), fetches the test url as any app would -- the
/// test page has to say the request came through the proxy -- and
/// disconnects. The first run asks the user to allow the VPN configuration.
/// `--only` limits it to the proxies named; `--repeat` fetches that many times
/// through each; `--also-url` is fetched too each time; `--loglevel` sets
/// leaf's, trace to see the plugins' own.
@MainActor
enum SelfTest {
    private static var only: Set<String> = []
    private static var repeatCount = 1
    private static var alsoURL: String?
    private static var logLevel: String?

    private static func option(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func runIfAsked(_ lab: Lab) {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--selftest") else { return }
        // Starting leaf saves the conf; a test's conf and urls are not the
        // screen's, so what was saved is put back afterwards.
        let saved = (lab.conf, lab.confURL, lab.testURL)
        let positional = args[(flag + 1)...].prefix { !$0.hasPrefix("--") }
        if let conf = positional.first { lab.confURL = conf }
        if positional.count > 1 { lab.testURL = positional[positional.startIndex + 1] }
        only = Set((option(args, "--only") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        repeatCount = max(1, Int(option(args, "--repeat") ?? "") ?? 1)
        alsoURL = option(args, "--also-url")
        logLevel = option(args, "--loglevel")
        Task {
            let ok = await run(lab)
            (lab.conf, lab.confURL, lab.testURL) = saved
            lab.saveConf()
            print(ok ? "SELFTEST PASSED" : "SELFTEST FAILED")
            fflush(stdout)
            exit(ok ? 0 : 1)
        }
    }

    private static func step(_ name: String, _ ok: Bool, _ detail: String) -> Bool {
        print("\(ok ? "ok  " : "FAIL") \(name): \(detail.replacingOccurrences(of: "\n", with: " "))")
        fflush(stdout)
        return ok
    }

    private static func run(_ lab: Lab) async -> Bool {
        guard step("load conf", await lab.fetchConf(), lab.status) else { return false }
        let urls = lab.conf.split(separator: "\n").filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
                && $0.range(of: #"\burl\s*="#, options: .regularExpression) != nil
        }.count
        var ok = step("builtins only", urls == 0, urls == 0 ? "conf 不下载插件" : "conf 里有 \(urls) 个 url=")

        if let logLevel {
            lab.conf = lab.conf.replacingOccurrences(
                of: #"(?m)^(\s*loglevel\s*=\s*)\S+"#, with: "$1\(logLevel)", options: .regularExpression)
        }
        let original = lab.conf
        let chosen = proxies(in: original).filter { only.isEmpty || only.contains($0) }
        ok = step("proxies", !chosen.isEmpty, chosen.joined(separator: ", ")) && ok
        for proxy in chosen {
            lab.conf = withFinal(original, proxy)
            guard step("connect \(proxy)", await lab.startVPN(), lab.status) else {
                ok = false
                _ = await lab.stopVPN()
                continue
            }
            let states = Dictionary(uniqueKeysWithValues: await lab.currentOutbounds().map { ($0.tag, $0) })
            for tag in [proxy] + chainLayers(in: original, proxy) {
                if let row = states[tag] {
                    ok = step("\(tag) loaded", row.state == "ready", "\(row.state) \(row.error ?? "")") && ok
                }
            }
            if repeatCount == 1 && alsoURL == nil {
                let fetched = await lab.runTest() && proxied(lab)
                ok = step("test via \(proxy)", fetched, lab.testResult) && ok
            } else {
                ok = await fetchRepeatedly(lab, proxy) && ok
            }
            ok = step("disconnect \(proxy)", await lab.stopVPN(), lab.status) && ok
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
                let fetched = await lab.runTest() && (url != testURL || proxied(lab))
                millis[i] += Int(Date().timeIntervalSince(began) * 1000)
                if fetched {
                    passed[i] += 1
                } else {
                    _ = step("test via \(proxy) #\(round) \(url)", false, lab.testResult)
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

    /// Whether the test page says the request reached it through a proxy,
    /// not straight from the device: what shows the VPN carried it.
    private static func proxied(_ lab: Lab) -> Bool {
        lab.testResult.contains("through the proxy")
    }

    /// The lines of a conf section, as name and the fields after its `=`.
    private static func entries(in conf: String, section wanted: String) -> [(String, [String])] {
        var section = ""
        var found: [(String, [String])] = []
        for line in conf.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                section = line.lowercased()
                continue
            }
            guard section == wanted, !line.isEmpty, !line.hasPrefix("#"),
                  let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            let fields = line[line.index(after: eq)...].split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            found.append((name, fields))
        }
        return found
    }

    /// What the test goes through: each proxy and chain of the conf, except
    /// the layers a chain is made of (a transport such as ShadowTLS cannot
    /// carry traffic on its own).
    static func proxies(in conf: String) -> [String] {
        let chains = entries(in: conf, section: "[proxy group]").filter { $0.1.first == "chain" }
        let layers = Set(chains.flatMap { $0.1.dropFirst() })
        return entries(in: conf, section: "[proxy]").map(\.0).filter { !layers.contains($0) }
            + chains.map(\.0)
    }

    /// The layers of a chain group, or nothing for anything else.
    static func chainLayers(in conf: String, _ group: String) -> [String] {
        guard let chain = entries(in: conf, section: "[proxy group]").first(where: { $0.0 == group }),
              chain.1.first == "chain" else { return [] }
        return Array(chain.1.dropFirst())
    }

    static func withFinal(_ conf: String, _ proxy: String) -> String {
        conf.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("FINAL") ? "FINAL, \(proxy)" : String(line)
        }.joined(separator: "\n")
    }
}
