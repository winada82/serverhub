import Foundation

@main
struct Probe {
    static func main() async {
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

            let r1 = try await client.exec(command: "echo __SERVERHUB_SSH_OK__ && hostname", cwd: nil)
            print("=== R1 stdout begin ===")
            print(r1.stdout)
            print("=== R1 stdout end ===")
            print("=== R1 stderr begin ===")
            print(r1.stderr)
            print("=== R1 stderr end ===")
            print("=== R1 exit=\(r1.exitCode) cwd=\(r1.cwd ?? "nil") ===")

            let wrapped = DirectSSHClient.wrappedScript(command: "echo WRAPPED_OK && hostname", cwd: nil)
            print("=== wrapped script ===")
            print(wrapped)

            let r2 = try await client.exec(command: "echo WRAPPED_OK && hostname", cwd: nil)
            print("=== R2 stdout begin ===")
            print(r2.stdout)
            print("=== R2 stdout end ===")
            print("=== R2 stderr begin ===")
            print(r2.stderr)
            print("=== R2 stderr end ===")
            print("=== R2 exit=\(r2.exitCode) cwd=\(r2.cwd ?? "nil") ===")

            client.close()
            print("=== PROBE DONE ===")
        } catch {
            print("=== PROBE FAILED: \(error) ===")
            exit(1)
        }
    }
}