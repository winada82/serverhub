import Foundation

/// 轻量 HTTP 客户端: 从服务器 Agent 拉取监控数据
struct APIClient {

    enum APIError: LocalizedError {
        case badURL(String)

        var errorDescription: String? {
            switch self {
            case .badURL(let host):
                return "服务器地址无效: \(host)"
            }
        }
    }

    func fetchMetrics(config: ServerConfig) async throws -> ServerMetrics {
        guard !config.host.isEmpty else {
            throw APIError.badURL(config.host)
        }
        var components = URLComponents()
        components.scheme = config.useHTTPS ? "https" : "http"
        components.host = config.host
        components.port = config.port
        components.path = "/api/v1/metrics"

        guard let url = components.url else {
            throw APIError.badURL(config.host)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !config.token.isEmpty {
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }

        return try JSONDecoder().decode(ServerMetrics.self, from: data)
    }
}
