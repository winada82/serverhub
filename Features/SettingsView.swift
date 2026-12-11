import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: MetricsStore
    @State private var testMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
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
                    LabeledContent("版本", value: "1.0.0")
                    LabeledContent("签名", value: "免费 Apple ID (7 天有效)")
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
