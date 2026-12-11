import Foundation

// MARK: - 服务器配置

struct ServerConfig: Codable, Equatable {
    var name: String = "fuxina"
    var host: String = "fuxina.com"     // IP 或域名
    var port: Int = 9800
    var token: String = "yanxin"        // 与 Agent 端 SERVERHUB_TOKEN 一致
    var pollingSeconds: Int = 10        // 轮询间隔 (3~300)
    var useHTTPS: Bool = true           // 走 nginx HTTPS 反代时打开
    // 告警阈值 (0 = 不启用)
    var alertCPU: Int = 0          // CPU 使用率 %
    var alertMem: Int = 0          // 内存使用率 %
    var alertGPUTemp: Int = 0      // 显卡温度 °C
    var alertDisk: Int = 0         // 磁盘使用率 %
    var barkURL: String = ""       // Bark 推送地址 (可选)
}

// MARK: - 多服务器配置

struct AppConfig: Codable {
    var servers: [ServerConfig]
    var activeIndex: Int
}

enum ConfigStore {
    private static let appKey = "serverhub.appConfig"
    private static let legacyKey = "serverhub.serverConfig"
    private static let versionKey = "serverhub.configVersion"
    private static let currentVersion = 2

    static func load() -> AppConfig {
        // 版本不符 (升级预置配置) 时重置为内置默认值
        if UserDefaults.standard.integer(forKey: versionKey) != currentVersion {
            UserDefaults.standard.set(currentVersion, forKey: versionKey)
            let fresh = AppConfig(servers: [ServerConfig()], activeIndex: 0)
            save(fresh)
            return fresh
        }
        if let data = UserDefaults.standard.data(forKey: appKey),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data),
           !cfg.servers.isEmpty {
            return cfg
        }
        // 迁移旧的单服务器配置
        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let old = try? JSONDecoder().decode(ServerConfig.self, from: data) {
            return AppConfig(servers: [old], activeIndex: 0)
        }
        return AppConfig(servers: [ServerConfig()], activeIndex: 0)
    }

    static func save(_ config: AppConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: appKey)
        }
    }
}

// MARK: - 服务管理模型

struct ServiceItem: Codable, Identifiable {
    var id: String { name }
    var name: String
    var type: String        // systemd / docker
    var label: String
    var status: String      // active / running / inactive / exited ...
    var enabled: String
}

struct ExecResult: Codable {
    var stdout: String
    var stderr: String
    var code: Int32
}

// MARK: - 告警记录

struct AlertRecord: Codable, Identifiable {
    var id = UUID()
    var time: Date
    var message: String
}

enum AlertStore {
    private static let key = "serverhub.alerts"

    static func load() -> [AlertRecord] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([AlertRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func append(_ record: AlertRecord) {
        var records = load()
        records.insert(record, at: 0)
        if records.count > 200 { records.removeLast(records.count - 200) }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - qBittorrent 配置

struct QBConfig: Codable, Equatable {
    var host: String = "nasss.cn"
    var port: Int = 8085
    var useHTTPS: Bool = true
    var username: String = "admin"
    var password: String = "yanxin"
}

enum QBConfigStore {
    private static let key = "serverhub.qbConfig"
    private static let versionKey = "serverhub.qbConfigVersion"
    private static let currentVersion = 2

    static func load() -> QBConfig {
        // 版本不符 (升级预置配置) 时重置为内置默认值
        if UserDefaults.standard.integer(forKey: versionKey) != currentVersion {
            UserDefaults.standard.set(currentVersion, forKey: versionKey)
            let fresh = QBConfig()
            save(fresh)
            return fresh
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let cfg = try? JSONDecoder().decode(QBConfig.self, from: data) else {
            return QBConfig()
        }
        return cfg
    }

    static func save(_ config: QBConfig) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

struct QBTransferInfo: Codable {
    var dlInfoSpeed: Double?      // dlspeed
    var upInfoSpeed: Double?      // upspeed
    var dlInfoData: Int64?        // downloaded
    var upInfoData: Int64?        // uploaded
    var numDownloading: Int?
    var numSeeding: Int?
    var savePath: String?

    enum CodingKeys: String, CodingKey {
        case dlInfoSpeed = "dlspeed"
        case upInfoSpeed = "upspeed"
        case dlInfoData = "downloaded"
        case upInfoData = "uploaded"
        case numDownloading = "num_downloading"
        case numSeeding = "num_seeding"
        case savePath = "save_path"
    }
}

struct QBTorrent: Codable, Identifiable {
    var id: String { hash }
    var hash: String
    var name: String
    var state: String
    var progress: Double
    var size: Int64
    var dlSpeed: Double
    var upSpeed: Double

    enum CodingKeys: String, CodingKey {
        case hash, name, state, progress, size
        case dlSpeed = "dlspeed"
        case upSpeed = "upspeed"
    }
}

// MARK: - 签名有效期 (免费 Apple ID 7 天)

enum SignatureInfo {
    /// 从 App 内嵌的描述文件中读取签名过期时间 (SideLoadly 签名后才会存在)
    static func expirationDate() -> Date? {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let date = plist["ExpirationDate"] as? Date else {
            return nil
        }
        return date
    }

    /// 倒序显示剩余时间, 例如 "剩余 6 天 3 小时 25 分"
    static func remainingText(now: Date = .now) -> String {
        guard let exp = expirationDate() else { return "未知 (未签名安装?)" }
        let secs = max(0, Int(exp.timeIntervalSince(now)))
        let d = secs / 86_400
        let h = (secs % 86_400) / 3_600
        let m = (secs % 3_600) / 60
        if d > 0 { return "剩余 \(d) 天 \(h) 小时 \(m) 分" }
        if h > 0 { return "剩余 \(h) 小时 \(m) 分" }
        return "剩余 \(m) 分"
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
