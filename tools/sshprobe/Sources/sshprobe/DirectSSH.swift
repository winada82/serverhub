import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Crypto

// MARK: - 直连 SSH 客户端 (基于 Apple swift-nio-ssh, 不走 Agent 9800)

struct SSHConnectionInfo: Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var privateKey: String = ""
}

struct DirectSSHExecResult {
    var stdout: String
    var stderr: String
    var exitCode: Int
    var cwd: String?
}

enum DirectSSHError: LocalizedError {
    case notConnected
    case authenticationNotSupported
    case invalidResponse
    case keyProblem(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "SSH 连接已断开"
        case .authenticationNotSupported:
            return "服务器不接受密码认证, 请检查用户名和密码"
        case .invalidResponse:
            return "SSH 返回了无法解析的数据"
        case .keyProblem(let message):
            return message
        }
    }
}

final class DirectSSHClient {
    private let group: MultiThreadedEventLoopGroup
    private let info: SSHConnectionInfo

    private var channel: Channel?
    private var sshHandler: NIOSSHHandler?

    init(info: SSHConnectionInfo) {
        self.info = info
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    var isConnected: Bool {
        channel?.isActive == true
    }

    func connect() async throws {
        if let channel, channel.isActive { return }
        guard !info.host.isEmpty else { throw DirectSSHError.notConnected }

        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .connectTimeout(.seconds(12))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHClientConfiguration(
                        userAuthDelegate: DirectSSHPasswordDelegate(
                            username: self.info.username,
                            password: self.info.password,
                            privateKeyText: self.info.privateKey
                        ),
                        serverAuthDelegate: DirectSSHHostKeyDelegate()
                    )
                    let ssh = NIOSSHHandler(
                        role: .client(configuration),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    self.sshHandler = ssh
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(DirectSSHFailureHandler())
                }
            }

        let connected = try await bootstrap.connect(host: info.host, port: info.port).get()
        channel = connected
    }

    func exec(command: String, cwd: String?, wrap: Bool = true, maxAttempts: Int = 3) async throws -> DirectSSHExecResult {
        let attempts = wrap ? maxAttempts : 1
        for attempt in 0..<attempts {
            if channel?.isActive != true {
                try await connect()
            }
            guard let channel, let ssh = sshHandler else {
                throw DirectSSHError.notConnected
            }

            let resultPromise = channel.eventLoop.makePromise(of: DirectSSHExecResult.self)
            let childPromise = channel.eventLoop.makePromise(of: Channel.self)
            let script = wrap ? Self.wrappedScript(command: command, cwd: cwd) : command

            try await channel.eventLoop.submit {
                ssh.createChannel(childPromise, channelType: .session) { childChannel, _ in
                    childChannel.eventLoop.makeCompletedFuture {
                        try childChannel.pipeline.syncOperations.addHandler(
                            DirectSSHExecHandler(command: script, resultPromise: resultPromise)
                        )
                    }
                }
            }.get()

            let child = try await childPromise.futureResult.get()
            _ = child
            let result = try await resultPromise.futureResult.get()
            let parsed = Self.parsingMarker(result)

            // wrap:true 时靠 __SERVERHUB_CWD__ marker 检测截断并重试; wrap:false 单次返回 (诊断用)
            if !wrap || parsed.cwd != nil || attempt == attempts - 1 {
                return parsed
            }
        }
        throw DirectSSHError.invalidResponse
    }

    func close() {
        channel?.close(promise: nil)
        try? group.syncShutdownGracefully()
        channel = nil
        sshHandler = nil
    }

    // MARK: 包装命令: 保持 cwd, 并回传当前目录

    static func wrappedScript(command: String, cwd: String?) -> String {
        let cdLine: String
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let escaped = cwd.replacingOccurrences(of: "'", with: "'\\''")
            cdLine = "cd -- '\(escaped)'"
        } else {
            cdLine = "cd -- \"$HOME\""
        }
        // 多行脚本: 避开 bash 的 `{ }` 分组语法 (bash 要求 `}` 前必须有 `;`, 而命令以 `;`
        // 结尾时又会变成 `;;` 报错)。每行是独立命令, `$?` 正确捕获命令退出码,
        // 且命令内的 cwd 变化会反映到 marker (同一 shell, 非子 shell)。
        let script = [
            cdLine,
            command,
            "__sh=$?",
            "printf '\\n__SERVERHUB_CWD__:%s\\n' \"$PWD\"",
            "exit $__sh",
        ].joined(separator: "\n")
        // 线路命令只含安全字符 ([A-Za-z0-9+/=] 加 echo/管道/base64/bash)
        let payload = Data(script.utf8).base64EncodedString()
        return "echo \(payload) | base64 -d | bash"
    }

    static func parsingMarker(_ result: DirectSSHExecResult) -> DirectSSHExecResult {
        var output = result
        let marker = "\n__SERVERHUB_CWD__:"
        guard let range = output.stdout.range(of: marker)
                ?? output.stdout.range(of: "__SERVERHUB_CWD__:") else {
            return output
        }
        let cwd = String(output.stdout[range.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        output.stdout = String(output.stdout[..<range.lowerBound])
        output.cwd = cwd.isEmpty ? nil : cwd
        return output
    }
}

// MARK: - NIO 处理器

final class DirectSSHPasswordDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let password: String
    private let privateKey: NIOSSHPrivateKey?
    private let keyProblem: String?

    init(username: String, password: String, privateKeyText: String = "") {
        self.username = username.isEmpty ? "root" : username
        self.password = password

        let trimmedKey = privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            self.privateKey = nil
            self.keyProblem = nil
        } else {
            do {
                self.privateKey = try OpenSSHKeyParser.parse(trimmedKey)
                self.keyProblem = nil
            } catch {
                self.privateKey = nil
                self.keyProblem = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        // 优先使用私钥认证
        if let privateKey, availableMethods.contains(.publicKey) {
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .privateKey(.init(privateKey: privateKey))
                )
            )
            return
        }

        // 密码认证
        if availableMethods.contains(.password) {
            nextChallengePromise.succeed(
                NIOSSHUserAuthenticationOffer(
                    username: username,
                    serviceName: "",
                    offer: .password(.init(password: password))
                )
            )
            return
        }

        if let keyProblem {
            nextChallengePromise.fail(DirectSSHError.keyProblem(keyProblem))
            return
        }

        nextChallengePromise.fail(DirectSSHError.authenticationNotSupported)
    }
}

// MARK: - OpenSSH 私钥解析 (ed25519, 未加密)

enum OpenSSHKeyParseError: LocalizedError {
    case notOpenSSHFormat
    case encryptedKey(String)
    case unsupportedAlgorithm(String)
    case malformedKey

    var errorDescription: String? {
        switch self {
        case .notOpenSSHFormat:
            return "私钥格式无法识别, 请粘贴 OPENSSH PRIVATE KEY 格式的内容"
        case .encryptedKey(let cipher):
            return "私钥已加密 (\(cipher)), 暂不支持带口令的私钥, 请改用账号密码登录"
        case .unsupportedAlgorithm(let algorithm):
            return "暂不支持的私钥算法: \(algorithm) (目前支持 ssh-ed25519)"
        case .malformedKey:
            return "私钥内容不完整或已损坏"
        }
    }
}

struct OpenSSHKeyParser {
    private struct ByteReader {
        let bytes: [UInt8]
        var offset: Int

        init(_ data: Data, offset: Int = 0) {
            self.bytes = [UInt8](data)
            self.offset = offset
        }

        mutating func readUInt32() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw OpenSSHKeyParseError.malformedKey }
            let value = UInt32(bytes[offset]) << 24
                | UInt32(bytes[offset + 1]) << 16
                | UInt32(bytes[offset + 2]) << 8
                | UInt32(bytes[offset + 3])
            offset += 4
            return value
        }

        mutating func readLengthPrefixedData() throws -> Data {
            let length = try readUInt32()
            guard Int(length) <= bytes.count - offset else { throw OpenSSHKeyParseError.malformedKey }
            let slice = Array(bytes[offset..<offset + Int(length)])
            offset += Int(length)
            return Data(slice)
        }

        mutating func readLengthPrefixedString() throws -> String {
            String(decoding: try readLengthPrefixedData(), as: UTF8.self)
        }
    }

    /// 解析 OpenSSH 格式私钥 (未加密), 目前支持 ssh-ed25519
    static func parse(_ text: String) throws -> NIOSSHPrivateKey {
        let base64Body = text
            .components(separatedBy: .newlines)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("-----")
            }
            .joined()
            .replacingOccurrences(of: " ", with: "")

        guard let data = Data(base64Encoded: base64Body), data.count > 24 else {
            throw OpenSSHKeyParseError.notOpenSSHFormat
        }

        let magic = Array("openssh-key-v1\u{0000}".utf8)
        guard data.starts(with: magic) else {
            throw OpenSSHKeyParseError.notOpenSSHFormat
        }

        var reader = ByteReader(data, offset: magic.count)
        let cipher = try reader.readLengthPrefixedString()
        guard cipher == "none" else {
            throw OpenSSHKeyParseError.encryptedKey(cipher)
        }
        _ = try reader.readLengthPrefixedString() // kdfname
        _ = try reader.readLengthPrefixedString() // kdfoptions
        let keyCount = try reader.readUInt32()
        guard keyCount >= 1 else { throw OpenSSHKeyParseError.malformedKey }

        _ = try reader.readLengthPrefixedData() // 公钥 blob
        let privateBlob = try reader.readLengthPrefixedData()

        var privateReader = ByteReader(privateBlob)
        let check1 = try privateReader.readUInt32()
        let check2 = try privateReader.readUInt32()
        guard check1 == check2 else { throw OpenSSHKeyParseError.malformedKey }

        let keyType = try privateReader.readLengthPrefixedString()
        let publicKeyData = try privateReader.readLengthPrefixedData()
        let secretData = [UInt8](try privateReader.readLengthPrefixedData())

        switch keyType {
        case "ssh-ed25519":
            let seeds: [[UInt8]]
            if secretData.count == 64 {
                seeds = [Array(secretData[0..<32]), Array(secretData[32..<64])]
            } else if secretData.count == 32 {
                seeds = [secretData]
            } else {
                throw OpenSSHKeyParseError.malformedKey
            }

            for seed in seeds {
                guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(seed)) else { continue }
                if key.publicKey.rawRepresentation == publicKeyData {
                    return NIOSSHPrivateKey(ed25519Key: key)
                }
            }
            throw OpenSSHKeyParseError.malformedKey
        default:
            throw OpenSSHKeyParseError.unsupportedAlgorithm(keyType)
        }
    }
}

final class DirectSSHHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        // 个人自用, 自动接受服务器主机指纹
        validationCompletePromise.succeed(())
    }
}

final class DirectSSHFailureHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

final class DirectSSHExecHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private let resultPromise: EventLoopPromise<DirectSSHExecResult>

    private var stdout = ""
    private var stderr = ""
    private var exitCode: Int?
    private var finished = false

    init(command: String, resultPromise: EventLoopPromise<DirectSSHExecResult>) {
        self.command = command
        self.resultPromise = resultPromise
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // 对齐 Apple 参考实现: 允许远端半关闭, 避免服务器发送 EOF 时通道被立即完全关闭,
        // 导致已缓冲的 stdout 数据丢失
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false)
        // 推迟到下一个事件循环周期再发送 exec 请求, 确保子通道与多路复用器
        // 完全激活后再写入, 避免命令在通道激活竞态中被截断或丢弃
        channel.eventLoop.execute {
            channel.triggerUserOutboundEvent(request, promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let payload = self.unwrapInboundIn(data)
        if case .byteBuffer(var buffer) = payload.data {
            let text = buffer.readString(length: buffer.readableBytes) ?? ""
            if payload.type == .channel {
                stdout += text
            } else {
                stderr += text
            }
            context.fireChannelRead(self.wrapInboundOut(buffer))
        } else {
            context.fireChannelRead(data)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? SSHChannelRequestEvent.ExitStatus {
            exitCode = event.exitStatus
            finish()
            return
        }
        if event is SSHChannelRequestEvent.ExitSignal {
            exitCode = exitCode ?? 128
            finish()
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        resultPromise.fail(DirectSSHError.notConnected)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = self.unwrapOutboundIn(data)
        context.write(
            self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))),
            promise: promise
        )
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        resultPromise.succeed(
            DirectSSHExecResult(stdout: stdout, stderr: stderr, exitCode: exitCode ?? -1, cwd: nil)
        )
    }
}