import Foundation

// MARK: - 服务器配置

struct ServerConfig: Codable, Equatable {
    var name: String = "我的服务器"
    var host: String = ""          // IP 或域名
    var port: Int = 9800
    var token: String = ""         // 可选, 与 Agent 端 SERVERHUB_TOKEN 一致
    var pollingSeconds: Int = 10   // 轮询间隔 (3~300)
    var useHTTPS: Bool = false     // 走 nginx HTTPS 反代时打开
}

enum ConfigStore {
    private static let key = "serverhub.serverConfig"

    static func load() -> ServerConfig {
        guard let data = UserDefaults.standard.data(forKey: key),
              let config = try? JSONDecoder().decode(ServerConfig.self, from: data) else {
            return ServerConfig()
        }
        return config
    }

    static func save(_ config: ServerConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

// MARK: - 监控数据模型 (与 agent/monitor_agent.py 的 JSON 一一对应)

struct ServerMetrics: Codable {
    var timestamp: Double
    var hostname: String?
    var uptime: Double?
    var cpu: CPUInfo?
    var memory: MemoryInfo?
    var gpus: [GPUInfo]
    var fans: [FanInfo]
    var disks: [DiskInfo]
    var network: NetworkInfo?
}

struct CPUInfo: Codable {
    var usage: Double        // 0...100
    var tempC: Double?
    var load: [Double]?      // 1/5/15 分钟负载
    var cores: Int?
}

struct MemoryInfo: Codable {
    var total: Int64         // 字节
    var used: Int64
    var swapTotal: Int64?
    var swapUsed: Int64?
}

struct GPUInfo: Codable {
    var name: String
    var utilization: Double? // 0...100
    var tempC: Double?
    var memUsed: Int64?      // 字节
    var memTotal: Int64?
    var fanPct: Double?      // 0...100
}

struct FanInfo: Codable {
    var name: String
    var rpm: Double
}

struct DiskInfo: Codable {
    var name: String
    var mount: String?
    var total: Int64?
    var used: Int64?
    var tempC: Double?
}

struct NetworkInfo: Codable {
    var rxBytesPerSec: Double?
    var txBytesPerSec: Double?
}
