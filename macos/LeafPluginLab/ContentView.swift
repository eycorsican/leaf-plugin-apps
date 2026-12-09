import SwiftUI

struct ContentView: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        HSplitView {
            confPane
                .frame(minWidth: 420)
            VStack(alignment: .leading, spacing: 12) {
                controls
                Divider()
                pluginsPane
                Divider()
                testPane
                Divider()
                logPane
            }
            .padding(12)
            .frame(minWidth: 480)
        }
    }

    private var confPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("conf 地址", text: $lab.confURL)
                    .textFieldStyle(.roundedBorder)
                Button("从服务器加载") { lab.loadConfFromServer() }
            }
            TextEditor(text: $lab.conf)
                .font(.system(.body, design: .monospaced))
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("保存") { lab.saveConf() }
                Spacer()
            }
        }
        .padding(12)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if lab.prefetching {
                    Button("取消下载") { lab.cancelPrefetch() }
                } else {
                    Button("下载插件") { lab.prefetch() }
                        .disabled(lab.running)
                }
                if lab.running {
                    Button("停止 leaf") { lab.stop() }
                } else {
                    Button("启动 leaf") { lab.start() }
                        .disabled(lab.prefetching)
                }
                Button("清空缓存") { lab.clearCache() }
                    .disabled(lab.running || lab.prefetching)
                Spacer()
                Toggle("跳过证书检查", isOn: $lab.insecure)
                    .help("PLUGIN_FETCH_INSECURE=1：仅此开发构建（plugin-fetch-insecure）有效")
            }
            Text(lab.status)
                .font(.callout)
                .textSelection(.enabled)
        }
    }

    private var pluginsPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("插件").font(.headline)
                Spacer()
                Text(lab.overall).font(.caption).foregroundStyle(.secondary)
            }
            if lab.plugins.isEmpty {
                Text("点「下载插件」后在这里显示每个插件的进度")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(lab.plugins) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(row.name).bold()
                        Text(row.state)
                        Spacer()
                        Text(row.total > 0
                             ? "\(Lab.bytes(row.downloaded)) / \(Lab.bytes(row.total))"
                             : Lab.bytes(row.downloaded))
                            .font(.caption.monospacedDigit())
                    }
                    if let progress = row.progress {
                        ProgressView(value: progress)
                    }
                    if let error = row.error {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            DisclosureGroup("缓存：\(lab.cacheDir.path)") {
                Text(lab.cacheListing)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
        }
    }

    private var testPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("测试").font(.headline)
                TextField("经 leaf 访问的地址", text: $lab.testURL)
                    .textFieldStyle(.roundedBorder)
                Button("发请求") { lab.test() }
                    .disabled(!lab.running)
            }
            ScrollView {
                Text(lab.testResult)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 90)
        }
    }

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("leaf 日志").font(.headline)
                Spacer()
                Button("清空") { lab.clearLog() }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(lab.log)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("end")
                }
                .onChange(of: lab.log) { _ in proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }
}
