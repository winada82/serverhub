import Foundation
import Combine

/// 全局状态: 多服务器配置、拉取监控数据、维护历史曲线、本地告警评估
@MainActor
final class MetricsStore: ObservableObject {

    struct HostStatus: Equatable {
        enum State: Equatable {
            case unknown
            case checking
            case online
            case offline
        }

        var state: State = .unknown
        var detail: String?
        var checkedAt: Date?
    }

    @Published var appConfig: AppConfig
    @Published var metrics: ServerMetrics?
    @Published var lastError: String?
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var cpuHistory: [Double] = []
    @Published var memHistory: [Double] = []
    @Published var ai: AIInfo?
    @Published var hostStatuses: [UUID: HostStatus] = [:]

    private var lastAIFetch = Date.distantPast
    @Published var alerts: [AlertRecord] = []
    /// 当前未处理的告警 (最近一条, 用于红色横幅)
    @Published var activeAlert: AlertRecord?

    private let client = APIClient()
    private var pollTask: Task<Void, Never>?
    private var lastAlertTime: [String: Date] = [:]   // 每类告警 10 分钟冷却

    var activeIndex: Int {
        if let id = appConfig.activeID,
           let idx = appConfig.servers.firstIndex(where: { $0.id == id }) {
            return idx
        }
        guard !appConfig.servers.isEmpty else { return 0 }
        return min(max(appConfig.activeIndex, 0), appConfig.servers.count - 1)
    }

    var config: ServerConfig {
        appConfig.servers[activeIndex]
    }

    var activeServer: ServerConfig? {
        appConfig.servers.indices.contains(activeIndex) ? appConfig.servers[activeIndex] : nil
    }

    init() {
        let loaded = ConfigStore.load().normalized()
        appConfig = loaded
        if loaded.activeID == nil {
            ConfigStore.save(appConfig)
        }
        alerts = AlertStore.load()
        activeAlert = alerts.first
        if !config.host.isEmpty {
            start()
        }
    }

    // MARK: 配置变更

    func updateConfig(_ newConfig: ServerConfig) {
        guard let idx = appConfig.servers.firstIndex(where: { $0.id == newConfig.id }) else { return }
        var updated = appConfig
        updated.servers[idx] = newConfig
        appConfig = updated
        ConfigStore.save(updated)

        if newConfig.id == appConfig.activeID {
            start()
        } else {
            Task { await checkServer(id: newConfig.id) }
        }
    }

    @discardableResult
    func addServer(name: String = "", host: String = "", port: Int = 9800,
                   useHTTPS: Bool = true, token: String = "") -> UUID {
        var updated = appConfig
        var server = ServerConfig()
        server.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "服务器 \(updated.servers.count + 1)"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        server.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        server.port = port
        server.useHTTPS = useHTTPS
        server.token = token
        updated.servers.append(server)
        updated.activeID = server.id
        updated.activeIndex = updated.servers.count - 1
        appConfig = updated
        ConfigStore.save(updated)
        resetTransientState()
        if !server.host.isEmpty { start() }
        return server.id
    }

    func upsertServer(_ server: ServerConfig) {
        var updated = appConfig
        let isNew = updated.servers.firstIndex(where: { $0.id == server.id }) == nil
        if let idx = updated.servers.firstIndex(where: { $0.id == server.id }) {
            updated.servers[idx] = server
            if updated.activeID == nil {
                updated.activeID = server.id
                updated.activeIndex = idx
            }
        } else {
            updated.servers.append(server)
            updated.activeID = server.id
            updated.activeIndex = updated.servers.count - 1
        }
        appConfig = updated
        ConfigStore.save(updated)

        let activeChanged = isNew || server.id == appConfig.activeID
        if activeChanged {
            resetTransientState()
            if !server.host.isEmpty { start() }
        }
        Task { await checkServer(id: server.id) }
    }

    func duplicateServer(id: UUID) {
        guard let idx = appConfig.servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = appConfig
        var copy = updated.servers[idx]
        copy.id = UUID()
        copy.name = copy.name + " 副本"
        copy.favorite = false
        copy.lastConnected = nil
        updated.servers.insert(copy, at: idx + 1)
        updated.activeID = copy.id
        updated.activeIndex = idx + 1
        appConfig = updated
        ConfigStore.save(updated)
        Task { await checkServer(id: copy.id) }
    }

    func removeServer(id: UUID) {
        guard appConfig.servers.count > 1,
              let idx = appConfig.servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = appConfig
        let wasActive = updated.servers[idx].id == updated.activeID
        updated.servers.remove(at: idx)
        let nextIndex = min(max(idx, 0), updated.servers.count - 1)
        updated.activeIndex = nextIndex
        updated.activeID = wasActive ? updated.servers[nextIndex].id : updated.activeID
        appConfig = updated
        ConfigStore.save(updated)
        hostStatuses[id] = nil
        if wasActive {
            resetTransientState()
            if !config.host.isEmpty { start() }
        }
    }

    func moveServer(id: UUID, by offset: Int) {
        guard let idx = appConfig.servers.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(idx + offset, 0), appConfig.servers.count - 1)
        guard target != idx else { return }
        var updated = appConfig
        let server = updated.servers.remove(at: idx)
        updated.servers.insert(server, at: target)
        updated.activeIndex = updated.servers.firstIndex(where: { $0.id == updated.activeID }) ?? updated.activeIndex
        appConfig = updated
        ConfigStore.save(updated)
    }

    func toggleFavorite(id: UUID) {
        guard let idx = appConfig.servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = appConfig
        updated.servers[idx].favorite.toggle()
        appConfig = updated
        ConfigStore.save(updated)
    }

    func selectServer(_ id: UUID) {
        guard appConfig.servers.contains(where: { $0.id == id }), id != appConfig.activeID else { return }
        var updated = appConfig
        updated.activeID = id
        updated.activeIndex = appConfig.servers.firstIndex(where: { $0.id == id }) ?? 0
        appConfig = updated
        ConfigStore.save(updated)
        resetTransientState()
        if !config.host.isEmpty { start() }
        Task { await checkServer(id: id) }
    }

    func selectServer(at index: Int) {
        guard appConfig.servers.indices.contains(index) else { return }
        selectServer(appConfig.servers[index].id)
    }

    func importServers(_ imported: [ServerConfig]) {
        guard !imported.isEmpty else { return }
        var updated = appConfig
        updated.servers = HostDataIO.merged(imported, into: updated.servers)
        if let id = updated.activeID, updated.servers.contains(where: { $0.id == id }) == false {
            updated.activeID = updated.servers.first?.id
            updated.activeIndex = 0
        }
        appConfig = updated
        ConfigStore.save(updated)
        Task { await checkAllServers() }
    }

    private func resetTransientState() {
        metrics = nil
        ai = nil
        cpuHistory = []
        memHistory = []
        lastUpdated = nil
        lastError = nil
        lastAIFetch = .distantPast
        pollTask?.cancel()
    }

    func dismissAlert() {
        activeAlert = nil
    }

    // MARK: 连接状态

    func status(for id: UUID) -> HostStatus {
        hostStatuses[id] ?? HostStatus()
    }

    func checkServer(id: UUID) async {
        guard let server = appConfig.servers.first(where: { $0.id == id }), !server.host.isEmpty else {
            hostStatuses[id] = HostStatus(state: .offline, detail: "未配置地址", checkedAt: .now)
            return
        }
        hostStatuses[id] = HostStatus(state: .checking, checkedAt: .now)
        do {
            let result = try await client.ping(config: server)
            hostStatuses[id] = HostStatus(
                state: .online,
                detail: result.hostname.map { "主机名 \($0)" } ?? "连接正常",
                checkedAt: .now
            )
            markConnected(id: id)
        } catch {
            hostStatuses[id] = HostStatus(state: .offline,
                                          detail: error.localizedDescription,
                                          checkedAt: .now)
        }
    }

    func checkAllServers() async {
        let ids = appConfig.servers.map { $0.id }
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask {
                    await self.checkServer(id: id)
                }
            }
        }
    }

    /// 测试指定配置 (用于主机编辑页, 不要求已保存)
    func ping(_ server: ServerConfig) async -> String {
        guard !server.host.isEmpty else { return "未配置地址" }
        do {
            let result = try await client.ping(config: server)
            return "连接成功 ✅" + (result.hostname.map { " (\($0))" } ?? "")
        } catch {
            return "连接失败 ❌ \(error.localizedDescription)"
        }
    }

    /// 测试直连 SSH (不经过 Agent 9800)
    func pingSSH(_ server: ServerConfig) async -> String {
        let host = server.sshHostOrDefault
        guard !host.isEmpty else { return "未配置 SSH 地址" }
        let info = SSHConnectionInfo(
            host: host,
            port: server.sshPort,
            username: server.sshUsername,
            password: server.sshPassword,
            privateKey: server.sshPrivateKey,
            pinnedHostKeys: server.sshPinnedHostKeys
        )
        let client = DirectSSHClient(info: info)
        do {
            try await client.connect()
            let result = try await client.exec(command: "echo __SERVERHUB_SSH_OK__ && hostname && pwd", cwd: nil)
            try? await Task.sleep(nanoseconds: 100_000_000)
            client.close()
            guard result.stdout.contains("__SERVERHUB_SSH_OK__") else {
                return "SSH 已连接, 但命令没有正常返回"
            }
            let hostname = result.cwd ?? ""
            return "SSH 连接成功 ✅ \(hostname.isEmpty ? host : hostname)"
        } catch {
            client.close()
            return "SSH 连接失败 ❌ \(error.localizedDescription)"
        }
    }

    private func markConnected(id: UUID) {
        guard let idx = appConfig.servers.firstIndex(where: { $0.id == id }) else { return }
        var updated = appConfig
        updated.servers[idx].lastConnected = .now
        appConfig = updated
        ConfigStore.save(updated)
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
        let serverID = config.id
        isLoading = true
        do {
            let result = try await client.fetchMetrics(config: config)
            applyMetrics(result)
            await refreshAI()
            lastError = nil
            hostStatuses[serverID] = HostStatus(state: .online, detail: "监控数据正常", checkedAt: .now)
            markConnected(id: serverID)
        } catch {
            let code = (error as? URLError)?.code
            if code == .appTransportSecurityRequiresSecureConnection, !config.useHTTPS {
                // ATS 拦截了明文 http (部分签名工具会丢失 ATS 白名单), 自动升级为 https 重试一次
                var app = appConfig
                if let idx = app.servers.firstIndex(where: { $0.id == serverID }) {
                    app.servers[idx].useHTTPS = true
                }
                appConfig = app
                ConfigStore.save(app)
                do {
                    let result = try await client.fetchMetrics(config: config)
                    applyMetrics(result)
                    lastError = nil
                    hostStatuses[serverID] = HostStatus(state: .online, detail: "监控数据正常", checkedAt: .now)
                    markConnected(id: serverID)
                } catch {
                    lastError = error.localizedDescription
                    hostStatuses[serverID] = HostStatus(state: .offline, detail: error.localizedDescription, checkedAt: .now)
                }
            } else {
                lastError = error.localizedDescription
                hostStatuses[serverID] = HostStatus(state: .offline, detail: error.localizedDescription, checkedAt: .now)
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

// MARK: - 多服务器导入导出

enum HostDataIO {
    struct ExportPayload: Codable {
        var version = 1
        var exportedAt = Date()
        var servers: [ServerConfig]
    }

    static func exportJSON() -> Data? {
        let payload = ExportPayload(servers: ConfigStore.load().servers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(payload)
    }

    static func importJSON(_ data: Data) -> [ServerConfig]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let payload = try? decoder.decode(ExportPayload.self, from: data), !payload.servers.isEmpty {
            return payload.servers
        }
        if let servers = try? decoder.decode([ServerConfig].self, from: data), !servers.isEmpty {
            return servers
        }
        return nil
    }

    static func merged(_ imported: [ServerConfig], into current: [ServerConfig]) -> [ServerConfig] {
        var result = current
        for var server in imported {
            server.id = UUID()
            server.lastConnected = nil
            let exists = result.contains(where: {
                $0.host == server.host && $0.port == server.port && $0.name == server.name
            })
            if exists {
                server.name = server.name + " 导入"
            }
            result.append(server)
        }
        return result
    }
}