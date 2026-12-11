import SwiftUI

/// 模块: 硬件健康 (功耗 / 温度 / 电源 / 磁盘 SMART / 证书 / 探活 / 系统更新 / Top 进程 / AI 模型)
struct HardwareHealthView: View {
    @EnvironmentObject var store: MetricsStore
    @StateObject private var hw = HardwareStore()
    @State private var topMode = "cpu"
    @State private var confirmPower = "status"
    @State private var showPowerConfirm = false

    var body: some View {
        List {
            if store.config.host.isEmpty {
                Section {
                    Text("未配置服务器, 请先前往「设置」填写地址")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                if let error = hw.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button("重试") { Task { await hw.loadAll(config: store.config) } }
                            .font(.caption)
                    }
                }
                if hw.isLoading && hw.hardware == nil {
                    Section {
                        HStack {
                            ProgressView()
                            Text("正在采集硬件数据 (首次 SMART 采集约需半分钟)…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                powerTempSection
                smartSection
                certSection
                probeSection
                updateSection
                topSection
                aiModelSection
                selSection
            }
        }
        .navigationTitle("硬件健康")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await hw.loadAll(config: store.config) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(hw.isLoading)
            }
        }
        .task { await hw.loadAll(config: store.config) }
        .refreshable { await hw.loadAll(config: store.config) }
        .confirmationDialog("确认电源操作", isPresented: $showPowerConfirm, titleVisibility: .visible) {
            Button(confirmPower == "off" ? "关机" : "强制重启") {
                Task { await hw.power(confirmPower, config: store.config) }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text(confirmPower == "off"
                 ? "服务器将关机, 之后可随时从这里远程开机。"
                 : "服务器将强制重启, 所有服务会中断约一分钟。")
        }
    }

    // MARK: 电源与温度

    private var powerTempSection: some View {
        Section {
            if let info = hw.hardware, info.available {
                if let watts = info.powerW {
                    HStack {
                        Label("整机功耗", systemImage: "bolt.fill")
                        Spacer()
                        Text(String(format: "%.0f W", watts))
                            .font(.headline)
                            .monospacedDigit()
                            .foregroundStyle(.orange)
                    }
                }
                ForEach(Array(info.temps.enumerated()), id: \.offset) { idx, item in
                    HStack {
                        Label(tempLabel(item.name, all: info.temps.map { $0.name }, idx: idx),
                              systemImage: "thermometer.medium")
                        Spacer()
                        Text(String(format: "%.0f°C", item.c))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(item.c >= 75 ? .red : .primary)
                    }
                }
                ForEach(info.psu.indices, id: \.self) { i in
                    let p = info.psu[i]
                    HStack {
                        Label(p.name, systemImage: "powerplug.fill")
                        Spacer()
                        Text(psuText(p))
                            .font(.caption)
                            .foregroundStyle(p.status == "ok" ? .green : .secondary)
                    }
                }
            } else if hw.hardware == nil {
                HStack {
                    ProgressView()
                    Text("读取 IPMI 传感器…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("IPMI 传感器不可用 (需要 /dev/ipmi0 和 ipmitool)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                powerButton("状态", "status", icon: "questionmark.circle")
                powerButton("重启", "cycle", icon: "arrow.triangle.2.circlepath")
                powerButton("关机", "off", icon: "power")
            }
            .padding(.vertical, 4)
            if let msg = hw.powerMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("电源与温度")
        } footer: {
            Text("数据来源 iDRAC/IPMI; 功耗与温度约每分钟刷新")
        }
    }

    private func powerButton(_ title: String, _ action: String, icon: String) -> some View {
        Button {
            if action == "off" || action == "cycle" {
                confirmPower = action
                showPowerConfirm = true
            } else {
                Task { await hw.power(action, config: store.config) }
            }
        } label: {
            Label(title, systemImage: icon)
                .font(.caption)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func tempLabel(_ name: String, all: [String], idx: Int) -> String {
        switch name {
        case "Inlet Temp": return "进风口温度"
        case "Exhaust Temp": return "出风口温度"
        default:
            let prior = idx > 0 ? all[0..<idx].filter { $0 == name }.count : 0
            let total = all.filter { $0 == name }.count
            if total > 1 { return "CPU 温度 \(prior + 1)" }
            return "CPU 温度"
        }
    }

    private func psuText(_ p: PSUItem) -> String {
        if p.name == "电源冗余" {
            switch p.reading {
            case "Fully Redundant": return "完全冗余"
            case "Redundancy Lost": return "冗余丢失"
            default: return p.status == "ns" ? "未知" : p.reading
            }
        }
        switch p.reading {
        case "Presence detected": return "在位 · 正常"
        case "Disabled": return "未安装 / 禁用"
        case "Failure detected": return "故障"
        default: return p.status == "ns" ? "未知" : p.reading
        }
    }

    // MARK: 磁盘健康

    private var smartSection: some View {
        Section {
            if hw.smart.isEmpty {
                Text(hw.isLoading ? "采集中…" : "暂无磁盘 SMART 数据")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(hw.smart) { disk in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(disk.dev)
                            .font(.subheadline.bold())
                        if disk.healthOK == true {
                            badge("正常", .green)
                        } else if disk.healthOK == false {
                            badge("警告", .red)
                        }
                        Spacer()
                        if let temp = disk.tempC {
                            Text(String(format: "%.0f°C", temp))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(temp >= 60 ? .red : .secondary)
                        }
                    }
                    if !disk.model.isEmpty {
                        Text(disk.model)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 14) {
                        if let hours = disk.powerOnHours {
                            Label(String(format: "通电 %.0f 天", hours / 24), systemImage: "clock")
                        }
                        if let life = disk.lifeUsedPct {
                            Label("寿命已用 \(life)%", systemImage: "battery.25")
                                .foregroundStyle(life >= 90 ? .red : (life >= 70 ? .orange : .secondary))
                        }
                        if let realloc = disk.reallocated, realloc > 0 {
                            Label("重映射 \(realloc)", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("磁盘健康 (SMART)")
        } footer: {
            Text("每 30 分钟采集一次; 健康失败 / 寿命超 90% / 出现重映射扇区时会推送告警")
        }
    }

    // MARK: 证书

    private var uniqueCerts: [CertInfo] {
        var best: [String: CertInfo] = [:]
        for cert in hw.certs {
            if let old = best[cert.name], old.daysLeft <= cert.daysLeft { continue }
            best[cert.name] = cert
        }
        return best.values.sorted { $0.daysLeft < $1.daysLeft }
    }

    private var certSection: some View {
        Section {
            if uniqueCerts.isEmpty {
                Text(hw.isLoading ? "读取中…" : "未找到证书文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(uniqueCerts) { cert in
                HStack {
                    Label(cert.name, systemImage: "lock.shield")
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Text("\(cert.daysLeft) 天")
                        .font(.caption.bold())
                        .foregroundStyle(cert.daysLeft <= 15 ? .red : (cert.daysLeft <= 45 ? .orange : .green))
                }
            }
        } header: {
            Text("HTTPS 证书")
        } footer: {
            Text("剩余不足 15 天时通过 Bark 推送提醒")
        }
    }

    // MARK: 探活

    private var probeSection: some View {
        Section {
            if hw.probes.isEmpty {
                Text(hw.isLoading ? "探测中…" : "未配置探活目标 (服务器 /opt/serverhub/probes.json)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(hw.probes) { probe in
                HStack(spacing: 10) {
                    Image(systemName: probe.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(probe.ok ? .green : .red)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(probe.name)
                            .font(.subheadline)
                        Text(probe.url)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if probe.ok {
                        if let ms = probe.ms {
                            Text("\(ms) ms")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(probe.error.isEmpty ? "HTTP \(probe.code.map(String.init) ?? "?")" : probe.error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }
                }
            }
        } header: {
            Text("服务探活")
        } footer: {
            Text("约每分钟探测一次; 5xx 或连接失败视为异常")
        }
    }

    // MARK: 系统更新

    private var updateSection: some View {
        Section {
            if let info = hw.updates {
                HStack {
                    Label("待更新软件包", systemImage: "arrow.down.app")
                    Spacer()
                    Text("\(info.count) 个")
                        .font(.headline)
                        .foregroundStyle(info.count > 0 ? .orange : .green)
                }
                if info.rebootRequired {
                    Label("系统建议重启 (有内核/关键库更新)", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if !info.packages.isEmpty {
                    DisclosureGroup("软件包列表") {
                        ForEach(info.packages, id: \.self) { pkg in
                            Text(pkg)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                }
            } else {
                Text(hw.isLoading ? "查询中… (apt 查询较慢, 每小时一次)" : "暂无数据")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("系统更新")
        }
    }

    // MARK: Top 进程

    private var topSection: some View {
        Section {
            Picker("Top 进程", selection: $topMode) {
                Text("按 CPU").tag("cpu")
                Text("按内存").tag("mem")
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            let list = topMode == "cpu" ? (hw.top?.cpu ?? []) : (hw.top?.mem ?? [])
            if list.isEmpty {
                Text(hw.isLoading ? "统计中…" : "暂无数据")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(list) { proc in
                HStack {
                    Text(proc.name.isEmpty ? "PID \(proc.pid)" : proc.name)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    if topMode == "cpu" {
                        Text(String(format: "%.1f%%", proc.cpu))
                            .font(.caption)
                            .monospacedDigit()
                    } else {
                        Text(Fmt.bytes(Int64(proc.memMB) * 1048576))
                            .font(.caption)
                            .monospacedDigit()
                    }
                }
            }
        } header: {
            Text("进程排行 Top 10")
        }
    }

    // MARK: AI 模型 (llama-swap)

    private var aiModelSection: some View {
        Section {
            if let info = hw.aiModels, info.available {
                ForEach(info.models) { model in
                    HStack {
                        Text(model.modelID)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if model.loaded {
                            badge("已载入", .green)
                        }
                    }
                }
            } else {
                Text(hw.aiModels?.error.isEmpty == false
                     ? (hw.aiModels?.error ?? "llama-swap 未响应")
                     : "未检测到 llama-swap (端口 8092)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("llama-swap 模型")
        } footer: {
            Text("来自 llama-swap /v1/models; 已载入 = 当前占用显存")
        }
    }

    // MARK: 硬件事件日志

    private var selSection: some View {
        Section {
            if hw.sel.isEmpty {
                Text(hw.isLoading ? "读取中…" : "暂无硬件事件记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(hw.sel.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("硬件事件日志 (SEL)")
        } footer: {
            Text("iDRAC 系统事件日志 (最近 40 条); 内存 ECC 错误、风扇故障、电源异常都会记录在这里")
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }
}