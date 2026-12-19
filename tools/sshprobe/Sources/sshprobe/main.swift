import Foundation

let info = SSHConnectionInfo(
    host: "fuxina.com",
    port: 18622,
    username: "root",
    password: "yanxin",
    privateKey: ""
)

// MARK: A) 原始复用测试: 1 连接, 10 条原始短命令 (wrap:false, 不重试) — 检验延迟触发是否修复竞态
print("=== A) RAW REUSE (1 conn, 10 raw execs) ===")
do {
    let c = DirectSSHClient(info: info)
    try await c.connect()
    for i in 1...10 {
        let r = try await c.exec(command: "echo RAW\(i)", cwd: nil, wrap: false)
        print("A[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode)")
    }
    c.close()
} catch {
    print("A FAILED: \(error)")
}

// MARK: B) 长度测试: 每次新连接 (raw, wrap:false) — 检测按长度截断
print("=== B) LENGTH (fresh conn each) ===")
for n in [20, 100, 400, 1000] {
    do {
        let c = DirectSSHClient(info: info)
        try await c.connect()
        let cmd = "echo " + String(repeating: "A", count: n)
        let r = try await c.exec(command: cmd, cwd: nil, wrap: false)
        let outLen = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).count
        print("B[\(n)] outLen=\(outLen) expect=\(n) exit=\(r.exitCode)")
        c.close()
    } catch {
        print("B[\(n)] FAILED: \(error)")
    }
}

// MARK: C) 完整修复测试: 每次新连接 (wrap:true = base64 + 延迟触发 + marker 重试)
print("=== C) WRAPPED FIX (fresh conn each, retry on) ===")
for i in 1...3 {
    do {
        let c = DirectSSHClient(info: info)
        try await c.connect()
        let r = try await c.exec(command: "echo FIX\(i)_OK && hostname", cwd: nil)
        print("C[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")]")
        c.close()
    } catch {
        print("C[\(i)] FAILED: \(error)")
    }
}

// MARK: D) 完整修复 + 复用: 1 连接, 6 条包装命令 (wrap:true, 重试) — 检验同连接重试
print("=== D) WRAPPED REUSE (1 conn, 6 wrapped execs, retry on) ===")
do {
    let c = DirectSSHClient(info: info)
    try await c.connect()
    for i in 1...6 {
        let r = try await c.exec(command: "echo W\(i) && pwd", cwd: nil)
        print("D[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")]")
    }
    c.close()
} catch {
    print("D FAILED: \(error)")
}

print("=== PROBE DONE ===")