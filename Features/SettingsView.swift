import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: MetricsStore
    @State private var testMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    if store.appConfig.servers.count > 1 {
                        Picker("当前服务器", selection: Binding(
                            get: { store.appConfig.activeIndex },
                            set: { store.selectServer($0) }
                        )) {
                            ForEach(store.appConfig.servers.indices, id: \.self) { index in
                                Text(store.appConfig.servers[index].name).tag(index)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    TextField("名称", text: binding(\.name))
                    TextField("地址 (IP 或域名)", text: binding(\.host))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", text: Binding(
                        get: { String(store.config.port) },
                        set: { store.updateConfig(withPort: Int($0) ?? store.config.port) }
                    ))
                    .keyboardType(.numberPad)
                    SecureField("Token (可选)", text: binding(\.token))
                    Toggle("使用 HTTPS", isOn: Binding(
                        get: { store.config.useHTTPS },
                        set: { newValue in
                            var updated = store.config
                            updated.useHTTPS = newValue
                            store.updateConfig(updated)
                        }
                    ))

                    if store.appConfig.servers.count > 1 {
                        Button(role: .destructive) {
                            store.removeServer(at: store.appConfig.activeIndex)
                        } label: {
                            Label("删除当前服务器", systemImage: "trash")
                        }
                    }
                }

                Section {
                    Button {
                        store.addServer()
                    } label: {
                        Label("添加服务器", systemImage: "plus.circle.fill")
                    }
                } footer: {
                    Text("支持多台服务器, 各模块操作当前选中的服务器")
                }

                Section {
                    Stepper(value: Binding(
                        get: { store.config.pollingSeconds },
                        set: { store.updateConfig(withPolling: $0) }
                    ), in: 3...300) {
                        HStack {
                            Text("轮询间隔")
                            Spacer()
                            Text("\(store.config.pollingSeconds) 秒")
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("App 每隔此时间向服务器拉取一次监控数据")
                }

                Section {
                    Button("测试连接") {
                        Task {
                            await store.refresh()
                            testMessage = store.lastError ?? "连接成功 ✅"
                        }
                    }
                } footer: {
                    Text("地址填运行监控 Agent 的那台机器, 默认端口 9800")
                }

                Section("关于") {
                    LabeledContent("版本", value: "1.1.0")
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

    private func binding(_ keyPath: WritableKeyPath<ServerConfig, String>) -> Binding<String> {
        Binding(
            get: { store.config[keyPath: keyPath] },
            set: { newValue in
                var updated = store.config
                updated[keyPath: keyPath] = newValue
                store.updateConfig(updated)
            }
        )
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
