import SwiftUI
import Charts

/// 模块一: 服务器资源监控 (CPU / 内存 / 显卡 / 风扇 / 磁盘 / 网络)
struct MonitoringView: View {
    @EnvironmentObject var store: MetricsStore

    var body: some View {
        NavigationStack {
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
            .navigationTitle("资源监控")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.isLoading)
                }
            }
        }
    }

    // MARK: 内容布局

    @ViewBuilder
    private func metricsContent(_ metrics: ServerMetrics) -> some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                headerCard(metrics)
                if let cpu = metrics.cpu { cpuCard(cpu) }
                if let memory = metrics.memory { memoryCard(memory) }
                ForEach(metrics.gpus.indices, id: \.self) { index in
                    gpuCard(metrics.gpus[index])
                }
                if !metrics.fans.isEmpty { fanCard(metrics.fans) }
                if !metrics.disks.isEmpty { diskCard(metrics.disks) }
                if let network = metrics.network { networkCard(network) }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .background(Color(.systemGroupedBackground))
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
                cpuChart
            }
        }
    }

    private var cpuChart: some View {
        Chart {
            ForEach(Array(store.cpuHistory.enumerated()), id: \.offset) { item in
                LineMark(x: .value("样本", item.offset),
                         y: .value("CPU %", item.element))
                    .interpolationMethod(.catmullRom)
            }
        }
        .chartYScale(domain: 0...100)
        .frame(height: 70)
    }

    private func memoryCard(_ memory: MemoryInfo) -> some View {
        MetricCard(title: "内存", systemImage: "memorychip") {
            let ratio = memory.total > 0 ? Double(memory.used) / Double(memory.total) : 0
            HStack {
                Text("\(Fmt.bytes(memory.used)) / \(Fmt.bytes(memory.total))")
                    .font(.subheadline)
                Spacer()
                Text(String(format: "%.0f%%", ratio * 100))
                    .font(.subheadline.bold())
            }
            UsageBar(value: ratio)
            if let swapTotal = memory.swapTotal, swapTotal > 0, let swapUsed = memory.swapUsed {
                Text("交换分区: \(Fmt.bytes(swapUsed)) / \(Fmt.bytes(swapTotal))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func gpuCard(_ gpu: GPUInfo) -> some View {
        MetricCard(title: gpu.name, systemImage: "display") {
            HStack(spacing: 24) {
                statColumn(title: "利用率",
                           value: gpu.utilization.map { String(format: "%.0f%%", $0) } ?? "—")
                if let temp = gpu.tempC {
                    statColumn(title: "温度", value: String(format: "%.0f°C", temp))
                }
                if let fan = gpu.fanPct {
                    statColumn(title: "风扇", value: String(format: "%.0f%%", fan))
                }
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
