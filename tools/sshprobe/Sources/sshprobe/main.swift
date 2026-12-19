import Foundation

let info = SSHConnectionInfo(
    host: "fuxina.com",
    port: 18622,
    username: "root",
    password: "yanxin",
    privateKey: ""
)

// MARK: - 连接 1: 通道复用 + 逐字符诊断 + base64 修复验证
let client = DirectSSHClient(info: info)
do {
    try await client.connect()
    print("=== CONNECTED ===")

    // 1) 通道复用测试: 同一简单命令连续三次
    for label in ["FIRST", "SECOND", "THIRD"] {
        let r = try await client.exec(command: "echo \(label)_OK", cwd: nil, wrap: false)
        print("=== REUSE[\(label)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) ===")
    }

    // 2) 逐字符诊断 (wrap:false, 原样发送)
    let tests: [(String, String)] = [
        ("squote",    "echo 'q'"),
        ("dquote",    "echo \"q\""),
        ("dollar",    "echo $HOME"),
        ("backslash", "echo a\\b"),
        ("brace",     "echo {b}"),
        ("percent",   "echo %s"),
        ("semicolon", "echo a; echo b"),
    ]
    for (name, cmd) in tests {
        let r = try await client.exec(command: cmd, cwd: nil, wrap: false)
        print("=== CHAR[\(name)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) ===")
    }

    // 3) 长度测试: 200 位数字
    let longCmd = "echo " + String(repeating: "0123456789", count: 20)
    let rLong = try await client.exec(command: longCmd, cwd: nil, wrap: false)
    print("=== LEN200 out=[\(rLong.stdout)] err=[\(rLong.stderr)] exit=\(rLong.exitCode) ===")

    // 4) base64 修复验证 (wrap:true, 新 wrappedScript) — 同连接连续三次
    for i in 1...3 {
        let r = try await client.exec(command: "echo B64_FIX_OK && hostname", cwd: nil)
        print("=== B64FIX[\(i)] out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")] ===")
    }

    // 5) cwd 跟踪验证
    let rCwd = try await client.exec(command: "pwd", cwd: "/tmp")
    print("=== CWDCHECK out=[\(rCwd.stdout)] err=[\(rCwd.stderr)] exit=\(rCwd.exitCode) cwd=[\(rCwd.cwd ?? "nil")] ===")

    client.close()
    print("=== CONN1 DONE ===")
} catch {
    print("=== CONN1 FAILED: \(error) ===")
    client.close()
}

// MARK: - 连接 2: 新连接首条命令验证 base64 修复
let client2 = DirectSSHClient(info: info)
do {
    try await client2.connect()
    print("=== CONNECTED2 ===")
    let r = try await client2.exec(command: "echo B64_FIRST_OK && hostname", cwd: nil)
    print("=== B64FIRST out=[\(r.stdout)] err=[\(r.stderr)] exit=\(r.exitCode) cwd=[\(r.cwd ?? "nil")] ===")
    client2.close()
    print("=== PROBE DONE ===")
} catch {
    print("=== CONN2 FAILED: \(error) ===")
    print("=== PROBE DONE ===")
    exit(1)
}