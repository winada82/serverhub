import SwiftUI
import UniformTypeIdentifiers

/// 主机密钥确认提示 (列表测试 / 编辑页测试共用)
private struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let challenge: SSHHostKeyChallenge
    let host: SSHHostConfig
}

/// SSH 模块首页 — Termius 风格主机列表 (与监控服务器完全独立)
struct SSHHostsView: View {
    @StateObject private var hostStore = SSHHostStore.shared
    @State private var search = ""
    @State private var showAdd = false
    @State private var editingHost: SSHHostConfig?
    @State private var showImportPicker = false
    @State private var toastMessage: String?
    @State private var hostKeyPrompt: HostKeyPrompt?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                searchField
                if hostStore.hosts.isEmpty {
                    emptyState
                } else {
                    sectionsView
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Hosts")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加主机")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        hostStore.testAll()
                        toast("正在测试全部主机连接…")
                    } label: {
                        Label("测试全部连接", systemImage: "network")
                    }

                    Button {
                        showImportPicker = true
                    } label: {
                        Label("导入主机", systemImage: "square.and.arrow.down")
                    }

                    ShareLink(item: hostStore.exportJSON()) {
                        Label("导出主机", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showAdd) {
            NavigationStack {
                SSHHostEditorView(existing: nil)
            }
        }
        .sheet(item: $editingHost) { host in
            NavigationStack {
                SSHHostEditorView(existing: host)
            }
        }
        .fileImporter(isPresented: $showImportPicker,
                      allowedContentTypes: [.json, .plainText],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    let count = hostStore.importJSON(text)
                    toast(count > 0 ? "已导入 \(count) 台主机" : "没有可导入的主机")
                } else {
                    toast("读取文件失败")
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(.thinMaterial))
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28), value: toastMessage)
        // Termius 风格: 主机密钥未信任/变化时弹确认框, 信任后持久化并重测
        .alert(
            hostKeyPrompt?.challenge.isChanged == true ? "主机密钥已变化" : "未信任的主机密钥",
            isPresented: Binding(
                get: { hostKeyPrompt != nil },
                set: { if !$0 { hostKeyPrompt = nil } }
            )
        ) {
            Button("信任并继续") {
                if let prompt = hostKeyPrompt {
                    var h = prompt.host
                    h.pinnedHostKeys[prompt.challenge.algorithm] = prompt.challenge.fingerprint
                    hostStore.trustHostKey(h)
                    hostKeyPrompt = nil
                    Task {
                        let result = await hostStore.test(h)
                        toast("\(h.displayName) \(result.message)")
                    }
                }
            }
            Button("取消", role: .cancel) { hostKeyPrompt = nil }
        } message: {
            if let c = hostKeyPrompt?.challenge {
                Text(c.promptText)
            }
        }
    }

    // MARK: 搜索框

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索主机", text: $search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }

    // MARK: 主机列表

    private var filteredHosts: [SSHHostConfig] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return hostStore.hosts }
        return hostStore.hosts.filter {
            $0.displayName.lowercased().contains(q) ||
            $0.host.lowercased().contains(q) ||
            $0.username.lowercased().contains(q) ||
            $0.group.lowercased().contains(q)
        }
    }

    private var sections: [(group: String, hosts: [SSHHostConfig])] {
        let grouped = Dictionary(grouping: filteredHosts) { host -> String in
            let g = host.group.trimmingCharacters(in: .whitespacesAndNewlines)
            return g.isEmpty ? "Hosts" : g
        }
        return grouped.keys.sorted().map { key in
            let hosts = (grouped[key] ?? []).sorted { a, b in
                if a.favorite != b.favorite { return a.favorite }
                return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
            }
            return (key, hosts)
        }
    }

    private var sectionsView: some View {
        LazyVStack(spacing: 18) {
            ForEach(sections, id: \.group) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.group.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    ForEach(section.hosts) { host in
                        hostRow(host)
                    }
                }
            }
        }
    }

    private func hostRow(_ host: SSHHostConfig) -> some View {
        NavigationLink {
            SSHView(host: host)
        } label: {
            HStack(spacing: 12) {
                iconTile(host)

                VStack(alignment: .leading, spacing: 3) {
                    Text(host.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(host.subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                trailingBadge(host)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing) {
            Button {
                hostStore.toggleFavorite(id: host.id)
            } label: {
                Label(host.favorite ? "取消收藏" : "收藏",
                      systemImage: host.favorite ? "star.slash" : "star")
            }
            .tint(.yellow)

            Button {
                _ = hostStore.duplicate(host)
                toast("已复制 \(host.displayName)")
            } label: {
                Label("复制", systemImage: "plus.square.on.square")
            }
            .tint(.blue)

            Button(role: .destructive) {
                hostStore.remove(id: host.id)
                toast("已删除 \(host.displayName)")
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                Task {
                    let result = await hostStore.test(host)
                    if let challenge = result.challenge {
                        hostKeyPrompt = HostKeyPrompt(challenge: challenge, host: host)
                    } else {
                        toast(result.ok
                              ? "\(host.displayName) \(result.message)"
                              : "\(host.displayName): \(result.message)")
                    }
                }
            } label: {
                Label("测试连接", systemImage: "network")
            }

            Button {
                editingHost = host
            } label: {
                Label("编辑", systemImage: "pencil")
            }

            Button {
                hostStore.toggleFavorite(id: host.id)
            } label: {
                Label(host.favorite ? "取消收藏" : "收藏",
                      systemImage: host.favorite ? "star.slash" : "star")
            }

            Button {
                _ = hostStore.duplicate(host)
            } label: {
                Label("复制", systemImage: "plus.square.on.square")
            }

            Button(role: .destructive) {
                hostStore.remove(id: host.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func iconTile(_ host: SSHHostConfig) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(
                LinearGradient(
                    colors: [host.color.color.opacity(0.9), host.color.color],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 42, height: 42)
            .overlay(
                Image(systemName: "terminal.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            )
            .shadow(color: host.color.color.opacity(0.35), radius: 6, x: 0, y: 3)
    }

    @ViewBuilder
    private func trailingBadge(_ host: SSHHostConfig) -> some View {
        switch hostStore.statusByID[host.id] ?? .unknown {
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.body)
                .foregroundStyle(.red)
        case .online:
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
        case .unknown:
            EmptyView()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.top, 50)
            Text("还没有主机")
                .font(.headline)
            Text("添加 SSH 主机后即可直连终端。\n主机列表保存在本机，与监控服务器完全独立。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button {
                showAdd = true
            } label: {
                Label("添加主机", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
    }

    private func toast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }
}

// MARK: - 主机编辑

struct SSHHostEditorView: View {
    @StateObject private var hostStore = SSHHostStore.shared
    @Environment(\.dismiss) private var dismiss

    let existing: SSHHostConfig?
    @State private var draft = SSHHostConfig()
    @State private var portText = "22"
    @State private var testing = false
    @State private var testMessage: String?
    @State private var hostKeyPrompt: HostKeyPrompt?

    var body: some View {
        Form {
            Section("主机") {
                TextField("名称 (例如 家里 NAS)", text: $draft.name)
                TextField("地址 (IP 或域名)", text: $draft.host)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("端口", text: $portText)
                    .keyboardType(.numberPad)
                    .onChange(of: portText) {
                        let parsed = Int(portText)
                        draft.port = parsed.map { max(1, min(65_535, $0)) } ?? draft.port
                    }
            }

            Section("认证") {
                TextField("用户名", text: $draft.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码 (可选)", text: $draft.password)
                TextField("私钥 (PEM / OpenSSH, 可选)", text: $draft.privateKey, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2...8)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section {
                TextField("登录后自动执行 (可留空)", text: $draft.startupCommand, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack(spacing: 10) {
                    Button {
                        draft.startupCommand = "tmux new-session -A -s codex"
                    } label: {
                        Label("tmux 会话", systemImage: "rectangle.split.2x1")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        draft.startupCommand = ""
                    } label: {
                        Label("清空", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                }
            } header: {
                Text("启动命令")
            } footer: {
                Text("用 tmux 承载长任务: 手机息屏或断线后, 进程仍在服务器上继续跑; 重连会自动接回同一个会话 (示例: tmux new-session -A -s codex)。")
            }

            Section {
                Button {
                    Task {
                        testing = true
                        testMessage = nil
                        let result = await hostStore.test(draft)
                        testMessage = result.message
                        testing = false
                        if let challenge = result.challenge {
                            hostKeyPrompt = HostKeyPrompt(challenge: challenge, host: draft)
                        }
                    }
                } label: {
                    HStack {
                        Label("测试 SSH 连接", systemImage: "network")
                        Spacer()
                        if testing { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(testing || draft.trimmedHost.isEmpty)

                if let testMessage {
                    Text(testMessage)
                        .font(.caption)
                        .foregroundStyle(testMessage.contains("成功") ? .green : .orange)
                }
            } footer: {
                Text("主机信息只保存在本机，与监控服务器 (Agent) 完全独立。外网访问时端口可能与内网不同，请按 NAT 映射后的实际端口填写。")
            }

            Section("分组与备注") {
                TextField("分组 (例如 家庭实验室 / 云端)", text: $draft.group)
                TextField("备注", text: $draft.note, axis: .vertical)
                    .lineLimit(1...4)
            }

            Section("图标颜色") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(HostColor.allCases) { option in
                            Button {
                                draft.color = option
                            } label: {
                                Circle()
                                    .fill(option.color)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        if draft.color == option {
                                            Image(systemName: "checkmark")
                                                .font(.caption.bold())
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                Button("保存") {
                    save()
                }
                .disabled(draft.trimmedHost.isEmpty)

                if existing != nil {
                    Button("删除主机", role: .destructive) {
                        hostStore.remove(id: existing!.id)
                        dismiss()
                    }
                }
            }
        }
        .navigationTitle(existing == nil ? "添加主机" : "编辑主机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("取消") { dismiss() }
            }
        }
        .onAppear {
            if let existing {
                draft = existing
                portText = String(existing.port)
            } else {
                draft = SSHHostConfig()
                portText = "22"
            }
        }
        // Termius 风格: 主机密钥未信任/变化时弹确认框, 信任后写入档案并重测
        .alert(
            hostKeyPrompt?.challenge.isChanged == true ? "主机密钥已变化" : "未信任的主机密钥",
            isPresented: Binding(
                get: { hostKeyPrompt != nil },
                set: { if !$0 { hostKeyPrompt = nil } }
            )
        ) {
            Button("信任并重测") {
                if let prompt = hostKeyPrompt {
                    var h = prompt.host
                    h.pinnedHostKeys[prompt.challenge.algorithm] = prompt.challenge.fingerprint
                    hostStore.trustHostKey(h)
                    draft.pinnedHostKeys = h.pinnedHostKeys
                    hostKeyPrompt = nil
                    Task {
                        testing = true
                        let result = await hostStore.test(h)
                        testMessage = result.message
                        testing = false
                    }
                }
            }
            Button("取消", role: .cancel) { hostKeyPrompt = nil }
        } message: {
            if let c = hostKeyPrompt?.challenge {
                Text(c.promptText)
            }
        }
    }

    private func save() {
        var toSave = draft
        toSave.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        toSave.host = draft.trimmedHost
        toSave.username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "root"
            : draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toSave.host.isEmpty else { return }
        hostStore.upsert(toSave)
        dismiss()
    }
}