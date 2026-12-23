import Foundation

/// 命令补全引擎: 从本地历史 / 命令片段 / 远程命令列表生成补全候选,
/// 配合终端屏幕回显的"当前输入行"实现 app 内补全 (不依赖远程 tab 键)。
struct CommandCompletion {
    struct Source {
        var history: [String] = []
        var snippets: [String] = []
        var remoteCommands: [String] = []
    }

    /// 生成补全候选: 候选必须严格长于当前词且以其为前缀; 历史优先 (最近的排前面)
    static func suggestions(for word: String, source: Source, limit: Int = 8) -> [String] {
        guard word.count >= 1 else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        func add(_ cmd: String) {
            guard cmd.count > word.count, cmd.hasPrefix(word), !seen.contains(cmd) else { return }
            seen.insert(cmd)
            out.append(cmd)
        }
        let separators: Set<Character> = [" ", "|", ";", "&", "(", ")"]
        for line in source.history.reversed() {
            for tok in line.split(whereSeparator: { separators.contains($0) }) {
                add(String(tok))
                if out.count >= limit { return out }
            }
        }
        for s in source.snippets {
            if let first = s.split(separator: " ").first {
                add(String(first))
            }
            if out.count >= limit { return out }
        }
        for c in source.remoteCommands {
            add(c)
            if out.count >= limit { return out }
        }
        return out
    }

    /// 从屏幕当前行文本提取"正在输入的词": 去掉提示符后取最后一段空白分隔的片段
    static func currentWord(lineText: String) -> String {
        var s = lineText
        for marker in ["$ ", "# ", "> ", "% "] {
            if let r = s.range(of: marker, options: .backwards) {
                s = String(s[r.upperBound...])
                break
            }
        }
        return s.split(whereSeparator: { $0 == " " || $0 == "\t" }).last.map(String.init) ?? ""
    }

    // MARK: 远程命令列表缓存 (按主机, 7 天有效)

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