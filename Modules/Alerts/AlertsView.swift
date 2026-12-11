import SwiftUI

/// 模块: 告警中心 (历史记录 + 阈值配置入口)
struct AlertsView: View {
    @EnvironmentObject var store: MetricsStore

    var body: some View {
        List {
            Section {
                NavigationLink {
                    AlertSettingsView()
                } label: {
                    Label("告警阈值设置", systemImage: "slider.horizontal.3")
                }
            } footer: {
                Text("阈值在「设置 → 告警」中按服务器配置; 服务器上 Agent 也会按 /opt/serverhub/alerts.json 独立监控并通过 Bark 推送")
            }

            Section {
                if store.alerts.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "bell.slash")
                                .font(.title)
                                .foregroundStyle(.secondary)
                            Text("暂无告警记录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        Spacer()
                    }
                } else {
                    ForEach(store.alerts) { record in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.time.formatted(date: .numeric, time: .standard))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(record.message)
                                .font(.caption)
                        }
                        .padding(.vertical, 2)
                    }
                    .onDelete { indices in
                        var records = store.alerts
                        records.remove(atOffsets: indices)
                        if let data = try? JSONEncoder().encode(records) {
                            UserDefaults.standard.set(data, forKey: "serverhub.alerts")
                            store.alerts = records
                        }
                    }
                }
            } header: {
                HStack {
                    Text("历史记录")
                    Spacer()
                    if !store.alerts.isEmpty {
                        Button("清空") {
                            AlertStore.clear()
                            store.alerts = []
                            store.dismissAlert()
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("告警通知")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 告警阈值编辑 (当前服务器)
struct AlertSettingsView: View {
    @EnvironmentObject var store: MetricsStore
    @State private var cpuText = ""
    @State private var memText = ""
    @State private var gpuTempText = ""
    @State private var diskText = ""
    @State private var barkText = ""

    var body: some View {
        Form {
            Section("阈值 (0 = 不启用)") {
                thresholdField("CPU 使用率 %", text: $cpuText)
                thresholdField("内存使用率 %", text: $memText)
                thresholdField("显卡温度 °C", text: $gpuTempText)
                thresholdField("磁盘使用率 %", text: $diskText)
            }
            Section {
                TextField("Bark 推送 URL (可选)", text: $barkText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("推送")
            } footer: {
                Text("填写 Bark App 的设备 Key 地址, 例如 https://api.day.app/你的key")
            }
            Section {
                Button("保存") {
                    save()
                }
            }
        }
        .navigationTitle("告警设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
    }

    private func thresholdField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", text: text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
        }
    }

    private func load() {
        let c = store.config
        cpuText = c.alertCPU > 0 ? String(c.alertCPU) : ""
        memText = c.alertMem > 0 ? String(c.alertMem) : ""
        gpuTempText = c.alertGPUTemp > 0 ? String(c.alertGPUTemp) : ""
        diskText = c.alertDisk > 0 ? String(c.alertDisk) : ""
        barkText = c.barkURL
    }

    private func save() {
        var updated = store.config
        updated.alertCPU = Int(cpuText) ?? 0
        updated.alertMem = Int(memText) ?? 0
        updated.alertGPUTemp = Int(gpuTempText) ?? 0
        updated.alertDisk = Int(diskText) ?? 0
        updated.barkURL = barkText.trimmingCharacters(in: .whitespacesAndNewlines)
        store.updateConfig(updated)
    }
}
