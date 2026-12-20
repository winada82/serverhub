import Foundation

let info = SSHConnectionInfo(
    host: "fuxina.com",
    port: 18622,
    username: "root",
    password: "yanxin",
    privateKey: ""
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

// MARK: D) raw 竞态基线 (wrap:false, 不重试): 5 次 — 看 allowRemoteHalfClosure 是否改善
print("=== D) RAW RACE BASELINE (1 conn, 5 raw execs) ===")
do {
    let c = DirectSSHClient(info: info)
    try await c.connect()
    for i in 1...5 {
        let r = try await c.exec(command: "echo D\(i)", cwd: nil, wrap: false)
        print("D[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode)")
    }
    c.close()
} catch {
    print("D FAILED: \(error)")
}

print("=== PROBE DONE ===")