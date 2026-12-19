import SwiftUI

/// 模块一: 服务器资源监控 (CPU / 内存 / 显卡 / 风扇 / 磁盘 / 网络)
/// Tab 页入口 (自带 NavigationStack)
struct MonitoringView: View {
    @EnvironmentObject var store: MetricsStore
    @State private var showHostSwitcher = false

    var body: some View {
        NavigationStack {
            MonitoringContent()
                .navigationTitle("资源监控")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            showHostSwitcher = true
                        } label: {
                            Image(systemName: "server.rack")
                        }
                        .accessibilityLabel("切换服务器")

                        Button {
                            Task { await store.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(store.isLoading)
                    }
                }
                .sheet(isPresented: $showHostSwitcher) {
                    HostManagerView(quickSwitch: true)
                        .environmentObject(store)
                }
        }
    }
}

/// 监控内容 (可被 Tab 页和模块页内嵌复用)
struct MonitoringContent: View {
    @EnvironmentObject var store: MetricsStore
    @EnvironmentObject var qb: QBittorrentStore

    var body: some View {
        Group {
            if store.config.host.isEmpty {
                ContentUnavailableView(
                    "未配置服务器",
                    systemImage: "server.rack",
                    description: Text("前往「设置」填写服务器地址和端口")
                )
            } else if let metrics = store.metrics {
                metricsContent(metrics)
                    .refreshable { await store.refresh() }
            } else if let error = store.lastError {
                ContentUnavailableView {
                    Label("连接失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { Task { await store.refresh() } }
                }
            } else {
                ProgressView("正在连接服务器…")
            }
        }
    }

    // MARK: 内容布局

    @ViewBuilder
    private func metricsContent(_ metrics: ServerMetrics) -> some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let alert = store.activeAlert {
                    alertBanner(alert)
                }
                headerCard(metrics)
                if let cpu = metrics.cpu { cpuCard(cpu) }
                if let memory = metrics.memory { memoryCard(memory) }
                ForEach(metrics.gpus.indices, id: \.self) { index in
                    gpuCard(metrics.gpus[index])
                }
                if !metrics.fans.isEmpty { fanCard(metrics.fans) }
                let disks = visibleDisks(metrics.disks)
                if !disks.isEmpty { diskCard(disks) }
                if let network = metrics.network { networkCard(network) }
                if qb.isLoggedIn, let transfer = qb.transfer {
                    qbSummaryCard(transfer)
                }
                let loadedModels = (store.ai?.compute ?? []).filter { $0.vramMB > 0 }
                if !loadedModels.isEmpty {
                    aiModelCard(loadedModels)
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
    }

    /// 过滤掉 /snap 挂载点 (agent 端也已过滤, 双保险)
    private func visibleDisks(_ disks: [DiskInfo]) -> [DiskInfo] {
        disks.filter { !($0.mount ?? "").hasPrefix("/snap") }
    }

    private func alertBanner(_ alert: AlertRecord) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 2) {
                Text("告警")
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(0.8))
                Text(alert.message)
                    .font(.caption)
                    .foregroundStyle(.white)
            }
            Spacer()
            Button {
                store.dismissAlert()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.red.opacity(0.85)))
    }

    private func headerCard(_ metrics: ServerMetrics) -> some View {
        MetricCard(title: metrics.hostname ?? store.config.name, systemImage: "server.rack") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if let uptime = metrics.uptime {
                        Text("已运行 \(Fmt.uptime(uptime))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let updated = store.lastUpdated {
                        Text("更新于 \(updated.formatted(date: .omitted, time: .standard))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
            }
        }
    }

    private func cpuCard(_ cpu: CPUInfo) -> some View {
        MetricCard(title: "CPU", systemImage: "cpu") {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "%.0f%%", cpu.usage))
                        .font(.system(size: 34, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.cyan)
                    Text("使用率")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let temp = cpu.tempC {
                        LabeledRow(icon: "thermometer", text: String(format: "%.0f°C", temp))
                    }
                    if let cores = cpu.cores {
                        LabeledRow(icon: "cpu", text: "\(cores) 核")
                    }
                    if let load = cpu.load, let first = load.first {
                        LabeledRow(icon: "gauge.with.dots.needle.bottom.50percent",
                                   text: String(format: "负载 %.2f", first))
                    }
                }
                Spacer()
            }
            UsageBar(value: cpu.usage / 100)
            if !store.cpuHistory.isEmpty {
                TrendChart(data: store.cpuHistory, color: .cyan)
            }
        }
    }

    private func memoryCard(_ memory: MemoryInfo) -> some View {
        let ratio = memory.total > 0 ? Double(memory.used) / Double(memory.total) : 0
        return MetricCard(title: "内存", systemImage: "memorychip") {
            HStack {
                Text("\(Fmt.bytes(memory.used)) / \(Fmt.bytes(memory.total))")
                    .font(.title3.bold())
                    .monospacedDigit()
                Spacer()
                Text(String(format: "%.0f%%", ratio * 100))
                    .font(.title3.bold())
                    .foregroundStyle(UsageBar.color(for: ratio))
            }
            if let swapTotal = memory.swapTotal, swapTotal > 0,
               let swapUsed = memory.swapUsed {
                Text("交换分区: \(Fmt.bytes(swapUsed)) / \(Fmt.bytes(swapTotal))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            UsageBar(value: ratio)
            if !store.memHistory.isEmpty {
                TrendChart(data: store.memHistory, color: .green)
            }
        }
    }

    private func gpuCard(_ gpu: GPUInfo) -> some View {
        MetricCard(title: gpu.name, systemImage: "display") {
            HStack(spacing: 24) {
                statColumn(title: "利用率",
                           value: String(format: "%.0f%%", gpu.utilization ?? 0))
                if let temp = gpu.tempC {
                    statColumn(title: "温度", value: String(format: "%.0f°C", temp))
                }
                if let fan = gpu.fanPct {
                    statColumn(title: "风扇", value: String(format: "%.0f%%", fan))
                }
                Spacer()
            }
            if let memUsed = gpu.memUsed, let memTotal = gpu.memTotal, memTotal > 0 {
                Text("显存 \(Fmt.bytes(memUsed)) / \(Fmt.bytes(memTotal))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                UsageBar(value: Double(memUsed) / Double(memTotal))
            }
            Spacer(minLength: 0)
        }
    }

    private func fanCard(_ fans: [FanInfo]) -> some View {
        MetricCard(title: "风扇", systemImage: "fanblades") {
            ForEach(fans.indices, id: \.self) { index in
                HStack {
                    Text(fans[index].name)
                        .font(.subheadline)
                    Spacer()
                    Text(String(format: "%.0f RPM", fans[index].rpm))
                        .font(.subheadline.bold())
                        .monospacedDigit()
                }
            }
        }
    }

    private func diskCard(_ disks: [DiskInfo]) -> some View {
        MetricCard(title: "磁盘", systemImage: "internaldrive") {
            ForEach(disks.indices, id: \.self) { index in
                let disk = disks[index]
                let ratio: Double = {
                    if let total = disk.total, total > 0 {
                        return Double(disk.used ?? 0) / Double(total)
                    }
                    return 0
                }()
                VStack(spacing: 4) {
                    HStack {
                        Text(disk.mount ?? disk.name)
                            .font(.subheadline)
                        Spacer()
                        Text("\(Fmt.bytes(disk.used ?? 0)) / \(Fmt.bytes(disk.total ?? 0))")
                            .font(.caption)
                            .monospacedDigit()
                        if let temp = disk.tempC {
                            Text(String(format: "%.0f°C", temp))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    UsageBar(value: ratio)
                }
            }
        }
    }

    private func networkCard(_ network: NetworkInfo) -> some View {
        MetricCard(title: "网络", systemImage: "network") {
            HStack(spacing: 32) {
                statColumn(title: "下载", value: Fmt.rate(network.rxBytesPerSec))
                statColumn(title: "上传", value: Fmt.rate(network.txBytesPerSec))
            }
            Spacer(minLength: 0)
        }
    }

    private func qbSummaryCard(_ transfer: QBTransferInfo) -> some View {
        MetricCard(title: "qBittorrent", systemImage: "arrow.down.circle") {
            HStack(spacing: 32) {
                statColumn(title: "下载速度", value: Fmt.rate(transfer.dlInfoSpeed))
                statColumn(title: "上传速度", value: Fmt.rate(transfer.upInfoSpeed))
                Spacer()
            }
            HStack(spacing: 24) {
                LabeledRow(icon: "square.and.arrow.down", text: "下载 \(qb.downloadingCount) 个")
                LabeledRow(icon: "square.and.arrow.up", text: "做种 \(qb.seedingCount) 个")
                LabeledRow(icon: "exclamationmark.triangle", text: "错误 \(qb.errorCount) 个")
            }
            Spacer(minLength: 0)
        }
    }

    /// 显存载入的 AI 模型卡片
    private func aiModelCard(_ entries: [AIComputeEntry]) -> some View {
        MetricCard(title: "AI 模型", systemImage: "brain.filled.head.profile") {
            ForEach(entries) { entry in
                HStack(spacing: 10) {
                    Image(systemName: "cpu")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        let model = entry.model ?? ""
                        Text(model.isEmpty
                             ? ((entry.name ?? "").isEmpty ? "未知进程" : (entry.name ?? ""))
                             : model)
                            .font(.subheadline)
                            .lineLimit(1)
                        if !model.isEmpty {
                            Text(entry.type.isEmpty ? "PID \(entry.pid)" : "\(entry.type) · PID \(entry.pid)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text(String(format: "%.1f GB", Double(entry.vramMB) / 1024))
                        .font(.headline)
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                }
                .padding(.vertical, 2)
            }
            Spacer(minLength: 0)
        }
    }

    private func statColumn(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.bold())
                .monospacedDigit()
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
