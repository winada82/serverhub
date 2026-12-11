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

    private func baseURL() -> URL? {
        guard !config.host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = config.useHTTPS ? "https" : "http"
        components.host = config.host
        components.port = config.port
        return components.url
    }

    func refresh() async {
        guard let base = baseURL() else { return }
        isLoading = true
        do {
            // 登录 (qBittorrent 用 SID cookie 保持会话, 重复登录会自动续用)
            if !isLoggedIn {
                var loginRequest = URLRequest(url: base.appendingPathComponent("/api/v2/auth/login"))
                loginRequest.httpMethod = "POST"
                loginRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                let user = config.username.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                let pass = config.password.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                loginRequest.httpBody = "username=\(user)&password=\(pass)".data(using: .utf8)
                let (_, response) = try await cookieSession.data(for: loginRequest)
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    isLoggedIn = true
                } else {
                    throw NSError(domain: "QB", code: 401, userInfo: [NSLocalizedDescriptionKey: "登录失败, 请检查用户名密码"])
                }
            }

            let (transferData, _) = try await cookieSession.data(from: base.appendingPathComponent("/api/v2/transfer/info"))
            transfer = try JSONDecoder().decode(QBTransferInfo.self, from: transferData)

            let (torrentData, _) = try await cookieSession.data(from: base.appendingPathComponent("/api/v2/torrents/info"))
            torrents = (try? JSONDecoder().decode([QBTorrent].self, from: torrentData)) ?? []

            lastError = nil
        } catch {
            lastError = error.localizedDescription
            isLoggedIn = false
        }
        isLoading = false
    }
}
