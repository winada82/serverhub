import SwiftUI

/// 模块: qBittorrent 监控 (支持配置网址和端口, 任务列表带暂停/继续/删除操作)
struct QBittorrentView: View {
    @EnvironmentObject var qb: QBittorrentStore
    @State private var showSettings = false
    @State private var search = ""
    @State private var filter = "全部"

    private let filters = ["全部", "下载中", "做种", "暂停", "错误"]

    var body: some View {
        Group {
            if qb.config.host.isEmpty {
                emptyState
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
            Task { await qb.refreshTorrentList() }
        }
    }

    private var emptyState: some View {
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
    }

    private var dashboard: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                speedCard
                if let error = qb.lastError {
                    errorCard(error)
                }
                filterBar
                torrentList
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable {
            await qb.refresh()
            await qb.refreshTorrentList()
        }
    }

    private var speedCard: some View {
        MetricCard(title: "传输状态", systemImage: "gauge.with.dots.needle.67percent") {
            HStack(spacing: 32) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.rate(qb.transfer?.dlInfoSpeed))
                        .font(.title2.bold())
                        .monospacedDigit()
                        .foregroundStyle(.green)
                    Text("下载速度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(Fmt.rate(qb.transfer?.upInfoSpeed))
                        .font(.title2.bold())
                        .monospacedDigit()
                        .foregroundStyle(.blue)
                    Text("上传速度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 24) {
                LabeledRow(icon: "square.and.arrow.down", text: "下载 \(qb.transfer?.numDownloading ?? 0) 个")
                LabeledRow(icon: "square.and.arrow.up", text: "做种 \(qb.transfer?.numSeeding ?? 0) 个")
                LabeledRow(icon: "exclamationmark.triangle", text: "错误 \(qb.errorCount) 个")
            }
            if let savePath = qb.transfer?.savePath, !savePath.isEmpty {
                Text("保存路径: \(savePath)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func errorCard(_ error: String) -> some View {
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

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索种子名称", text: $search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemGroupedBackground)))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(filters, id: \.self) { f in
                        Button {
                            filter = f
                        } label: {
                            Text("\(f) \(count(for: f))")
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(filter == f
                                                    ? Color.accentColor.opacity(0.2)
                                                    : Color(.tertiarySystemFill))
                                )
                        }
                        .foregroundStyle(filter == f ? Color.accentColor : .primary)
                    }
                }
            }
        }
    }

    private func count(for f: String) -> Int {
        matches(filter: f).count
    }

    private func matches(filter f: String) -> [QBTorrent] {
        qb.torrents.filter { torrent in
            let okFilter: Bool
            switch f {
            case "下载中": okFilter = isDownloading(torrent.state)
            case "做种":   okFilter = isSeeding(torrent.state)
            case "暂停":   okFilter = torrent.state.hasPrefix("paused")
            case "错误":   okFilter = torrent.state.hasPrefix("error") || torrent.state == "missingFiles"
            default:       okFilter = true
            }
            let okSearch = search.isEmpty || torrent.name.localizedCaseInsensitiveContains(search)
            return okFilter && okSearch
        }
    }

    private var torrentList: some View {
        let items = matches(filter: filter)
        return MetricCard(
            title: "任务列表 (共 \(qb.torrents.count) 个, 显示 \(items.count) 个)",
            systemImage: "square.grid.2x2"
        ) {
            if qb.torrentsLoading && qb.torrents.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("加载中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if items.isEmpty {
                Text("无匹配任务")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { torrent in
                    torrentRow(torrent)
                    Divider()
                }
                Text("长按任务可 暂停 / 继续 / 删除")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func torrentRow(_ torrent: QBTorrent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(torrent.name)
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Text(stateText(torrent.state))
                    .font(.caption2)
                    .foregroundStyle(stateColor(torrent.state))
            }
            ProgressView(value: torrent.progress)
                .tint(progressColor(torrent.state))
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
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                let paused = torrent.state.hasPrefix("paused")
                Task {
                    await qb.torrentAction(paused ? "resume" : "pause", hashes: [torrent.hash])
                }
            } label: {
                Label(torrent.state.hasPrefix("paused") ? "继续" : "暂停",
                      systemImage: torrent.state.hasPrefix("paused") ? "play.fill" : "pause.fill")
            }
            Button {
                Task {
                    await qb.torrentAction("delete", hashes: [torrent.hash], deleteFiles: false)
                }
            } label: {
                Label("删除 (保留文件)", systemImage: "trash")
            }
            Button(role: .destructive) {
                Task {
                    await qb.torrentAction("delete", hashes: [torrent.hash], deleteFiles: true)
                }
            } label: {
                Label("删除 (含文件)", systemImage: "trash")
            }
        }
    }

    // MARK: 状态判断

    private func isDownloading(_ s: String) -> Bool {
        ["downloading", "forcedDL", "stalledDL", "metaDL", "queuedDL"].contains(s)
    }

    private func isSeeding(_ s: String) -> Bool {
        ["uploading", "stalledUP", "forcedUP", "queuedUP"].contains(s) || s.hasPrefix("seed")
    }

    private func stateColor(_ s: String) -> Color {
        if isDownloading(s) { return .green }
        if isSeeding(s) { return .blue }
        if s.hasPrefix("error") || s == "missingFiles" { return .red }
        return .secondary
    }

    private func progressColor(_ s: String) -> Color {
        if isDownloading(s) { return .green }
        if isSeeding(s) { return .blue }
        return .secondary
    }

    private func stateText(_ s: String) -> String {
        switch s {
        case "downloading":        return "下载中"
        case "forcedDL":           return "强制下载"
        case "stalledDL":          return "下载等待"
        case "metaDL":             return "获取信息"
        case "queuedDL":           return "排队下载"
        case "uploading",
             "seeduploading":      return "做种中"
        case "stalledUP":          return "做种等待"
        case "forcedUP":           return "强制做种"
        case "queuedUP":           return "排队做种"
        case "pausedDL":           return "暂停下载"
        case "pausedUP":           return "暂停做种"
        case "checkingDL":         return "校验中"
        case "checkingUP":         return "校验中"
        case "checkingResumeData": return "恢复校验"
        case "moving":             return "移动中"
        case "missingFiles":       return "文件缺失"
        default:
            if s.hasPrefix("error") { return "错误" }
            return s
        }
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
