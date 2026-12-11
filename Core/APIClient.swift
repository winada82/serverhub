import Foundation

/// 轻量 HTTP 客户端: 与服务器 Agent 通信
struct APIClient {

    enum APIError: LocalizedError {
        case badURL(String)
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .badURL(let host): return "服务器地址无效: \(host)"
            case .http(let code):   return "服务器返回 HTTP \(code)"
            }
        }
    }

    private func makeURL(config: ServerConfig, path: String) throws -> URL {
        guard !config.host.isEmpty else { throw APIError.badURL(config.host) }
        var components = URLComponents()
        components.scheme = config.useHTTPS ? "https" : "http"
        components.host = config.host
        components.port = config.port
        components.path = path
        guard let url = components.url else { throw APIError.badURL(config.host) }
        return url
    }

    private func authedRequest(config: ServerConfig, url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !config.token.isEmpty {
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: 监控数据

    func fetchMetrics(config: ServerConfig) async throws -> ServerMetrics {
        let url = try makeURL(config: config, path: "/api/v1/metrics")
        let (data, response) = try await URLSession.shared.data(for: authedRequest(config: config, url: url))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        return try JSONDecoder().decode(ServerMetrics.self, from: data)
    }

    // MARK: 服务管理

    func fetchServices(config: ServerConfig) async throws -> [ServiceItem] {
        let url = try makeURL(config: config, path: "/api/v1/services")
        let (data, response) = try await URLSession.shared.data(for: authedRequest(config: config, url: url))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        struct Wrapper: Codable { var services: [ServiceItem] }
        return try JSONDecoder().decode(Wrapper.self, from: data).services
    }

    func serviceAction(config: ServerConfig, name: String, action: String) async throws -> (Bool, String, [ServiceItem]) {
        let url = try makeURL(config: config, path: "/api/v1/services/action")
        var request = authedRequest(config: config, url: url)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(["name": name, "action": action])
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        struct Wrapper: Codable { var ok: Bool; var message: String; var services: [ServiceItem] }
        let result = try JSONDecoder().decode(Wrapper.self, from: data)
        return (result.ok, result.message, result.services)
    }

    // MARK: AI 推理检测

    func fetchAI(config: ServerConfig) async throws -> AIInfo {
        let url = try makeURL(config: config, path: "/api/v1/ai")
        let (data, response) = try await URLSession.shared.data(for: authedRequest(config: config, url: url))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        return try JSONDecoder().decode(AIInfo.self, from: data)
    }

    // MARK: Docker 容器

    func fetchContainers(config: ServerConfig) async throws -> [ContainerItem] {
        let url = try makeURL(config: config, path: "/api/v1/containers")
        let (data, response) = try await URLSession.shared.data(for: authedRequest(config: config, url: url))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        struct Wrapper: Codable { var containers: [ContainerItem] }
        return try JSONDecoder().decode(Wrapper.self, from: data).containers
    }

    // MARK: 终端 (通过 Agent 执行命令)

    func exec(config: ServerConfig, command: String) async throws -> ExecResult {
        let url = try makeURL(config: config, path: "/api/v1/exec")
        var request = authedRequest(config: config, url: url)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(["command": command])
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError.http(http.statusCode)
        }
        return try JSONDecoder().decode(ExecResult.self, from: data)
    }
}
