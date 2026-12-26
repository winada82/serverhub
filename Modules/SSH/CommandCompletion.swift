import Foundation

/// 命令补全引擎 (Termius 风格)
/// - 候选来源: 本地历史 (整条命令) / 命令片段 / 远程命令列表
/// - 匹配分级: 整行前缀 > 词首前缀 > 模糊子序列
/// - 排序: 相关度 + 历史新近度 (同分时最近用过的排前面)
struct CommandCompletion {
    /// 候选来源
    enum Kind: String {
        case history      // 本地历史
        case remote       // 远程命令列表
        case snippet      // 命令片段

        var label: String {
            switch self {
            case .history: return "历史"
            case .remote: return "远程"
            case .snippet: return "片段"
            }
        }

        var symbolName: String {
            switch self {
            case .history: return "clock.arrow.circlepath"
            case .remote: return "terminal"
            case .snippet: return "text.badge.star"
            }
        }
    }

    /// 一个候选
    struct Candidate: Identifiable, Equatable {
        var id: String { text }
        /// 候选文本 (历史/片段为整条命令, 远程命令为单个命令名)
        let text: String
        let kind: Kind
        let score: Double
    }

    /// 候选来源数据
    struct Source {
        /// 历史命令, 旧 -> 新 (末尾最新)
        var history: [String] = []
        /// 自定义 + 内置片段
        var snippets: [String] = []
        /// 远程命令列表
        var remoteCommands: [String] = []
    }

    // MARK: - 提示符处理

    private static let promptMarkers = ["$ ", "# ", "> ", "% "]

    /// 去掉行首 shell 提示符, 返回用户真正输入的部分。
    /// 取"首次出现"的标记, 避免把命令里的 "# 注释" / "$VAR" 当成提示符。
    static func stripPrompt(_ line: String) -> String {
        var cut: String.Index?
        for marker in promptMarkers {
            guard let range = line.range(of: marker) else { continue }
            if cut == nil || range.lowerBound < cut! { cut = range.upperBound }
        }
        guard let index = cut else { return line }
        return String(line[index...])
    }

    /// 当前正在输入的词: 当前行去掉提示符后的最后一段空白分隔片段
    static func currentWord(lineText: String) -> String {
        let s = stripPrompt(lineText)
        return s.split(whereSeparator: { $0 == " " || $0 == "\t" }).last.map(String.init) ?? ""
    }

    // MARK: - 候选生成

    /// 生成候选列表
    /// - Parameters:
    ///   - line: 当前输入行 (不含提示符)
    ///   - source: 候选来源
    ///   - limit: 最多返回多少条
    static func candidates(for line: String, source: Source, limit: Int = 8) -> [Candidate] {
        let cleanLine = line.trimmingCharacters(in: .whitespaces)
        guard !cleanLine.isEmpty else { return [] }
        // 行尾是空格 = 正在输入新词, 没有可补全的部分
        guard !line.hasSuffix(" "), !line.hasSuffix("\t") else { return [] }
        let lastWord = cleanLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).last.map(String.init) ?? ""

        var seen = Set<String>()
        var scored: [Candidate] = []

        func consider(_ raw: String, _ kind: Kind, _ bonus: Double) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !seen.contains(text) else { return }
            seen.insert(text)
            guard let base = bestScore(line: cleanLine, lastWord: lastWord, candidate: text) else { return }
            scored.append(Candidate(text: text, kind: kind, score: base + bonus))
        }

        // 历史: 越新权重越高 (history 末尾是最新)
        let history = source.history
        for (index, command) in history.enumerated() {
            let recency = min(60.0, Double(history.count - index) * 0.8)
            consider(command, .history, 30 + recency)
        }
        // 片段
        for snippet in source.snippets {
            consider(snippet, .snippet, 15)
        }
        // 远程命令
        for command in source.remoteCommands {
            consider(command, .remote, 0)
        }

        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 { return lhs.score > rhs.score }
            if lhs.text.count != rhs.text.count { return lhs.text.count < rhs.text.count }
            return lhs.text < rhs.text
        }
        return Array(scored.prefix(limit))
    }

    /// 取整行匹配与"最后一个词"匹配中更好的一个分数
    private static func bestScore(line: String, lastWord: String, candidate: String) -> Double? {
        var best: Double?
        if let score = score(needle: line, candidate: candidate) {
            best = score
        }
        if !lastWord.isEmpty, lastWord != line {
            if let score = score(needle: lastWord, candidate: candidate) {
                best = max(best ?? 0, score * 0.92)
            }
        }
        return best
    }

    /// 单个 needle 对候选的匹配分数 (nil = 不匹配)
    private static func score(needle: String, candidate: String) -> Double? {
        let n = needle.lowercased()
        guard !n.isEmpty else { return nil }
        let hay = candidate.lowercased()

        // 1. 前缀匹配 (正在输入整条命令的前缀)
        if hay.hasPrefix(n) {
            return 1000.0 - Double(candidate.count - needle.count) * 0.2
        }

        // 2. 词首匹配 (输入到某个参数的位置)
        let tokens = candidate.split(separator: " ").map(String.init)
        if let index = tokens.firstIndex(where: { $0.lowercased().hasPrefix(n) }) {
            return 640.0 - Double(index) * 30.0 - Double(tokens[index].count - needle.count) * 0.2
        }

        // 3. 模糊子序列匹配 (cd /var/log -> clear)
        if let gaps = fuzzyGaps(needle: n, haystack: hay) {
            return 400.0 - Double(gaps) * 1.5 - Double(candidate.count - needle.count) * 0.1
        }
        return nil
    }

    /// 子序列匹配的间隔代价 (越大越不相关), 不匹配返回 nil
    private static func fuzzyGaps(needle: String, haystack: String) -> Int? {
        var gaps = 0
        var cursor = haystack.startIndex
        for ch in needle {
            guard let found = haystack[cursor...].firstIndex(of: ch) else { return nil }
            gaps += haystack.distance(from: cursor, to: found)
            cursor = haystack.index(after: found)
        }
        return gaps
    }

    // MARK: - 远程命令列表缓存 (按主机, 7 天有效)

    private static func cacheKey(_ hostId: String) -> String { "serverhub.ssh.rcmd.\(hostId)" }
    private static let cacheTTL: TimeInterval = 7 * 86400

    private struct CacheEntry: Codable {
        var ts: Date
        var commands: [String]
    }

    static func cachedCommands(hostId: String) -> [String]? {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: cacheKey(hostId)),
              let entry = try? JSONDecoder().decode(CacheEntry.self, from: data),
              Date().timeIntervalSince(entry.ts) < cacheTTL else { return nil }
        return entry.commands
    }

    static func saveCommands(_ commands: [String], hostId: String) {
        let entry = CacheEntry(ts: Date(), commands: commands)
        if let data = try? JSONEncoder().encode(entry) {
            UserDefaults.standard.set(data, forKey: cacheKey(hostId))
        }
    }

    /// 用独立 exec 连接抓取远程命令列表 (best effort, 不占用 PTY 会话)
    static func fetchRemoteCommands(host: SSHHostConfig) async -> [String] {
        let info = SSHConnectionInfo(
            host: host.trimmedHost,
            port: host.port > 0 ? host.port : 22,
            username: host.username.isEmpty ? "root" : host.username,
            password: host.password,
            privateKey: host.privateKey,
            pinnedHostKeys: host.pinnedHostKeys
        )
        let client = DirectSSHClient(info: info)
        do {
            let result = try await client.exec(
                command: "{ bash -c 'compgen -c' 2>/dev/null || ls /bin /sbin /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin 2>/dev/null; } | sort -u",
                cwd: nil
            )
            client.close()
            let cmds = result.stdout
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .filter { !$0.isEmpty && !$0.contains("/") && $0.count > 1 }
            return cmds.count >= 50 && cmds.count <= 20000 ? cmds : []
        } catch {
            client.close()
            return []
        }
    }
}
