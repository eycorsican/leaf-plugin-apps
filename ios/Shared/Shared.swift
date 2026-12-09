import Foundation

/// What the app and its packet tunnel agree on. They share no files: the app
/// hands the conf over when it starts the tunnel (and keeps it in the VPN
/// configuration, for a start from Settings), and asks the tunnel for its
/// plugin outbounds and its log by message.
enum Shared {
    static let tunnelBundleID = "dev.leaf.pluginlab.tunnel"

    /// The conf, in the start options and in providerConfiguration.
    static let confKey = "conf"

    /// Answered with [PluginOutbound] as JSON.
    static let outboundsMessage = Data("outbounds".utf8)
    /// Answered with the tail of leaf's log, as UTF-8.
    static let logMessage = Data("log".utf8)
}

/// A plugin outbound of the running instance, as leaf_get_plugin_outbounds
/// reports it.
struct PluginOutbound: Identifiable, Codable {
    var id: String { tag }
    let tag: String
    let state: String
    let error: String?
}
