import Foundation
import Combine

// MARK: - SSH 终端 (通过 Agent 执行命令)

@MainActor
final class SSHStore: ObservableObject {

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isInput: Bool
        let isError: Bool
    }

    @Published var lines: [Line] = []
    @Published var isRunning = false

    var quickCommands: [String] {
        ["uptime", "df -h", "free -h", "docker ps", "nvidia-smi",
         "top -bn1 | head -15", "ip a", "last -n 5"]
    }

    func run(config: ServerConfig, command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        isRunning = true
        lines.append(Line(text: "$ \(trimmed)", isInput: true, isError: false))

        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await APIClient().exec(config: config, command: trimmed)
                if !result.stdout.isEmpty {
                    self.lines.append(Line(text: result.stdout, isInput: false, isError: false))
                }
                if !result.stderr.isEmpty {
                    self.lines.append(Line(text: result.stderr, isInput: false, isError: true))
                }
                if result.stdout.isEmpty && result.stderr.isEmpty {
                    self.lines.append(Line(text: "(无输出, 退出码 \(result.code))", isInput: false, isError: false))
                }
            } catch {
                self.lines.append(Line(text: "错误: \(error.localizedDescription)", isInput: false, isError: true))
            }
            self.isRunning = false
        }
    }

    func clear() { lines = [] }
}

// MARK: - 服务管理

@MainActor
final class ServicesStore: ObservableObject {
    @Published var services: [ServiceItem] = []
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

    /// qBittorrent 会话 cookie (动态名称如 QBT_SID_8085, 手动解析并附加到后续请求)
    private var cookieHeader: String?

    private var pollTask: Task<Void, Never>?
    private let cookieSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage()
        config.httpShouldSetCookies = true
        return URLSession(configuration: config)
    }()

    init() {
        config = QBConfigStore.load()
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

    func start() {
        pollTask?.cancel()
        guard !config.host.isEmpty else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// 归一化用户输入的地址, 兼容 "nasss.cn" / "nasss.cn:8085" / "https://nasss.cn:8085" / 带路径 等写法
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

    func refresh(autoRetryOnATS: Bool = true) async {
        guard let base = baseURL() else { return }
        isLoading = true
        do {
            // 登录: qBittorrent 成功返回 200/204, 失败返回 403, 会话 cookie 在 Set-Cookie 头里
            if !isLoggedIn {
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

            let (transferData, transferResponse) = try await getWithCookie(base.appendingPathComponent("/api/v2/transfer/info"))
            if let http = transferResponse as? HTTPURLResponse, http.statusCode == 403 {
                isLoggedIn = false
                cookieHeader = nil
                throw NSError(domain: "QB", code: 403, userInfo: [NSLocalizedDescriptionKey: "会话已过期, 稍后自动重连"])
            }
            transfer = try JSONDecoder().decode(QBTransferInfo.self, from: transferData)

            let (torrentData, _) = try await getWithCookie(base.appendingPathComponent("/api/v2/torrents/info"))
            torrents = (try? JSONDecoder().decode([QBTorrent].self, from: torrentData)) ?? []

            lastError = nil
        } catch let urlError as URLError where urlError.code == .appTransportSecurityRequiresSecureConnection, autoRetryOnATS, !config.useHTTPS {
            // ATS 拦截了明文 http (部分签名工具会丢失 ATS 白名单), 自动升级为 https 重试一次
            var updated = config
            updated.useHTTPS = true
            config = updated
            QBConfigStore.save(updated)
            isLoading = false
            await refresh(autoRetryOnATS: false)
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            // 任务取消, 静默忽略
        } catch is CancellationError {
            // 任务取消, 静默忽略
        } catch {
            let where_ = baseURL().map { "\($0.scheme ?? "?")://\($0.host ?? "?"):\($0.port ?? 0)" } ?? "未配置"
            lastError = "\(error.localizedDescription)\n请求地址: \(where_)"
            isLoggedIn = false
            cookieHeader = nil
        }
        isLoading = false
    }
}