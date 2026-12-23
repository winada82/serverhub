import Foundation

// 安全说明: 连接信息一律从环境变量读取, 禁止把真实主机/账号/密码硬编码进源码
// (本仓库是公开的, 硬编码凭证等于泄露)。
//
// 用法:
//   SSH_PROBE_HOST=your-server.example SSH_PROBE_PORT=22 \
//   SSH_PROBE_USER=testuser SSH_PROBE_PASSWORD='...' \
//   (或 SSH_PROBE_KEY_FILE=/path/to/key) \
//   swift run sshprobe
//
// 可选: SSH_PROBE_PIN="ssh-ed25519 SHA256:..." 固定主机密钥

func env(_ name: String) -> String? {
    let v = ProcessInfo.processInfo.environment[name]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return (v?.isEmpty == false) ? v : nil
}

guard let host = env("SSH_PROBE_HOST"),
      let username = env("SSH_PROBE_USER") else {
    fputs("""
    缺少连接参数。请通过环境变量提供 (不要写死在代码里):
      SSH_PROBE_HOST     必填, 主机名或 IP
      SSH_PROBE_PORT     可选, 默认 22
      SSH_PROBE_USER     必填, SSH 用户名
      SSH_PROBE_PASSWORD 可选, 密码认证
      SSH_PROBE_KEY_FILE 可选, 私钥文件路径 (优先于密码)
      SSH_PROBE_PIN      可选, "算法 SHA256:指纹" 固定主机密钥

    """, stderr)
    exit(2)
}

let port = env("SSH_PROBE_PORT").flatMap(Int.init) ?? 22
let password = env("SSH_PROBE_PASSWORD") ?? ""
var privateKey = ""
if let keyFile = env("SSH_PROBE_KEY_FILE") {
    guard let keyText = try? String(contentsOfFile: keyFile, encoding: .utf8) else {
        fputs("无法读取私钥文件: \(keyFile)\n", stderr)
        exit(2)
    }
    privateKey = keyText
}
var pinned: [String: String] = [:]
if let pin = env("SSH_PROBE_PIN") {
    let parts = pin.split(separator: " ", maxSplits: 1)
    if parts.count == 2 { pinned[String(parts[0])] = String(parts[1]) }
}

let info = SSHConnectionInfo(
    host: host,
    port: port,
    username: username,
    password: password,
    privateKey: privateKey,
    pinnedHostKeys: pinned
)

// MARK: A) wrapped exec (app 实际路径): 每次新连接, 5 次 — 验证 { } 修复 + 重试
print("=== A) WRAPPED FRESH (5x, new conn each) ===")
for i in 1...5 {
    do {
        let c = DirectSSHClient(info: info)
        try await c.connect()
        let r = try await c.exec(command: "echo A\(i)_OK && hostname", cwd: nil)
        print("A[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")]")
        c.close()
    } catch {
        print("A[\(i)] FAILED: \(error)")
    }
}

// MARK: B) wrapped exec 复用: 1 连接, 6 次 — 验证同连接重试
print("=== B) WRAPPED REUSE (1 conn, 6 execs) ===")
do {
    let c = DirectSSHClient(info: info)
    try await c.connect()
    for i in 1...6 {
        let r = try await c.exec(command: "echo B\(i) && pwd", cwd: nil)
        print("B[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")]")
    }
    c.close()
} catch {
    print("B FAILED: \(error)")
}

// MARK: C) cwd 跟踪: cd /tmp 后 pwd, 再 cd 回来
print("=== C) CWD TRACKING ===")
do {
    let c = DirectSSHClient(info: info)
    try await c.connect()
    let r1 = try await c.exec(command: "cd /tmp", cwd: nil)
    print("C[cd /tmp] out=[\(r1.stdout)] cwd=[\(r1.cwd ?? "nil")]")
    let r2 = try await c.exec(command: "pwd", cwd: r1.cwd)
    print("C[pwd] out=[\(r2.stdout)] cwd=[\(r2.cwd ?? "nil")]")
    c.close()
} catch {
    print("C FAILED: \(error)")
}

print("=== PROBE DONE ===")
