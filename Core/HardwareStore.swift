import Foundation

/// 硬件健康数据: 功耗/温度/电源/SMART/证书/探活/更新/Top进程/AI模型
@MainActor
final class HardwareStore: ObservableObject {
    @Published var hardware: HardwareInfo?
    @Published var sel: [String] = []
    @Published var smart: [SmartDisk] = []
    @Published var certs: [CertInfo] = []
    @Published var probes: [ProbeResult] = []
    @Published var updates: UpdateInfo?
    @Published var top: TopInfo?
    @Published var aiModels: AIModelsInfo?
    @Published var lastError: String?
    @Published var isLoading = false
    @Published var powerMessage: String?

    private let client = APIClient()

    func loadAll(config: ServerConfig) async {
        guard !config.host.isEmpty else { return }
        isLoading = true
        async let hw = try? await client.fetchHardware(config: config)
        async let sm = try? await client.fetchSmart(config: config)
        async let ct = try? await client.fetchCerts(config: config)
        async let pb = try? await client.fetchProbes(config: config)
        async let up = try? await client.fetchUpdates(config: config)
        async let tp = try? await client.fetchTop(config: config)
        async let am = try? await client.fetchAIModels(config: config)
        async let ev = try? await client.fetchSEL(config: config)
        let (a, b, c, d, e, f, g, h) = await (hw, sm, ct, pb, up, tp, am, ev)
        hardware = a
        smart = b ?? []
        certs = c ?? []
        probes = d ?? []
        updates = e
        top = f
        aiModels = g
        sel = h ?? []
        let allNil = (a == nil) && (b == nil) && (c == nil) && (d == nil)
        lastError = allNil ? "无法连接服务器或数据获取失败" : nil
        isLoading = false
    }

    func loadSlow(config: ServerConfig) async {
        // SEL / SMART 首轮采集较慢, 单独刷新
        sel = (try? await client.fetchSEL(config: config)) ?? sel
        smart = (try? await client.fetchSmart(config: config)) ?? smart
    }

    func power(_ action: String, config: ServerConfig) async {
        powerMessage = nil
        do {
            let r = try await client.postPower(config: config, action: action)
            powerMessage = r.message
        } catch {
            powerMessage = error.localizedDescription
        }
    }
}
