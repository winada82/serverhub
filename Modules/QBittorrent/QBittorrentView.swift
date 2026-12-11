import SwiftUI

/// 模块: qBittorrent 监控 (支持配置网址和端口)
struct QBittorrentView: View {
    @StateObject private var qb = QBittorrentStore()
    @State private var showSettings = false

    var body: some View {
        Group {
            if qb.config.host.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 52))
                        .foregroundStyle(.secondary)
                    Text("未配置 qBittorrent")
                        .font(.headline)
                    Text("填写 WebUI 的网址和端口后即可监控下载速度与任务列表")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("去配置") { showSettings = true }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemGroupedBackground))
            } else {
                dashboard
            }
        }
        .navigationTitle("qBittorrent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            QBSettingsView(qb: qb)
        }
        .onAppear {
            if !qb.config.host.isEmpty { qb.start() }
        }
        .onDisappear {
            qb.stop()
        }
    }

    private var dashboard: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                speedCard
                if let error = qb.lastError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                        Spacer()
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemGroupedBackground)))
                }
                torrentList
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable { await qb.refresh() }
    }

    private var speedCard: some View {
        MetricCard(title: "传输状态", systemImage: "gauge.with.dots.needle.67percent") {
            HStack(spacing: 32) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.rate(qb.transfer?.dlInfoSpeed))
                        .font(.title2.bold())
                        .monospacedDigit()
                        .foregroundStyle(.green)
                    Text("下载中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.rate(qb.transfer?.upInfoSpeed))
                        .font(.title2.bold())
                        .monospacedDigit()
                        .foregroundStyle(.blue)
                    Text("上传中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(qb.transfer?.numDownloading ?? 0) ↓ / \(qb.transfer?.numSeeding ?? 0) ↑")
                        .font(.subheadline.bold())
                        .monospacedDigit()
                    Text("任务数")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let savePath = qb.transfer?.savePath, !savePath.isEmpty {
                Text("保存路径: \(savePath)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var torrentList: some View {
        MetricCard(title: "任务列表 (\(qb.torrents.count))", systemImage: "square.grid.2x2") {
            if qb.torrents.isEmpty {
                Text(qb.isLoading ? "加载中…" : "暂无任务")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(qb.torrents.prefix(50)) { torrent in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(torrent.name)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(stateText(torrent.state))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: torrent.progress)
                            .tint(.green)
                        HStack {
                            Text(Fmt.bytes(torrent.size))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if torrent.dlSpeed > 0 {
                                Text("↓ " + Fmt.rate(torrent.dlSpeed))
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                            if torrent.upSpeed > 0 {
                                Text("↑ " + Fmt.rate(torrent.upSpeed))
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func stateText(_ state: String) -> String {
        if state.hasPrefix("downloading") || state == "stalledDL" { return "下载中" }
        if state.hasPrefix("uploading") || state == "seeding" { return "做种中" }
        if state == "pausedDL" || state == "pausedUP" { return "暂停" }
        return state
    }
}

/// qBittorrent 连接设置
struct QBSettingsView: View {
    @ObservedObject var qb: QBittorrentStore
    @Environment(\.dismiss) private var dismiss

    @State private var host = ""
    @State private var portText = ""
    @State private var useHTTPS = false
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("连接") {
                    TextField("网址 (如 nasss.cn 或 https://nasss.cn:8085)", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                    Toggle("使用 HTTPS", isOn: $useHTTPS)
                }
                Section {
                    TextField("用户名", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码", text: $password)
                } header: {
                    Text("WebUI 账号")
                } footer: {
                    Text("对应 qBittorrent 设置 → WebUI 里的地址、端口和用户名密码")
                }
                Section {
                    Button("保存并连接") {
                        qb.updateConfig(QBConfig(
                            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: Int(portText) ?? 8080,
                            useHTTPS: useHTTPS,
                            username: username.isEmpty ? "admin" : username,
                            password: password
                        ))
                        dismiss()
                    }
                }
            }
            .navigationTitle("qBittorrent 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                host = qb.config.host
                portText = String(qb.config.port)
                useHTTPS = qb.config.useHTTPS
                username = qb.config.username
                password = qb.config.password
            }
        }
    }
}
