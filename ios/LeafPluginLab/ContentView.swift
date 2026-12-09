import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            ConfView().tabItem { Label("配置", systemImage: "doc.text") }
            RunView().tabItem { Label("运行", systemImage: "play.circle") }
            LogView().tabItem { Label("日志", systemImage: "list.bullet.rectangle") }
        }
    }
}

/// Where the conf comes from, and the conf itself.
struct ConfView: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                TextField("conf 地址", text: $lab.confURL)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                HStack {
                    Button("从服务器加载") { lab.loadConfFromServer() }
                        .buttonStyle(.borderedProminent)
                    Toggle("不验证证书", isOn: $lab.insecure)
                        .font(.footnote)
                }
                Text("conf 作为 VPN 运行（leaf 在 PacketTunnel 扩展里）。iOS 不加载下载的插件：conf 里的插件都用 builtin=。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $lab.conf)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .border(Color.secondary.opacity(0.3))
                HStack {
                    Button("保存") { lab.saveConf() }
                    Spacer()
                    Text(lab.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding()
            .navigationTitle("Leaf Plugin Lab")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Connecting and disconnecting the VPN, its plugin outbounds, and the test request.
struct RunView: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Button(lab.running ? "断开 VPN" : "连接 VPN") {
                            lab.running ? lab.stop() : lab.start()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(lab.running ? .red : .accentColor)
                        .disabled(lab.busy)
                        Text(lab.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("插件出站") {
                    if lab.outbounds.isEmpty {
                        Text(lab.running ? "（没有插件出站）" : "（VPN 未连接）")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(lab.outbounds) { row in
                        VStack(alignment: .leading) {
                            HStack {
                                Text(row.tag).font(.body.monospaced())
                                Spacer()
                                Text(row.state)
                                    .foregroundStyle(row.state == "ready" ? .green : .orange)
                            }
                            if let error = row.error {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("测试请求（VPN 连接时经 leaf）") {
                    TextField("测试地址", text: $lab.testURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("发送") { lab.test() }
                    if !lab.testResult.isEmpty {
                        Text(lab.testResult)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("运行")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The tail of leaf's log file.
struct LogView: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(lab.log.isEmpty ? "（空）" : lab.log)
                    .font(.system(size: 10, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .defaultScrollAnchor(.bottom)
            .toolbar { Button("清空") { lab.clearLog() } }
            .navigationTitle("日志")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
