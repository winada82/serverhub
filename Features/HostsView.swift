import SwiftUI
import UniformTypeIdentifiers

/// Termius 风格主机管理: 多服务器、分组、收藏、连接测试、导入导出、快速切换
struct HostManagerView: View {
    @EnvironmentObject var store: MetricsStore
    @Environment(\.dismiss) private var dismiss

    var quickSwitch = false

    init(quickSwitch: Bool = false) {
        self.quickSwitch = quickSwitch
    }

    @State private var query = ""
    @State private var editorTarget: ServerConfig?
    @State private var showEditor = false
    @State private var showImportPicker = false
    @State private var deleteCandidate: ServerConfig?
    @State private var statusMessage: String?

    private var filteredServers: [ServerConfig] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = store.appConfig.servers
        guard !text.isEmpty else { return all }
        return all.filter { server in
            server.name.localizedCaseInsensitiveContains(text) ||
            server.host.localizedCaseInsensitiveContains(text) ||
            server.group.localizedCaseInsensitiveContains(text) ||
            server.note.localizedCaseInsensitiveContains(text)
        }
    }

    private var sections: [(group: String, servers: [ServerConfig])] {
        let servers = filteredServers
        var result: [(String, [ServerConfig])] = []

        let favorites = servers.filter { $0.favorite }
        if !favorites.isEmpty {
            result.append(("收藏", favorites))
        }

        let rest = servers.filter { !$0.favorite }
        var seen = Set<String>()
        var groups: [String] = []
        for server in rest {
            let group = server.group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "未分组"
                : server.group
            if !seen.contains(group) {
                seen.insert(group)
                groups.append(group)
            }
        }
        for group in groups.sorted() {
            let items = rest.filter {
                ($0.group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未分组" : $0.group) == group
            }
            if !items.isEmpty { result.append((group, items)) }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            List {
                if sections.isEmpty {
                    emptySection
                } else {
                    ForEach(sections, id: \.group) { section in
                        Section(header: Text(section.group)) {
                            ForEach(section.servers) { server in
                                hostRow(server)
                            }
                        }
                    }
                }
            }
            .navigationTitle(quickSwitch ? "切换服务器" : "服务器管理")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer, prompt: "搜索名称 / 地址 / 分组")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        editorTarget = nil
                        showEditor = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加服务器")

                    if quickSwitch {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                    } else {
                        Menu {
                            Button {
                                Task { await store.checkAllServers() }
                            } label: {
                                Label("检测全部连接", systemImage: "dot.radiowaves.right")
                            }

                            ShareLink(item: exportText()) {
                                Label("导出服务器配置", systemImage: "square.and.arrow.up")
                            }

                            Button {
                                showImportPicker = true
                            } label: {
                                Label("导入服务器配置", systemImage: "square.and.arrow.down")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .task {
                if !quickSwitch {
                    await store.checkAllServers()
                }
            }
            .refreshable {
                await store.checkAllServers()
            }
        }
        .sheet(isPresented: $showEditor) {
            HostEditorView(existing: editorTarget)
                .environmentObject(store)
        }
        .fileImporter(
            isPresented: $showImportPicker,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .confirmationDialog("删除服务器？", isPresented: Binding(
            get: { deleteCandidate != nil },
            set: { if !$0 { deleteCandidate = nil } }
        ), titleVisibility: .visible) {
            Button("删除 \(deleteCandidate?.displayName ?? "")", role: .destructive) {
                if let candidate = deleteCandidate {
                    store.removeServer(id: candidate.id)
                    toast("已删除服务器")
                }
                deleteCandidate = nil
            }
            Button("取消", role: .cancel) {
                deleteCandidate = nil
            }
        } message: {
            Text("只删除这台服务器的主机配置，不会影响服务器本身。")
        }
        .overlay(alignment: .bottom) {
            if let statusMessage {
                Text(statusMessage)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(.thinMaterial))
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28), value: statusMessage)
    }

    private var emptySection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)
                Text(query.isEmpty ? "还没有服务器" : "没有匹配的服务器")
                    .font(.subheadline)
                if query.isEmpty {
                    Button {
                        editorTarget = nil
                        showEditor = true
                    } label: {
                        Label("添加第一台服务器", systemImage: "plus.circle.fill")
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .listRowSeparator(.hidden)
        }
    }

    private func hostRow(_ server: ServerConfig) -> some View {
        let active = store.appConfig.activeID == server.id
        let status = store.status(for: server.id)

        return Button {
            store.selectServer(server.id)
            toast("已切换到 \(server.displayName)")
            if quickSwitch { dismiss() }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(server.color.color.opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: "server.rack")
                        .font(.body)
                        .foregroundStyle(server.color.color)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(server.displayName)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if server.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                        if active {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }

                    Text(server.host.isEmpty ? "未配置地址" : "\(server.host):\(server.port)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let last = server.lastConnected {
                        Text("最近连接 \(last.formatted(.relative(presentation: .named)))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else if !server.note.isEmpty {
                        Text(server.note)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)
                statusIndicator(status)
            }
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task {
                    await store.checkServer(id: server.id)
                    toast("已检测 \(server.displayName)")
                }
            } label: {
                Label("测试连接", systemImage: "dot.radiowaves.right")
            }

            Button {
                store.toggleFavorite(id: server.id)
            } label: {
                Label(server.favorite ? "取消收藏" : "收藏",
                      systemImage: server.favorite ? "star.slash" : "star")
            }

            Button {
                editorTarget = server
                showEditor = true
            } label: {
                Label("编辑", systemImage: "slider.horizontal.3")
            }

            Button {
                store.duplicateServer(id: server.id)
                toast("已复制服务器")
            } label: {
                Label("复制", systemImage: "plus.square.on.square")
            }

            Menu("排序") {
                Button("上移") { store.moveServer(id: server.id, by: -1) }
                Button("下移") { store.moveServer(id: server.id, by: 1) }
            }

            if store.appConfig.servers.count > 1 {
                Button(role: .destructive) {
                    deleteCandidate = server
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    @ViewBuilder
    private func statusIndicator(_ status: MetricsStore.HostStatus) -> some View {
        switch status.state {
        case .online:
            HStack(spacing: 4) {
                Circle().fill(Color.green).frame(width: 8, height: 8)
                Text("在线").font(.caption2).foregroundStyle(.secondary)
            }
        case .checking:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("检测中").font(.caption2).foregroundStyle(.secondary)
            }
        case .offline:
            HStack(spacing: 4) {
                Circle().fill(Color.orange).frame(width: 8, height: 8)
                Text("离线").font(.caption2).foregroundStyle(.secondary)
            }
        case .unknown:
            HStack(spacing: 4) {
                Circle().fill(Color.gray.opacity(0.45)).frame(width: 8, height: 8)
                Text("未检测").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private func exportText() -> String {
        guard let data = HostDataIO.exportJSON(),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"servers\":[]}"
        }
        return text
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard let url = try? result.get().first else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        do {
            let data = try Data(contentsOf: url)
            guard let imported = HostDataIO.importJSON(data) else {
                toast("导入失败: 找不到服务器配置")
                return
            }
            store.importServers(imported)
            toast("已导入 \(imported.count) 台服务器")
        } catch {
            toast("导入失败: \(error.localizedDescription)")
        }
    }

    private func toast(_ message: String) {
        statusMessage = message
        let messageToClear = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if statusMessage == messageToClear {
                statusMessage = nil
            }
        }
    }
}

// MARK: - 主机编辑

struct HostEditorView: View {
    @EnvironmentObject var store: MetricsStore
    @Environment(\.dismiss) private var dismiss

    let existing: ServerConfig?
    @State private var draft: ServerConfig
    @State private var portText: String
    @State private var sshPortText: String
    @State private var testing = false
    @State private var testMessage: String?
    @State private var testingSSH = false
    @State private var sshTestMessage: String?
    @State private var showDeleteConfirm = false

    init(existing: ServerConfig?) {
        self.existing = existing
        _draft = State(initialValue: existing ?? ServerConfig())
        _portText = State(initialValue: String(existing?.port ?? 9800))
        _sshPortText = State(initialValue: String(existing?.sshPort ?? 22))
    }

    private var isValid: Bool {
        !draft.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var groupSuggestions: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for group in store.appConfig.servers.map(\.group) + ["未分组", "家用", "工作站", "NAS", "云端", "测试"] {
            let clean = group.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !seen.contains(clean) else { continue }
            seen.insert(clean)
            result.append(clean)
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("主机") {
                    TextField("名称", text: $draft.name)
                    HStack {
                        TextField("分组", text: $draft.group)
                        Menu {
                            ForEach(groupSuggestions, id: \.self) { group in
                                Button(group) { draft.group = group }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down.square")
                        }
                    }
                    TextField("备注", text: $draft.note)
                    Toggle("收藏到顶部", isOn: $draft.favorite)
                }

                Section("连接") {
                    TextField("地址 (IP 或域名)", text: $draft.host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: $portText)
                        .keyboardType(.numberPad)
                        .onChange(of: portText) {
                            let parsed = Int(portText)
                            draft.port = parsed.map { max(1, min($0, 65_535)) } ?? draft.port
                        }
                    Toggle("使用 HTTPS", isOn: $draft.useHTTPS)
                    SecureField("Token (可选)", text: $draft.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    TextField("SSH 地址 (留空使用上方地址)", text: $draft.sshHost)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("SSH 端口", text: $sshPortText)
                        .keyboardType(.numberPad)
                        .onChange(of: sshPortText) {
                            let parsed = Int(sshPortText)
                            draft.sshPort = parsed.map { max(1, min($0, 65_535)) } ?? draft.sshPort
                        }
                    TextField("SSH 用户名", text: $draft.sshUsername)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("SSH 密码", text: $draft.sshPassword)
                    TextField("SSH 私钥 (PEM / OpenSSH, 可选)", text: $draft.sshPrivateKey, axis: .vertical)
                        .font(.system(.footnote, design: .monospaced))
                        .lineLimit(2...8)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            testingSSH = true
                            sshTestMessage = await store.pingSSH(draft)
                            testingSSH = false
                        }
                    } label: {
                        HStack {
                            Label("测试 SSH 连接", systemImage: "terminal")
                            Spacer()
                            if testingSSH { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testingSSH || draft.sshHostOrDefault.isEmpty)

                    if let sshTestMessage {
                        Text(sshTestMessage)
                            .font(.caption)
                            .foregroundStyle(sshTestMessage.contains("成功") ? .green : .orange)
                    }
                } header: {
                    Text("SSH 直连")
                } footer: {
                    Text("SSH 模块会直连这里配置的地址、端口和凭据，不再通过 Agent 的 9800 端口执行命令。")
                }

                Section("外观") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(HostColor.allCases) { option in
                                Button {
                                    draft.color = option
                                } label: {
                                    Circle()
                                        .fill(option.color)
                                        .frame(width: 32, height: 32)
                                        .overlay {
                                            Circle()
                                                .stroke(Color.primary, lineWidth: draft.color == option ? 2 : 0)
                                                .padding(3)
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(option.label)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("监控与告警") {
                    Stepper(value: $draft.pollingSeconds, in: 3...300) {
                        HStack {
                            Text("轮询间隔")
                            Spacer()
                            Text("\(draft.pollingSeconds) 秒").foregroundStyle(.secondary)
                        }
                    }
                    Stepper(value: $draft.alertCPU, in: 0...100) {
                        HStack {
                            Text("CPU 告警阈值")
                            Spacer()
                            Text(draft.alertCPU > 0 ? "\(draft.alertCPU)%" : "关闭").foregroundStyle(.secondary)
                        }
                    }
                    Stepper(value: $draft.alertMem, in: 0...100) {
                        HStack {
                            Text("内存告警阈值")
                            Spacer()
                            Text(draft.alertMem > 0 ? "\(draft.alertMem)%" : "关闭").foregroundStyle(.secondary)
                        }
                    }
                    Stepper(value: $draft.alertGPUTemp, in: 0...120) {
                        HStack {
                            Text("显卡温度告警")
                            Spacer()
                            Text(draft.alertGPUTemp > 0 ? "\(draft.alertGPUTemp)°C" : "关闭").foregroundStyle(.secondary)
                        }
                    }
                    Stepper(value: $draft.alertDisk, in: 0...100) {
                        HStack {
                            Text("磁盘告警阈值")
                            Spacer()
                            Text(draft.alertDisk > 0 ? "\(draft.alertDisk)%" : "关闭").foregroundStyle(.secondary)
                        }
                    }
                    TextField("Bark 推送地址 (可选)", text: $draft.barkURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Button {
                        Task {
                            testing = true
                            testMessage = await store.ping(draft)
                            testing = false
                        }
                    } label: {
                        HStack {
                            Label("测试连接", systemImage: "dot.radiowaves.right")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || !isValid)

                    if let testMessage {
                        Text(testMessage)
                            .font(.caption)
                            .foregroundStyle(testMessage.contains("成功") ? .green : .orange)
                    }
                } footer: {
                    Text("地址填运行 ServerHub Agent 的那台机器。")
                }

                if existing != nil {
                    Section {
                        Button {
                            store.duplicateServer(id: draft.id)
                            dismiss()
                        } label: {
                            Label("复制这台服务器", systemImage: "plus.square.on.square")
                        }

                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label("删除服务器", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        save()
                    }
                    .disabled(!isValid)
                }
            }
            .confirmationDialog("删除服务器？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.removeServer(id: draft.id)
                    dismiss()
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text("只删除主机配置，不会影响服务器本身。")
            }
        }
    }

    private func save() {
        var updated = draft
        updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.host = updated.host.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.group = updated.group.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.note = updated.note.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.port = max(1, min(updated.port, 65_535))
        updated.sshPort = max(1, min(updated.sshPort, 65_535))
        updated.sshHost = updated.sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.sshUsername = updated.sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.pollingSeconds = max(3, min(updated.pollingSeconds, 300))
        if updated.name.isEmpty { updated.name = updated.host }
        store.upsertServer(updated)
        dismiss()
    }
}