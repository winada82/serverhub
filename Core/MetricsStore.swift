import Foundation
import Combine

/// 全局状态: 多服务器配置、拉取监控数据、维护历史曲线、本地告警评估
@MainActor
final class MetricsStore: ObservableObject {

    @Published var appConfig: AppConfig
    @Published var metrics: ServerMetrics?
    @Published var lastError: String?
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var cpuHistory: [Double] = []
    @Published var memHistory: [Double] = []
    @Published var ai: AIInfo?
    private var lastAIFetch = Date.distantPast
    @Published var alerts: [AlertRecord] = []
    /// 当前未处理的告警 (最近一条, 用于红色横幅)
    @Published var activeAlert: AlertRecord?

    private let client = APIClient()
    private var pollTask: Task<Void, Never>?
    private var lastAlertTime: [String: Date] = [:]   // 每类告警 10 分钟冷却

    var config: ServerConfig {
        appConfig.servers[min(max(appConfig.activeIndex, 0), appConfig.servers.count - 1)]
    }

    init() {
        appConfig = ConfigStore.load()
        alerts = AlertStore.load()
        activeAlert = alerts.first
        if !config.host.isEmpty {
            start()
        }
    }

    // MARK: 配置变更

    func updateConfig(_ newConfig: ServerConfig) {
        var updated = appConfig
        updated.servers[min(max(updated.activeIndex, 0), updated.servers.count - 1)] = newConfig
        appConfig = updated
        ConfigStore.save(updated)
        start()
    }

    func addServer() {
        var updated = appConfig
        updated.servers.append(ServerConfig(name: "服务器 \(updated.servers.count + 1)"))
        updated.activeIndex = updated.servers.count - 1
        appConfig = updated
        ConfigStore.save(updated)
        metrics = nil
        ai = nil
        cpuHistory = []
        memHistory = []
        start()
    }

    func removeServer(at index: Int) {
        guard appConfig.servers.count > 1, appConfig.servers.indices.contains(index) else { return }
        var updated = appConfig
        updated.servers.remove(at: index)
        updated.activeIndex = min(updated.activeIndex, updated.servers.count - 1)
        appConfig = updated
        ConfigStore.save(updated)
        metrics = nil
        ai = nil
        cpuHistory = []
        memHistory = []
        start()
    }

    func selectServer(_ index: Int) {
        guard appConfig.servers.indices.contains(index), index != appConfig.activeIndex else { return }
        var updated = appConfig
        updated.activeIndex = index
        appConfig = updated
        ConfigStore.save(updated)
        metrics = nil
        ai = nil
        cpuHistory = []
        memHistory = []
        start()
    }

    func dismissAlert() {
        activeAlert = nil
    }

    // MARK: 轮询

    func start() {
        pollTask?.cancel()
        guard !config.host.isEmpty else { return }

        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refresh()
                let delayNanos = UInt64(max(self.config.pollingSeconds, 3)) * 1_000_000_000
                try? await Task.sleep(nanoseconds: delayNanos)
            }
        }
    }

    func refresh() async {
        guard !config.host.isEmpty else { return }
        isLoading = true
        do {
            let result = try await client.fetchMetrics(config: config)
            applyMetrics(result)
            await refreshAI()
            lastError = nil
        } catch {
            let code = (error as? URLError)?.code
            if code == .appTransportSecurityRequiresSecureConnection, !config.useHTTPS {
                // ATS 拦截了明文 http (部分签名工具会丢失 ATS 白名单), 自动升级为 https 重试一次
                var app = appConfig
                app.servers[app.activeIndex].useHTTPS = true
                appConfig = app
                ConfigStore.save(app)
                do {
                    let result = try await client.fetchMetrics(config: config)
                    applyMetrics(result)
                    lastError = nil
                } catch {
                    lastError = error.localizedDescription
                }
            } else {
                lastError = error.localizedDescription
            }
        }
        isLoading = false
    }

    /// AI 显存模型信息 (nvidia-smi 较重, 每 30 秒刷新一次)
    func refreshAI() async {
        guard !config.host.isEmpty else { return }
        guard Date().timeIntervalSince(lastAIFetch) >= 25 else { return }
        lastAIFetch = .now
        ai = try? await client.fetchAI(config: config)
    }

    private func applyMetrics(_ result: ServerMetrics) {
        metrics = result
        lastUpdated = .now
        if let usage = result.cpu?.usage {
            cpuHistory.append(usage)
            if cpuHistory.count > 120 { cpuHistory.removeFirst(cpuHistory.count - 120) }
        }
        if let memory = result.memory, memory.total > 0 {
            let pct = Double(memory.used) / Double(memory.total) * 100
            memHistory.append(pct)
            if memHistory.count > 120 { memHistory.removeFirst(memHistory.count - 120) }
        }
        evaluateAlerts(result)
    }

    // MARK: 本地告警评估

    private func evaluateAlerts(_ result: ServerMetrics) {
        let cfg = config
        var messages: [String] = []

        if cfg.alertCPU > 0, let usage = result.cpu?.usage, usage >= Double(cfg.alertCPU) {
            messages.append(String(format: "CPU 使用率 %.0f%% (阈值 %d%%)", usage, cfg.alertCPU))
        }
        if cfg.alertMem > 0, let memory = result.memory, memory.total > 0 {
            let pct = Double(memory.used) / Double(memory.total) * 100
            if pct >= Double(cfg.alertMem) {
                messages.append(String(format: "内存使用率 %.0f%% (阈值 %d%%)", pct, cfg.alertMem))
            }
        }
        if cfg.alertGPUTemp > 0 {
            for gpu in result.gpus {
                if let temp = gpu.tempC, temp >= Double(cfg.alertGPUTemp) {
                    messages.append(String(format: "%@ 温度 %.0f°C (阈值 %d°C)", gpu.name, temp, cfg.alertGPUTemp))
                    break
                }
            }
        }
        if cfg.alertDisk > 0 {
            for disk in result.disks {
                if let total = disk.total, total > 0 {
                    let pct = Double(disk.used ?? 0) / Double(total) * 100
                    if pct >= Double(cfg.alertDisk) {
                        messages.append(String(format: "磁盘 %@ 使用率 %.0f%% (阈值 %d%%)", disk.mount ?? disk.name, pct, cfg.alertDisk))
                        break
                    }
                }
            }
        }

        guard !messages.isEmpty else { return }
        let message = messages.joined(separator: "\n")
        let now = Date()
        // 10 分钟冷却, 避免重复刷屏
        if let last = lastAlertTime["global"], now.timeIntervalSince(last) < 600 { return }
        lastAlertTime["global"] = now

        let record = AlertRecord(time: now, message: "[\(cfg.name)] \(message)")
        AlertStore.append(record)
        alerts = AlertStore.load()
        activeAlert = record
    }
}
