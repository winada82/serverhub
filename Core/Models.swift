import Foundation
import SwiftUI

// MARK: - 服务器配置

struct ServerConfig: Codable, Equatable {
    var name: String = "服务器 1"
    var host: String = ""               // IP 或域名 (不预置, 首次使用在设置里填写)
    var port: Int = 9800
    var token: String = ""              // 与 Agent 端 SERVERHUB_TOKEN 一致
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
    private static let currentVersion = 3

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
    var cwd: String?
}

// MARK: - AI 推理检测模型

struct AIProcess: Codable, Identifiable {
    var id: Int { pid }
    var type: String        // llama.cpp / sd.cpp / strata / ollama / vllm
    var pid: Int
    var model: String       // 启动参数里解析出的模型路径
    var cmd: String
    var vramMB: Int         // 该进程占用的显存 (MB)
}

struct AIComputeEntry: Codable, Identifiable {
    var id: Int { pid }
    var pid: Int
    var vramMB: Int
    var type: String        // 已识别的类型, 空 = 未知进程
    var model: String?      // 载入的模型文件名
    var name: String?       // 进程名 (兜底显示)
}

struct AIInfo: Codable {
    var processes: [AIProcess]
    var compute: [AIComputeEntry]
}

struct ContainerItem: Codable, Identifiable {
    var id: String { name }
    var name: String
    var image: String
    var status: String
    var ports: String
    var cpu: String?
    var memPerc: String?
    var net: String?
}

// MARK: - 硬件健康

struct IPMITempItem: Codable {
    var name: String
    var c: Double
}

struct PSUItem: Codable {
    var name: String
    var status: String
    var reading: String
}

struct HardwareInfo: Codable {
    var available: Bool = false
    var powerW: Double?
    var temps: [IPMITempItem] = []
    var psu: [PSUItem] = []
    var updatedAt: Double?
}

struct SmartDisk: Codable, Identifiable {
    var id: String { dev }
    var dev: String
    var model: String
    var serial: String
    var healthOK: Bool?
    var tempC: Double?
    var powerOnHours: Double?
    var lifeUsedPct: Int?
    var reallocated: Int?
}

struct CertInfo: Codable, Identifiable {
    var id: String { name + path }
    var name: String
    var path: String
    var daysLeft: Int
}

struct ProbeResult: Codable, Identifiable {
    var id: String { url }
    var name: String
    var url: String
    var ok: Bool
    var code: Int?
    var ms: Int?
    var error: String
}

struct UpdateInfo: Codable {
    var count: Int
    var packages: [String]
    var rebootRequired: Bool
}

struct TopProc: Codable, Identifiable {
    var id: Int { pid }
    var pid: Int
    var name: String
    var cpu: Double
    var memMB: Double
}

struct TopInfo: Codable {
    var cpu: [TopProc] = []
    var mem: [TopProc] = []
}

struct AIModelEntry: Codable, Identifiable {
    var id: String { modelID }
    var modelID: String
    var loaded: Bool
    enum CodingKeys: String, CodingKey {
        case modelID = "id"
        case loaded
    }
}

struct AIModelsInfo: Codable {
    var available: Bool = false
    var models: [AIModelEntry] = []
    var error: String = ""
}

struct PowerResult: Codable {
    var ok: Bool
    var message: String
}

// MARK: - qBittorrent 种子状态工具

enum QBState {
    static func isDownloading(_ s: String) -> Bool {
        ["downloading", "forcedDL", "stalledDL", "metaDL", "queuedDL"].contains(s)
    }

    static func isSeeding(_ s: String) -> Bool {
        ["uploading", "stalledUP", "forcedUP", "queuedUP"].contains(s) || s.hasPrefix("seed")
    }

    static func isError(_ s: String) -> Bool {
        s.hasPrefix("error") || s == "missingFiles"
    }

    static func text(_ s: String) -> String {
        switch s {
        case "downloading":        return "下载中"
        case "forcedDL":           return "强制下载"
        case "stalledDL":          return "下载等待"
        case "metaDL":             return "获取信息"
        case "queuedDL":           return "排队下载"
        case "uploading",
             "seeduploading":      return "做种中"
        case "stalledUP":          return "做种等待"
        case "forcedUP":           return "强制做种"
        case "queuedUP":           return "排队做种"
        case "pausedDL":           return "暂停下载"
        case "pausedUP":           return "暂停做种"
        case "checkingDL",
             "checkingUP":         return "校验中"
        case "checkingResumeData": return "恢复校验"
        case "moving":             return "移动中"
        case "missingFiles":       return "文件缺失"
        default:
            if s.hasPrefix("error") { return "错误" }
            return s
        }
    }

    static func color(_ s: String) -> Color {
        if isDownloading(s) { return .green }
        if isSeeding(s) { return .blue }
        if isError(s) { return .red }
        return .secondary
    }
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
    var host: String = ""
    var port: Int = 8085
    var useHTTPS: Bool = true
    var username: String = ""
    var password: String = ""
}

enum QBConfigStore {
    private static let key = "serverhub.qbConfig"
    private static let versionKey = "serverhub.qbConfigVersion"
    private static let currentVersion = 3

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
    var dlInfoSpeed: Double?      // dl_info_speed
    var upInfoSpeed: Double?      // up_info_speed
    var dlInfoData: Int64?        // dl_info_data
    var upInfoData: Int64?        // up_info_data
    var savePath: String?

    enum CodingKeys: String, CodingKey {
        case dlInfoSpeed = "dl_info_speed"
        case upInfoSpeed = "up_info_speed"
        case dlInfoData = "dl_info_data"
        case upInfoData = "up_info_data"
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
