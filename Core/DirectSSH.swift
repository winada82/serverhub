import Foundation
import NIOCore
import NIOPosix
import NIOSSH

// MARK: - 直连 SSH 客户端 (基于 Apple swift-nio-ssh, 不走 Agent 9800)

struct SSHConnectionInfo: Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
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

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "SSH 连接已断开"
        case .authenticationNotSupported:
            return "服务器不接受密码认证, 请检查用户名和密码"
        case .invalidResponse:
            return "SSH 返回了无法解析的数据"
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
            .connectTimeout(TimeAmount(timeUnit: .seconds, duration: 12))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHClientConfiguration(
                        userAuthDelegate: DirectSSHPasswordDelegate(
                            username: self.info.username,
                            password: self.info.password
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

    func exec(command: String, cwd: String?) async throws -> DirectSSHExecResult {
        if channel?.isActive != true {
            try await connect()
        }
        guard let channel, let ssh = sshHandler else {
            throw DirectSSHError.notConnected
        }

        let resultPromise = channel.eventLoop.makePromise(of: DirectSSHExecResult.self)
        let childPromise = channel.eventLoop.makePromise(of: Channel.self)
        let script = Self.wrappedScript(command: command, cwd: cwd)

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
        return Self.parsingMarker(result)
    }

    func close() {
        channel?.close(promise: nil)
        try? group.syncShutdownGracefully()
        channel = nil
        sshHandler = nil
    }

    // MARK: 包装命令: 保持 cwd, 并回传当前目录

    static func wrappedScript(command: String, cwd: String?) -> String {
        let cdPrefix: String
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let escaped = cwd.replacingOccurrences(of: "'", with: "'\\''")
            cdPrefix = "cd -- '\(escaped)' && "
        } else {
            cdPrefix = "cd -- \"$HOME\" && "
        }
        return "\(cdPrefix){ \(command) }; __sh=$?; printf '\\n__SERVERHUB_CWD__:%s\\n' \"$PWD\"; exit $__sh"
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

    init(username: String, password: String) {
        self.username = username.isEmpty ? "root" : username
        self.password = password
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard availableMethods.contains(.password) else {
            nextChallengePromise.fail(DirectSSHError.authenticationNotSupported)
            return
        }

        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .password(.init(password: password))
            )
        )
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

    func channelActive(context: ChannelHandlerContext) {
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false)
        context.triggerUserOutboundEvent(request)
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