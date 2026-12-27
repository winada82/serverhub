import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: MetricsStore
    @State private var testMessage: String?
    @State private var testing = false

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    NavigationLink {
                        HostManagerView()
                    } label: {
                        HStack {
                            Label("服务器管理", systemImage: "server.rack")
                            Spacer()
                            Text("\(store.appConfig.servers.count) 台")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    currentServerRow
                }

                Section {
                    Button {
                        Task {
                            testing = true
                            testMessage = await store.ping(store.config)
                            testing = false
                        }
                    } label: {
                        HStack {
                            Label("测试当前服务器", systemImage: "dot.radiowaves.right")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || store.config.host.isEmpty)
                } footer: {
                    Text("每台服务器的地址、Token、轮询间隔和告警阈值都在「服务器管理」里单独配置。")
                }

                Section {
                    Toggle("会话期间保持屏幕常亮", isOn: Binding(
                        get: { SSHSessionPreferences.keepScreenAwake },
                        set: { SSHSessionPreferences.keepScreenAwake = $0 }
                    ))
                    Toggle("后台保持 SSH 连接", isOn: Binding(
                        get: { SSHSessionPreferences.keepAliveInBackground },
                        set: { SSHSessionPreferences.keepAliveInBackground = $0 }
                    ))
                } header: {
                    Text("SSH 会话")
                } footer: {
                    Text("保持屏幕常亮: 连接期间不自动锁屏, 连接不会被系统回收。\n后台保活: 锁屏或切走后用静音音频让 App 不被挂起 (略微耗电)。\n两者都无法阻止 iOS 在资源紧张时终止 App —— 长任务请配合服务端 tmux, 断线重连后自动接回。")
                }

                Section("关于") {
                    LabeledContent("版本", value: appVersionText)
                    SignatureRemainingRow()
                }
            }
            .navigationTitle("设置")
            .alert("测试结果", isPresented: Binding(
                get: { testMessage != nil },
                set: { if !$0 { testMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(testMessage ?? "")
            }
        }
    }

    /// App 版本号 (CI 每次构建自动递增, 读自 bundle)
    private var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = info?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    private var currentServerRow: some View {
        let server = store.config
        let status = store.status(for: server.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(server.color.color)
                    .frame(width: 10, height: 10)
                Text(server.displayName)
                    .font(.body.weight(.medium))
                Spacer()
                statusBadge(status)
            }

            Text(server.addressText)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)


            if !server.group.isEmpty {
                Text("分组: \(server.group)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func statusBadge(_ status: MetricsStore.HostStatus) -> some View {
        let text: String
        let color: Color
        switch status.state {
        case .online:
            text = "在线"
            color = .green
        case .checking:
            text = "检测中"
            color = .blue
        case .offline:
            text = "离线"
            color = .orange
        case .unknown:
            text = "未检测"
            color = .secondary
        }

        return Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
    }
}

/// 签名有效期倒序倒计时 (每分钟刷新)
struct SignatureRemainingRow: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            let text = SignatureInfo.remainingText()
            let expired = SignatureInfo.expirationDate().map { $0 < Date() } ?? false
            HStack {
                Text("签名有效期")
                Spacer()
                Text(text)
                    .foregroundStyle(expired ? .red : (isSoon() ? .orange : .secondary))
            }
        }
    }

    private func isSoon() -> Bool {
        guard let exp = SignatureInfo.expirationDate() else { return false }
        return exp.timeIntervalSinceNow < 86_400
    }
}

extension MetricsStore {
    func updateConfig(withPort port: Int) {
        var updated = config
        updated.port = max(1, min(port, 65_535))
        updateConfig(updated)
    }

    func updateConfig(withPolling seconds: Int) {
        var updated = config
        updated.pollingSeconds = max(3, min(seconds, 300))
        updateConfig(updated)
    }
}