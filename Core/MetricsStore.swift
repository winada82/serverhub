import Foundation
import Combine

/// 全局状态: 持有配置、拉取监控数据、维护 CPU 历史曲线
@MainActor
final class MetricsStore: ObservableObject {

    @Published var config: ServerConfig
    @Published var metrics: ServerMetrics?
    @Published var lastError: String?
    @Published var isLoading = false
    @Published var lastUpdated: Date?
    @Published var cpuHistory: [Double] = []

    private let client = APIClient()
    private var pollTask: Task<Void, Never>?

    init() {
        config = ConfigStore.load()
        if !config.host.isEmpty {
            start()
        }
    }

    // MARK: 配置变更

    func updateConfig(_ newConfig: ServerConfig) {
        config = newConfig
        ConfigStore.save(newConfig)
        start()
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
            metrics = result
            lastError = nil
            lastUpdated = .now
            if let usage = result.cpu?.usage {
                cpuHistory.append(usage)
                if cpuHistory.count > 120 {
                    cpuHistory.removeFirst(cpuHistory.count - 120)
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
        isLoading = false
    }
}
