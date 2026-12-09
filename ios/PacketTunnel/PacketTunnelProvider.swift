import Foundation
import NetworkExtension

/// The lab's VPN: leaf, on the utun device the system opens for this tunnel.
/// The conf is the one the app started it with, or, started from Settings,
/// the one it left in the VPN configuration; it gets `tun-fd`, and
/// FakeDNS for every name unless it says otherwise, so traffic is routed by
/// name as leaf's rules expect.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let runtimeID: UInt16 = 1
    /// Signalled with leaf's exit code when leaf_run returns.
    private var exited: DispatchSemaphore?
    private var exitCode: Int32 = 0
    /// leaf's log, in the extension's own container; the app asks for it.
    private static let logFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("leaf.log")

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let saved = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[Shared.confKey]
        guard let conf = (options?[Shared.confKey] as? String) ?? (saved as? String) else {
            completionHandler(Self.error("no conf; start the VPN from the app"))
            return
        }
        setTunnelNetworkSettings(Self.networkSettings()) { error in
            if let error {
                completionHandler(error)
                return
            }
            guard let fd = Self.tunnelFileDescriptor() else {
                completionHandler(Self.error("cannot find the utun file descriptor"))
                return
            }
            try? Data().write(to: Self.logFile)
            self.startLeaf(Self.tunnelConf(conf, fd: fd), completionHandler: completionHandler)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        _ = leaf_shutdown(Self.runtimeID)
        _ = exited?.wait(timeout: .now() + 5)
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        switch messageData {
        case Shared.outboundsMessage:
            completionHandler?(try? JSONEncoder().encode(Self.pluginOutbounds()))
        case Shared.logMessage:
            completionHandler?(Self.logTail())
        default:
            completionHandler?(nil)
        }
    }

    private static func logTail() -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: logFile) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tail: UInt64 = 32 * 1024
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        return try? handle.readToEnd()
    }

    // MARK: leaf

    /// Runs leaf on a thread of its own. A start that fails returns at once,
    /// so leaf still running a moment later is taken as up.
    private func startLeaf(_ conf: String, completionHandler: @escaping (Error?) -> Void) {
        let done = DispatchSemaphore(value: 0)
        exited = done
        Thread.detachNewThread {
            let code = conf.withCString { leaf_run_with_config_string(Self.runtimeID, $0) }
            self.exitCode = code
            done.signal()
            // leaf stopping by itself takes the tunnel down with it.
            if code != 0 { self.cancelTunnelWithError(Self.error("leaf stopped: error \(code)")) }
        }
        DispatchQueue.global().async {
            if done.wait(timeout: .now() + 2) == .success {
                done.signal() // for stopTunnel
                completionHandler(Self.error("leaf failed to start: error \(self.exitCode); see the log"))
            } else {
                completionHandler(nil)
            }
        }
    }

    private static func pluginOutbounds() -> [PluginOutbound] {
        final class Box { var rows: [PluginOutbound] = [] }
        let box = Box()
        let context = Unmanaged.passUnretained(box).toOpaque()
        let code = leaf_get_plugin_outbounds(runtimeID, context) { tag, state, error, context in
            guard let tag, let context else { return }
            let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
            let name: String
            switch state {
            case Int32(LEAF_PLUGIN_READY): name = "ready"
            case Int32(LEAF_PLUGIN_LOADING): name = "loading"
            case Int32(LEAF_PLUGIN_FAILED): name = "failed"
            default: name = "state \(state)"
            }
            box.rows.append(PluginOutbound(
                tag: String(cString: tag), state: name, error: error.map { String(cString: $0) }))
        }
        return code == 0 ? box.rows.sorted { $0.tag < $1.tag } : []
    }

    // MARK: the tunnel

    /// Every IPv4 route into the tunnel, and every DNS query to an address in
    /// it, which leaf's FakeDNS answers.
    private static func networkSettings() -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["172.19.0.1"], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        let dns = NEDNSSettings(servers: ["172.19.0.2"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        settings.mtu = 1500
        return settings
    }

    /// The utun device this extension was given: the open socket whose
    /// interface name, asked for as UTUN_OPT_IFNAME, is utun<n>.
    private static func tunnelFileDescriptor() -> Int32? {
        var name = [CChar](repeating: 0, count: 16)
        for fd: Int32 in 0...1024 {
            var length = socklen_t(name.count)
            // SYSPROTO_CONTROL = 2, UTUN_OPT_IFNAME = 2; not in the iOS SDK.
            if getsockopt(fd, 2, 2, &name, &length) == 0, String(cString: name).hasPrefix("utun") {
                return fd
            }
        }
        return nil
    }

    /// The conf with the tunnel's file descriptor, the log in this container,
    /// and, unless it names its own, FakeDNS for every name and a DNS server.
    static func tunnelConf(_ conf: String, fd: Int32) -> String {
        var lines = conf.replacingOccurrences(of: "{LOG_FILE}", with: logFile.path)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A tun the conf names is not this one.
        lines.removeAll {
            let key = $0.split(separator: "=").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return key == "tun-fd" || key == "tun"
        }
        func has(_ key: String) -> Bool {
            lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(key) }
        }
        var added = ["tun-fd = \(fd)"]
        if !has("always-fake-ip"), !has("always-real-ip") { added.append("always-fake-ip = *") }
        if !has("dns-server") { added.append("dns-server = 223.5.5.5, 1.1.1.1") }
        if let general = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == "[general]"
        }) {
            lines.insert(contentsOf: added, at: general + 1)
        } else {
            lines.insert(contentsOf: ["[General]"] + added + [""], at: 0)
        }
        return lines.joined(separator: "\n")
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "dev.leaf.pluginlab.tunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
