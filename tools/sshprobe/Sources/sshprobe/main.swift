import Foundation

let info = SSHConnectionInfo(
    host: "fuxina.com",
    port: 18622,
    username: "root",
    password: "yanxin",
    privateKey: ""
)
let client = DirectSSHClient(info: info)
do {
    try await client.connect()
    print("=== CONNECTED ===")

    let wrapped = DirectSSHClient.wrappedScript(command: "echo WRAPPED_OK && hostname", cwd: nil)
    print("=== SCRIPT hex ===")
    print(wrapped.utf8.map { String(format: "%02x", $0) }.joined(separator: " "))

    let rRaw = try await client.exec(command: "echo RAW_OK && hostname", cwd: nil, wrap: false)
    print("=== RAW out=[\(rRaw.stdout)] err=[\(rRaw.stderr)] exit=\(rRaw.exitCode) ===")

    let rCmd = try await client.exec(command: "tr '\\0' '@' < /proc/$$/cmdline", cwd: nil, wrap: false)
    print("=== CMDLINE out=[\(rCmd.stdout)] err=[\(rCmd.stderr)] exit=\(rCmd.exitCode) ===")

    let rWrap = try await client.exec(command: "echo WRAPPED_OK && hostname", cwd: nil, wrap: true)
    print("=== WRAP out=[\(rWrap.stdout)] err=[\(rWrap.stderr)] exit=\(rWrap.exitCode) ===")

    client.close()
    print("=== PROBE DONE ===")
} catch {
    print("=== PROBE FAILED: \(error) ===")
    exit(1)
}