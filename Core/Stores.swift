import Foundation
import Combine

// MARK: - SSH 终端 (通过 Agent 执行命令)

struct SSHSnippet: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var command: String
    var group: String = "自定义"
    var isBuiltin = false
}

@MainActor
final class SSHStore: ObservableObject {

    enum LineKind: Equatable {
        case input
        case output
        case stderr
        case meta
        case system
    }

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let kind: LineKind
        let durationMs: Int?
        let exitCode: Int?

        init(text: String, kind: LineKind, durationMs: Int? = nil, exitCode: Int? = nil) {
            self.text = text
            self.kind = kind
            self.durationMs = durationMs
            self.exitCode = exitCode
        }
    }

    @Published var lines: [Line] = []
    @Published var isRunning = false
    /// 持久 bash 会话的当前工作目录
    @Published var cwd: String?

    private var sshClient: DirectSSHClient?
    private var sshConnectionKey: String?

    @Published private(set) var history: [String] = []
    @Published var customSnippets: [SSHSnippet] = []
    @Published var fontSize: CGFloat

    private let defaults = UserDefaults.standard

    private static let historyKey = "serverhub.ssh.history.v2"
    private static let snippetsKey = "serverhub.ssh.snippets.v2"
    private static let fontKey = "serverhub.ssh.fontSize"

    static let builtinSnippets: [SSHSnippet] = [
        SSHSnippet(name: "系统信息", command: "cat /etc/os-release && uname -a", group: "系统", isBuiltin: true),
        SSHSnippet(name: "运行时间", command: "uptime", group: "系统", isBuiltin: true),
        SSHSnippet(name: "登录记录", command: "last -n 8", group: "系统", isBuiltin: true),
        SSHSnippet(name: "进程 CPU", command: "ps aux --sort=-%cpu | head -15", group: "进程", isBuiltin: true),
        SSHSnippet(name: "进程内存", command: "ps aux --sort=-%mem | head -15", group: "进程", isBuiltin: true),
        SSHSnippet(name: "Top 快照", command: "top -bn1 | head -20", group: "进程", isBuiltin: true),
        SSHSnippet(name: "Docker 容器", command: "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'", group: "Docker", isBuiltin: true),
        SSHSnippet(name: "Docker 资源", command: "docker stats --no-stream", group: "Docker", isBuiltin: true),
        SSHSnippet(name: "Docker 日志", command: "docker logs --tail 80 <容器名>", group: "Docker", isBuiltin: true),
        SSHSnippet(name: "GPU 状态", command: "nvidia-smi", group: "GPU", isBuiltin: true),
        SSHSnippet(name: "显存/进程", command: "nvidia-smi --query-compute-apps=pid,used_memory --format=csv", group: "GPU", isBuiltin: true),
        SSHSnippet(name: "磁盘容量", command: "df -h -x tmpfs -x devtmpfs -x overlay", group: "存储", isBuiltin: true),
        SSHSnippet(name: "内存", command: "free -h", group: "存储", isBuiltin: true),
        SSHSnippet(name: "IO 状态", command: "iostat -xz 1 3", group: "存储", isBuiltin: true),
        SSHSnippet(name: "网卡地址", command: "ip -brief addr", group: "网络", isBuiltin: true),
        SSHSnippet(name: "监听端口", command: "ss -tulpen | head -40", group: "网络", isBuiltin: true),
        SSHSnippet(name: "系统日志", command: "journalctl -n 100 --no-pager", group: "日志", isBuiltin: true),
        SSHSnippet(name: "错误日志", command: "journalctl -p err -S '24 hours ago' --no-pager | tail -80", group: "日志", isBuiltin: true),
        SSHSnippet(name: "风扇转速", command: "ipmitool sdr type Fan", group: "硬件", isBuiltin: true),
        SSHSnippet(name: "传感器", command: "ipmitool sdr type Temperature", group: "硬件", isBuiltin: true),
        SSHSnippet(name: "硬盘健康", command: "smartctl -a /dev/sda", group: "硬件", isBuiltin: true),
        SSHSnippet(name: "NVMe 健康", command: "smartctl -a /dev/nvme0", group: "硬件", isBuiltin: true)
    ]

    private static let completionWords = [
        "cd", "cat", "chmod", "chown", "df", "docker", "du", "free", "grep",
        "head", "hostnamectl", "iostat", "ip", "ipmitool", "journalctl",
        "kill", "last", "less", "llama-swap", "ls", "lsblk", "mkdir",
        "mount", "mv", "nvidia-smi", "ps", "pwd", "rm", "rsync", "scptest",
        "sed", "service", "shutdown", "smartctl", "sort", "ss", "strata",
        "systemctl", "tail", "tar", "top", "uname", "uptime", "wc", "wget",
        "which", "xargs", "yes", "zip"
    ]

    init() {
        if let data = defaults.data(forKey: Self.historyKey),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            history = saved
        }
        if let data = defaults.data(forKey: Self.snippetsKey),
           let saved = try? JSONDecoder().decode([SSHSnippet].self, from: data) {
            customSnippets = saved.filter { !$0.isBuiltin }
        }
        let savedFont = defaults.object(forKey: Self.fontKey) as? Double ?? 12.5
        fontSize = CGFloat(savedFont)
    }

    var snippets: [SSHSnippet] {
        Self.builtinSnippets + customSnippets
    }

    var groupedSnippets: [(group: String, items: [SSHSnippet])] {
        let groups = ["系统", "进程", "Docker", "GPU", "存储", "网络", "日志", "硬件", "自定义"]
        var result: [(String, [SSHSnippet])] = []
        for group in groups {
            let items = snippets.filter { $0.group == group }
            if !items.isEmpty { result.append((group, items)) }
        }
        let others = snippets.filter { s in !groups.contains(s.group) }
        if !others.isEmpty { result.append(("其他", others)) }
        return result
    }

    func run(host: SSHHostConfig, command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning, !host.trimmedHost.isEmpty else { return }

        recordHistory(trimmed)
        isRunning = true
        let started = Date()
        lines.append(Line(text: trimmed, kind: .input))

        Task { [weak self] in
            guard let self else { return }
            do {
                let client = try self.ensureSSHClient(for: host)
                try await client.connect()
                let result = try await client.exec(command: trimmed, cwd: self.cwd)
                let duration = Int(Date().timeIntervalSince(started) * 1000)
                let code = result.exitCode

                if let cwd = result.cwd, !cwd.isEmpty {
                    self.cwd = cwd
                }
                if !result.stdout.isEmpty {
                    self.lines.append(Line(text: result.stdout, kind: .output,
                                           durationMs: duration, exitCode: code))
                }
                if !result.stderr.isEmpty {
                    self.lines.append(Line(text: result.stderr, kind: .stderr,
                                           durationMs: duration, exitCode: code))
                }
                if result.stdout.isEmpty && result.stderr.isEmpty {
                    self.lines.append(Line(text: "命令执行完成", kind: .system,
                                           durationMs: duration, exitCode: code))
                } else {
                    self.lines.append(Line(text: "", kind: .meta,
                                           durationMs: duration, exitCode: code))
                }
            } catch {
                self.sshClient?.close()
                self.sshClient = nil
                self.sshConnectionKey = nil
                self.lines.append(Line(text: "SSH 连接或执行失败: \(error.localizedDescription)",
                                       kind: .stderr))
            }
            self.isRunning = false
        }
    }

    private func ensureSSHClient(for host: SSHHostConfig) throws -> DirectSSHClient {
        let key = [
            host.id.uuidString,
            host.trimmedHost,
            String(host.port),
            host.username,
            host.password,
            host.privateKey,
            host.pinnedHostKeys.keys.sorted().map { "\($0)=\(host.pinnedHostKeys[$0] ?? "")" }.joined(separator: ",")
        ].joined(separator: "|")

        if let sshClient, key == sshConnectionKey {
            return sshClient
        }

        sshClient?.close()
        let info = SSHConnectionInfo(
            host: host.trimmedHost,
            port: host.port,
            username: host.username,
            password: host.password,
            privateKey: host.privateKey,
            pinnedHostKeys: host.pinnedHostKeys
        )
        let client = DirectSSHClient(info: info)
        sshClient = client
        sshConnectionKey = key
        return client
    }

    func disconnect() {
        sshClient?.close()
        sshClient = nil
        sshConnectionKey = nil
        cwd = nil
    }

    func clear() {
        lines = []
    }

    // MARK: 命令历史

    private func recordHistory(_ command: String) {
        history.removeAll { $0 == command }
        history.append(command)
        if history.count > 200 { history.removeFirst(history.count - 200) }
        saveHistory()
    }

    /// 记录一条命令 (终端交互式输入回车时调用)
    func pushHistory(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordHistory(trimmed)
    }

    func removeHistory(at offsets: IndexSet) {
        history.remove(atOffsets: offsets)
        saveHistory()
    }

    func removeHistory(command: String) {
        history.removeAll { $0 == command }
        saveHistory()
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            defaults.set(data, forKey: Self.historyKey)
        }
    }

    // MARK: 命令片段

    func addSnippet(name: String, command: String, group: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanCommand.isEmpty else { return }
        let cleanGroup = group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "自定义"
            : group.trimmingCharacters(in: .whitespacesAndNewlines)
        customSnippets.append(SSHSnippet(name: cleanName, command: cleanCommand, group: cleanGroup))
        saveSnippets()
    }

    func updateSnippet(_ snippet: SSHSnippet) {
        var updated = snippet
        updated.isBuiltin = false
        if let idx = customSnippets.firstIndex(where: { $0.id == snippet.id }) {
            customSnippets[idx] = updated
        } else {
            customSnippets.append(updated)
        }
        saveSnippets()
    }

    func removeSnippet(id: UUID) {
        customSnippets.removeAll { $0.id == id }
        saveSnippets()
    }

    private func saveSnippets() {
        if let data = try? JSONEncoder().encode(customSnippets) {
            defaults.set(data, forKey: Self.snippetsKey)
        }
    }

    // MARK: 终端辅助

    func completeCommand(_ input: String) -> String? {
        let parts = input.components(separatedBy: " ")
        guard let token = parts.last, !token.isEmpty else { return nil }
        let lowered = token.lowercased()
        let matches = Self.completionWords.filter {
            $0.lowercased().hasPrefix(lowered) && $0.lowercased() != lowered
        }
        guard let match = matches.sorted(by: { $0.count < $1.count }).first else { return nil }
        return (parts.dropLast() + [match]).joined(separator: " ") + " "
    }

    func changeFontSize(_ delta: CGFloat) {
        fontSize = min(max(fontSize + delta, 10), 22)
        defaults.set(Double(fontSize), forKey: Self.fontKey)
    }

    func resetFontSize() {
        fontSize = 12.5
        defaults.set(12.5, forKey: Self.fontKey)
    }

    func transcript() -> String {
        lines.map { line in
            switch line.kind {
            case .input:
                return "$ " + line.text
            case .output, .stderr, .system:
                return line.text
            case .meta:
                return metaText(for: line)
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    func metaText(for line: Line) -> String {
        var parts: [String] = []
        if let code = line.exitCode {
            parts.append(code == 0 ? "退出码 0" : "退出码 \(code)")
        }
        if let ms = line.durationMs {
            parts.append("\(ms) ms")
        }
        return parts.isEmpty ? "执行完成" : parts.joined(separator: " · ")
    }
}
// MARK: - 服务管理

@MainActor
final class ServicesStore: ObservableObject {
    @Published var services: [ServiceItem] = []
    @Published var containers: [ContainerItem] = []
    @Published var lastError: String?
    @Published var message: String?
    @Published var isLoading = false
    /// 正在执行动作的服务名 (防止重复点击)
    @Published var busyName: String?

    func load(config: ServerConfig) {
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            do {
                self.services = try await APIClient().fetchServices(config: config)
                self.containers = (try? await APIClient().fetchContainers(config: config)) ?? []
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
            self.isLoading = false
        }
    }

    func act(config: ServerConfig, name: String, action: String) {
        busyName = name
        Task { [weak self] in
            guard let self else { return }
            do {
                let (ok, msg, services) = try await APIClient().serviceAction(config: config, name: name, action: action)
                self.services = services
                self.message = ok ? "\(name): \(action) 成功" : "\(name): \(msg)"
                self.lastError = ok ? nil : msg
            } catch {
                self.message = nil
                self.lastError = error.localizedDescription
            }
            self.busyName = nil
        }
    }
}

// MARK: - qBittorrent

@MainActor
final class QBittorrentStore: ObservableObject {
    @Published var config: QBConfig
    @Published var transfer: QBTransferInfo?
    @Published var torrents: [QBTorrent] = []
    @Published var lastError: String?
    @Published var isLoggedIn = false
    @Published var isLoading = false
    @Published var torrentsLoading = false

    /// qBittorrent 会话 cookie (动态名称如 QBT_SID_8085, 手动解析并附加到后续请求)
    private var cookieHeader: String?

    private var pollTask: Task<Void, Never>?
    private let cookieSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage()
        config.httpShouldSetCookies = true
        return URLSession(configuration: config)
    }()

    /// 下载中 / 做种中 / 错误种子数量
    var downloadingCount: Int {
        torrents.filter { QBState.isDownloading($0.state) }.count
    }

    var seedingCount: Int {
        torrents.filter { QBState.isSeeding($0.state) }.count
    }

    var errorCount: Int {
        torrents.filter { QBState.isError($0.state) }.count
    }

    /// 正在上传的种子数量 (做种且活跃)
    var uploadingCount: Int {
        torrents.filter { ["uploading", "forcedUP", "stalledUP"].contains($0.state) }.count
    }

    init() {
        config = QBConfigStore.load()
        if !config.host.isEmpty { start() }
    }

    func updateConfig(_ newConfig: QBConfig) {
        config = newConfig
        QBConfigStore.save(newConfig)
        isLoggedIn = false
        cookieHeader = nil
        transfer = nil
        torrents = []
        start()
    }

    /// 每 5 秒拉一次传输状态, 每 15 秒拉一次任务列表 (700+ 种子时列表较重)
    func start() {
        pollTask?.cancel()
        guard !config.host.isEmpty else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            var tick = 0
            while !Task.isCancelled {
                tick += 1
                await self.refresh()
                if tick % 3 == 0 { await self.refreshTorrentList() }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// 归一化用户输入的地址, 兼容 "example.com" / "example.com:8085" / "https://example.com:8085" / 带路径 等写法
    static func normalize(raw: String, fallbackHTTPS: Bool) -> (host: String, port: Int?, https: Bool) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var https = fallbackHTTPS
        if s.lowercased().hasPrefix("https://") { s = String(s.dropFirst(8)); https = true }
        else if s.lowercased().hasPrefix("http://") { s = String(s.dropFirst(7)); https = false }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        var port: Int?
        if let colon = s.lastIndex(of: ":"),
           let p = Int(s[s.index(after: colon)...]), p > 0, p < 65_536 {
            port = p
            s = String(s[..<colon])
        }
        return (host: s, port: port, https: https)
    }

    private func baseURL() -> URL? {
        let n = Self.normalize(raw: config.host, fallbackHTTPS: config.useHTTPS)
        guard !n.host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = n.https ? "https" : "http"
        components.host = n.host
        components.port = n.port ?? config.port
        return components.url
    }

    private func getWithCookie(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return try await cookieSession.data(for: request)
    }

    /// 登录 + 传输状态 (轻量, 轮询用)
    func refresh() async {
        guard let base = baseURL() else { return }
        isLoading = true
        do {
            if !isLoggedIn {
                try await login(base: base)
            }
            let (transferData, transferResponse) = try await getWithCookie(base.appendingPathComponent("/api/v2/transfer/info"))
            if let http = transferResponse as? HTTPURLResponse, http.statusCode == 403 {
                isLoggedIn = false
                cookieHeader = nil
                throw NSError(domain: "QB", code: 403, userInfo: [NSLocalizedDescriptionKey: "会话已过期, 稍后自动重连"])
            }
            transfer = try JSONDecoder().decode(QBTransferInfo.self, from: transferData)
            lastError = nil
        } catch {
            let code = (error as? URLError)?.code
            if code == .cancelled || error is CancellationError {
                // 任务取消, 静默忽略
            } else if code == .appTransportSecurityRequiresSecureConnection, !config.useHTTPS {
                // ATS 拦截了明文 http (部分签名工具会丢失 ATS 白名单), 自动升级为 https 重试一次
                var updated = config
                updated.useHTTPS = true
                config = updated
                QBConfigStore.save(updated)
                isLoading = false
                await refresh()
                return
            } else {
                let where_ = baseURL().map { "\($0.scheme ?? "?")://\($0.host ?? "?"):\($0.port ?? 0)" } ?? "未配置"
                lastError = "\(error.localizedDescription)\n请求地址: \(where_)"
                isLoggedIn = false
                cookieHeader = nil
            }
        }
        isLoading = false
    }

    private func login(base: URL) async throws {
        var loginRequest = URLRequest(url: base.appendingPathComponent("/api/v2/auth/login"))
        loginRequest.httpMethod = "POST"
        loginRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let user = config.username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let pass = config.password.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        loginRequest.httpBody = "username=\(user)&password=\(pass)".data(using: .utf8)
        let (_, response) = try await cookieSession.data(for: loginRequest)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "QB", code: -1, userInfo: [NSLocalizedDescriptionKey: "登录失败: 服务器无响应"])
        }
        switch http.statusCode {
        case 200, 204:
            guard let setCookie = http.value(forHTTPHeaderField: "Set-Cookie"),
                  let pair = setCookie.split(separator: ";").first.map(String.init)?
                    .trimmingCharacters(in: .whitespaces),
                  pair.contains("=") else {
                throw NSError(domain: "QB", code: -2, userInfo: [NSLocalizedDescriptionKey: "登录成功但未收到会话 Cookie"])
            }
            cookieHeader = pair
            isLoggedIn = true
        case 403:
            throw NSError(domain: "QB", code: 403, userInfo: [NSLocalizedDescriptionKey: "用户名或密码错误 (403)"])
        default:
            throw NSError(domain: "QB", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "登录失败 HTTP \(http.statusCode)"])
        }
    }

    /// 任务列表 (较重, 打开模块页时和每 15 秒刷新)
    func refreshTorrentList() async {
        guard let base = baseURL() else { return }
        if !isLoggedIn {
            do { try await login(base: base) } catch { return }
        }
        torrentsLoading = true
        do {
            let (torrentData, _) = try await getWithCookie(base.appendingPathComponent("/api/v2/torrents/info"))
            torrents = (try? JSONDecoder().decode([QBTorrent].self, from: torrentData)) ?? []
        } catch {
            // 静默: 列表失败不影响传输状态
        }
        torrentsLoading = false
    }

    /// 种子基本操作: pause / resume / delete (对应 qBittorrent WebUI)
    func torrentAction(_ action: String, hashes: [String], deleteFiles: Bool = false) async {
        guard let base = baseURL(), !hashes.isEmpty else { return }
        var request = URLRequest(url: base.appendingPathComponent("/api/v2/torrents/\(action)"))
        request.httpMethod = "POST"
        if let cookieHeader {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = ""
        for h in hashes {
            body += "hashes=\(h)&"
        }
        if action == "delete" {
            body += "deleteFiles=\(deleteFiles ? "true" : "false")"
        }
        request.httpBody = body.data(using: .utf8)
        _ = try? await cookieSession.data(for: request)
        await refreshTorrentList()
    }
}

// MARK: - AI 推理检测

@MainActor
final class AIStore: ObservableObject {
    @Published var info: AIInfo?
    @Published var lastError: String?
    @Published var isLoading = false

    func load(config: ServerConfig) {
        isLoading = true
        Task { [weak self] in
            guard let self else { return }
            do {
                self.info = try await APIClient().fetchAI(config: config)
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
            self.isLoading = false
        }
    }
}

// MARK: - SSH 主机列表 (与监控服务器完全独立)

enum SSHHostStatus: Equatable {
    case unknown, checking, online, failed
}

struct SSHTestResult: Equatable {
    var ok: Bool
    var message: String
    /// 主机密钥未信任/已变化时非空, UI 应弹出确认框
    var challenge: SSHHostKeyChallenge?
}

@MainActor
final class SSHHostStore: ObservableObject {
    static let shared = SSHHostStore()

    @Published var hosts: [SSHHostConfig] = []
    @Published var statusByID: [UUID: SSHHostStatus] = [:]

    private static let hostsKey = "serverhub.sshHosts.v1"
    private static let migratedKey = "serverhub.sshHosts.migrated.v1"
    private static let appConfigKey = "serverhub.appConfig"

    init() {
        // 安全清理: 确保读取前已清除老版本内置预置的已泄露凭证 (一次性, 幂等)
        CredentialSanitizer.sanitizeIfNeeded()
        if let data = UserDefaults.standard.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([SSHHostConfig].self, from: data) {
            hosts = decoded
        } else {
            migrateFromServerConfigs()
        }
    }

    /// 首次使用时: 把监控服务器里已配置的 SSH 信息导入为主机档案 (只迁移一次)
    private func migrateFromServerConfigs() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.migratedKey) else { return }
        defaults.set(true, forKey: Self.migratedKey)
        guard let data = defaults.data(forKey: Self.appConfigKey),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return }

        var migrated: [SSHHostConfig] = []
        for server in cfg.servers {
            let target = server.sshHostOrDefault.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { continue }
            var h = SSHHostConfig()
            h.name = server.displayName
            h.host = target
            h.port = server.sshPort
            h.username = server.sshUsername
            h.password = server.sshPassword
            h.privateKey = server.sshPrivateKey
            h.color = server.color
            h.favorite = server.favorite
            h.note = server.note
            migrated.append(h)
        }
        if !migrated.isEmpty {
            hosts = migrated
            save()
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Self.hostsKey)
        }
    }

    func upsert(_ host: SSHHostConfig) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        save()
    }

    func remove(id: UUID) {
        hosts.removeAll { $0.id == id }
        statusByID[id] = nil
        save()
    }

    @discardableResult
    func duplicate(_ host: SSHHostConfig) -> SSHHostConfig {
        var copy = host
        copy.id = UUID()
        copy.name = host.displayName + " 副本"
        copy.favorite = false
        hosts.append(copy)
        save()
        return copy
    }

    func toggleFavorite(id: UUID) {
        guard let idx = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[idx].favorite.toggle()
        save()
    }

    /// 保存用户已信任的主机密钥 (host 需已带上 pinnedHostKeys); 不在列表中的会补录
    func trustHostKey(_ host: SSHHostConfig) {
        var h = host
        if let idx = hosts.firstIndex(where: { $0.id == h.id }) {
            hosts[idx] = h
        } else {
            hosts.append(h)
        }
        save()
    }

    /// 按 地址+端口 查找主机档案 id (调用方只持有连接信息时用)
    func hostID(host: String, port: Int) -> UUID? {
        hosts.first(where: { $0.trimmedHost == host && $0.port == port })?.id
    }

    func touch(_ id: UUID) {
        guard let idx = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[idx].lastConnected = Date()
        save()
    }

    // MARK: 连接测试

    @discardableResult
    func test(_ host: SSHHostConfig) async -> SSHTestResult {
        let target = host.trimmedHost
        guard !target.isEmpty else {
            return SSHTestResult(ok: false, message: "未配置地址")
        }
        statusByID[host.id] = .checking

        let info = SSHConnectionInfo(
            host: target,
            port: host.port,
            username: host.username,
            password: host.password,
            privateKey: host.privateKey,
            pinnedHostKeys: host.pinnedHostKeys
        )
        let client = DirectSSHClient(info: info)
        do {
            try await client.connect()
            let result = try await client.exec(command: "echo __SERVERHUB_SSH_OK__ && hostname", cwd: nil)
            try? await Task.sleep(nanoseconds: 100_000_000)
            client.close()
            guard result.stdout.contains("__SERVERHUB_SSH_OK__") else {
                statusByID[host.id] = .failed
                return SSHTestResult(ok: false, message: "SSH 已连接, 但命令没有正常返回")
            }
            statusByID[host.id] = .online
            touch(host.id)
            let hostname = result.stdout
                .split(separator: "\n")
                .map(String.init)
                .dropFirst()
                .first ?? ""
            return SSHTestResult(ok: true, message: "连接成功 ✅ \(hostname)")
        } catch {
            client.close()
            statusByID[host.id] = .failed
            let hostKeyError = error as? SSHHostKeyValidationError
            return SSHTestResult(
                ok: false,
                message: hostKeyError?.errorDescription ?? Self.describeSSHError(error),
                challenge: hostKeyError?.challenge
            )
        }
    }

    private static func describeSSHError(_ error: Error) -> String {
        let desc = error.localizedDescription
        let typeName = String(reflecting: type(of: error))
        let lower = (typeName + " " + desc).lowercased()

        if desc.contains("私钥") { return desc }
        if lower.contains("connecttimeout") || lower.contains("timed out")
            || lower.contains("timeout") || desc.contains("超时") {
            return "连接超时 — 端口不通。检查端口是否正确、是否做了 NAT 映射 (外网 SSH 端口可能不是 22)"
        }
        if lower.contains("refused") || desc.contains("拒绝") {
            return "连接被拒绝 — 该端口上没有 SSH 服务, 检查端口 / NAT 映射"
        }
        if lower.contains("unreachable") || desc.contains("不可达") {
            return "网络不可达 — 检查地址是否正确"
        }
        if lower.contains("authentication") || desc.contains("认证") {
            return "认证失败 — 用户名 / 密码 / 私钥不正确"
        }
        if let local = error as? LocalizedError, let message = local.errorDescription {
            return message
        }
        return "连接失败: \(desc)"
    }

    func testAll() {
        Task { [weak self] in
            guard let self else { return }
            for host in self.hosts {
                _ = await self.test(host)
            }
        }
    }

    // MARK: 导入 / 导出

    func exportJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(hosts) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    @discardableResult
    func importJSON(_ text: String) -> Int {
        guard let data = text.data(using: .utf8),
              var imported = try? JSONDecoder().decode([SSHHostConfig].self, from: data),
              !imported.isEmpty else { return 0 }
        for host in imported {
            var item = host
            item.id = UUID()
            if hosts.contains(where: { $0.host == item.host && $0.port == item.port && $0.username == item.username }) {
                item.name = item.name.isEmpty ? item.host : item.displayName + " 副本"
            }
            hosts.append(item)
        }
        save()
        return imported.count
    }
}