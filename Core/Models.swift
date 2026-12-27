import Foundation
import SwiftUI

// MARK: - 服务器配置 (Termius 风格主机档案)

enum HostColor: Int, Codable, CaseIterable, Identifiable {
    case blue = 0
    case green
    case orange
    case purple
    case red
    case cyan
    case pink
    case yellow

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .blue: return "蓝色"
        case .green: return "绿色"
        case .orange: return "橙色"
        case .purple: return "紫色"
        case .red: return "红色"
        case .cyan: return "青色"
        case .pink: return "粉色"
        case .yellow: return "黄色"
        }
    }

    var color: Color {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .red: return .red
        case .cyan: return .cyan
        case .pink: return .pink
        case .yellow: return .yellow
        }
    }
}

struct ServerConfig: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String = "服务器 1"
    var host: String = ""               // IP 或域名 (不预置, 首次使用在设置里填写)
    var port: Int = 9800
    var token: String = ""              // 与 Agent 端 SERVERHUB_TOKEN 一致
    var pollingSeconds: Int = 10        // 轮询间隔 (3~300)
    var useHTTPS: Bool = true           // 走 nginx HTTPS 反代时打开

    // Termius 风格主机属性
    var group: String = "未分组"
    var color: HostColor = .blue
    var favorite = false
    var note: String = ""
    var lastConnected: Date?

    // 真正的 SSH 客户端连接配置 (不走 Agent 9800)
    var sshHost: String = ""          // 留空表示使用上面的 host
    var sshPort: Int = 22
    var sshUsername: String = "root"
    var sshPassword: String = ""
    var sshPrivateKey: String = ""    // OpenSSH 私钥文本 (可选)
    /// 已确认的服务器主机密钥: SSH 算法 -> SHA256 指纹
    var sshPinnedHostKeys: [String: String] = [:]

    // 告警阈值 (0 = 不启用)
    var alertCPU: Int = 0          // CPU 使用率 %
    var alertMem: Int = 0          // 内存使用率 %
    var alertGPUTemp: Int = 0      // 显卡温度 °C
    var alertDisk: Int = 0         // 磁盘使用率 %
    var barkURL: String = ""       // Bark 推送地址 (可选)

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, token, pollingSeconds, useHTTPS
        case group, color, favorite, note, lastConnected
        case sshHost, sshPort, sshUsername, sshPassword, sshPrivateKey, sshPinnedHostKeys
        case alertCPU, alertMem, alertGPUTemp, alertDisk, barkURL
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "服务器 1"
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 9800
        token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        pollingSeconds = try c.decodeIfPresent(Int.self, forKey: .pollingSeconds) ?? 10
        useHTTPS = try c.decodeIfPresent(Bool.self, forKey: .useHTTPS) ?? true
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? "未分组"
        color = try c.decodeIfPresent(HostColor.self, forKey: .color) ?? .blue
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        sshHost = try c.decodeIfPresent(String.self, forKey: .sshHost) ?? ""
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 22
        sshUsername = try c.decodeIfPresent(String.self, forKey: .sshUsername) ?? "root"
        sshPassword = try c.decodeIfPresent(String.self, forKey: .sshPassword) ?? ""
        sshPrivateKey = try c.decodeIfPresent(String.self, forKey: .sshPrivateKey) ?? ""
        sshPinnedHostKeys = try c.decodeIfPresent([String: String].self, forKey: .sshPinnedHostKeys) ?? [:]
        alertCPU = try c.decodeIfPresent(Int.self, forKey: .alertCPU) ?? 0
        alertMem = try c.decodeIfPresent(Int.self, forKey: .alertMem) ?? 0
        alertGPUTemp = try c.decodeIfPresent(Int.self, forKey: .alertGPUTemp) ?? 0
        alertDisk = try c.decodeIfPresent(Int.self, forKey: .alertDisk) ?? 0
        barkURL = try c.decodeIfPresent(String.self, forKey: .barkURL) ?? ""
    }

    var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name
    }

    var addressText: String {
        guard !host.isEmpty else { return "未配置地址" }
        return "\(useHTTPS ? "https" : "http")://\(host):\(port)"
    }

    var sshHostOrDefault: String {
        sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? host
            : sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var sshAddressText: String {
        let target = sshHostOrDefault
        guard !target.isEmpty else { return "未配置 SSH 地址" }
        return "\(sshUsername.isEmpty ? "user" : sshUsername)@\(target):\(sshPort)"
    }
}

// MARK: - SSH 主机 (与监控服务器完全独立, Termius 风格主机档案)

struct SSHHostConfig: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String = ""
    var host: String = ""
    var port: Int = 22
    var username: String = "root"
    var password: String = ""
    var privateKey: String = ""
    /// 已确认的服务器主机密钥: SSH 算法 -> SHA256 指纹
    var pinnedHostKeys: [String: String] = [:]
    var group: String = ""
    var color: HostColor = .orange
    var favorite = false
    var note: String = ""
    var lastConnected: Date?
    /// 登录后自动执行的命令 (例如 "tmux new-session -A -s codex")
    /// 用 tmux 承载长任务, 手机息屏/断线后进程仍在服务器上跑, 重连即可接回
    var startupCommand: String = ""

    private enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, password, privateKey, pinnedHostKeys
        case group, color, favorite, note, lastConnected
        case startupCommand
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "root"
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        privateKey = try c.decodeIfPresent(String.self, forKey: .privateKey) ?? ""
        pinnedHostKeys = try c.decodeIfPresent([String: String].self, forKey: .pinnedHostKeys) ?? [:]
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        color = try c.decodeIfPresent(HostColor.self, forKey: .color) ?? .orange
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        startupCommand = try c.decodeIfPresent(String.self, forKey: .startupCommand) ?? ""
    }

    var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        return trimmedHost.isEmpty ? "未命名主机" : trimmedHost
    }

    var addressText: String {
        guard !trimmedHost.isEmpty else { return "未配置地址" }
        return "\(username)@\(trimmedHost):\(port)"
    }

    var subtitleText: String {
        "ssh, \(username.isEmpty ? "root" : username), \(trimmedHost.isEmpty ? "未配置地址" : trimmedHost)"
    }
}
// MARK: - 多服务器配置

struct AppConfig: Codable {
    var servers: [ServerConfig]
    var activeID: UUID?
    var activeIndex: Int

    init(servers: [ServerConfig] = [ServerConfig()], activeID: UUID? = nil, activeIndex: Int = 0) {
        self.servers = servers
        self.activeID = activeID
        self.activeIndex = activeIndex
    }

    private enum CodingKeys: String, CodingKey {
        case servers, activeID, activeIndex
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        servers = try c.decode([ServerConfig].self, forKey: .servers)
        activeID = try c.decodeIfPresent(UUID.self, forKey: .activeID)
        activeIndex = try c.decodeIfPresent(Int.self, forKey: .activeIndex) ?? 0
    }

    func normalized() -> AppConfig {
        var result = self
        if result.servers.isEmpty {
            result.servers = [ServerConfig()]
        }
        if let id = result.activeID,
           let idx = result.servers.firstIndex(where: { $0.id == id }) {
            result.activeIndex = idx
        } else {
            let idx = min(max(result.activeIndex, 0), result.servers.count - 1)
            result.activeIndex = idx
            result.activeID = result.servers[idx].id
        }
        return result
    }
}

enum ConfigStore {
    private static let appKey = "serverhub.appConfig"
    private static let legacyKey = "serverhub.serverConfig"
    private static let versionKey = "serverhub.configVersion"
    private static let currentVersion = 4

    static func load() -> AppConfig {
        // 安全清理: 先清除老版本内置预置的已泄露凭证 (一次性, 幂等)
        CredentialSanitizer.sanitizeIfNeeded()

        let defaults = UserDefaults.standard
        let savedVersion = defaults.integer(forKey: versionKey)

        // v4 起使用稳定 UUID + activeID; 旧版本数据可以直接解码迁移, 不再清空用户配置
        if let data = defaults.data(forKey: appKey),
           var decoded = try? JSONDecoder().decode(AppConfig.self, from: data),
           !decoded.servers.isEmpty {
            let normalized = decoded.normalized()
            if savedVersion != currentVersion {
                defaults.set(currentVersion, forKey: versionKey)
                save(normalized)
            }
            return normalized
        }

        // 迁移旧的单服务器配置
        if let data = defaults.data(forKey: legacyKey),
           let old = try? JSONDecoder().decode(ServerConfig.self, from: data) {
            let fresh = AppConfig(servers: [old], activeID: old.id, activeIndex: 0)
            defaults.set(currentVersion, forKey: versionKey)
            save(fresh)
            return fresh
        }

        let fresh = AppConfig(servers: [ServerConfig()], activeID: nil, activeIndex: 0)
        defaults.set(currentVersion, forKey: versionKey)
        save(fresh)
        return fresh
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

struct PingResult: Codable {
    var ok: Bool
    var hostname: String?
    var time: Double?
    var version: String?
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
        // 安全清理: 确保读取前已清除老版本内置预置的已泄露凭证 (一次性, 幂等)
        CredentialSanitizer.sanitizeIfNeeded()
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
