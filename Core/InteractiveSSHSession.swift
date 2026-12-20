import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Crypto

// MARK: - 交互式 SSH 会话 (PTY + shell, 支持 codex/vim/top 等 TUI 程序)

final class InteractiveSSHSession {
    enum SessionError: LocalizedError {
        case notConnected
        case ptyRejected
        case shellFailed
        case disconnected

        var errorDescription: String? {
            switch self {
            case .notConnected:
                return "SSH 未连接"
            case .ptyRejected:
                return "服务器拒绝了 PTY (伪终端) 请求"
            case .shellFailed:
                return "远程 shell 启动失败"
            case .disconnected:
                return "SSH 会话已断开"
            }
        }
    }

    /// 远程输出 (stdout+stderr 合并), 主线程回调
    var onData: ((Data) -> Void)?
    /// 进程退出状态, 主线程回调
    var onExit: ((Int) -> Void)?
    /// 连接断开, 主线程回调
    var onDisconnect: (() -> Void)?

    private let info: SSHConnectionInfo
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private var sshHandler: NIOSSHHandler?
    private var childChannel: Channel?

    private let cols: Int
    private let rows: Int

    init(info: SSHConnectionInfo, cols: Int = 80, rows: Int = 24) {
        self.info = info
        self.cols = max(20, cols)
        self.rows = max(5, rows)
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    var isConnected: Bool {
        channel?.isActive == true && childChannel?.isActive == true
    }

    /// 建立连接 + 分配 PTY + 启动 shell。成功后即可双向收发字节。
    func start() async throws {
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

        let childPromise = connected.eventLoop.makePromise(of: Channel.self)
        let readyPromise = connected.eventLoop.makePromise(of: Void.self)

        try await connected.eventLoop.submit { [weak self] in
            guard let self else { return }
            self.sshHandler?.createChannel(childPromise, channelType: .session) { childChannel, _ in
                childChannel.eventLoop.makeCompletedFuture {
                    try childChannel.pipeline.syncOperations.addHandler(
                        InteractiveSSHChildHandler(
                            cols: self.cols,
                            rows: self.rows,
                            readyPromise: readyPromise,
                            onOutput: { data in
                                DispatchQueue.main.async { self.onData?(data) }
                            },
                            onExit: { code in
                                DispatchQueue.main.async { self.onExit?(code) }
                            },
                            onReply: { data in
                                self.send(data)
                            },
                            onInactive: {
                                DispatchQueue.main.async { self.onDisconnect?() }
                            }
                        )
                    )
                }
            }
        }.get()

        let child = try await childPromise.futureResult.get()
        childChannel = child

        // 等待 pty-req + shell 请求完成
        try await readyPromise.futureResult.get()
    }

    /// 发送 stdin 字节 (键盘输入)
    func send(_ data: Data) {
        guard !data.isEmpty, let child = childChannel, child.isActive else { return }
        let buffer = ByteBuffer(bytes: data)
        child.write(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
        child.flush()
    }

    /// 终端窗口尺寸变化 (window-change 通知)
    func resize(cols: Int, rows: Int) {
        guard let child = childChannel, child.isActive else { return }
        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: max(2, cols),
            terminalRowHeight: max(2, rows),
            terminalPixelWidth: max(2, cols) * 10,
            terminalPixelHeight: max(2, rows) * 18
        )
        child.triggerUserOutboundEvent(event, promise: nil)
    }

    func stop() {
        childChannel?.close(promise: nil)
        channel?.close(promise: nil)
        try? group.syncShutdownGracefully()
        childChannel = nil
        channel = nil
        sshHandler = nil
    }
}

// MARK: - 子通道处理器: pty-req -> shell, 双向字节流

final class InteractiveSSHChildHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let cols: Int
    private let rows: Int
    private let readyPromise: EventLoopPromise<Void>
    private let onOutput: (Data) -> Void
    private let onExit: (Int) -> Void
    private let onReply: (Data) -> Void
    private let onInactive: () -> Void

    private var shellRequested = false
    private var resolved = false
    private var finished = false

    init(
        cols: Int,
        rows: Int,
        readyPromise: EventLoopPromise<Void>,
        onOutput: @escaping (Data) -> Void,
        onExit: @escaping (Int) -> Void,
        onReply: @escaping (Data) -> Void,
        onInactive: @escaping () -> Void
    ) {
        self.cols = cols
        self.rows = rows
        self.readyPromise = readyPromise
        self.onOutput = onOutput
        self.onExit = onExit
        self.onReply = onReply
        self.onInactive = onInactive
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // 允许远端半关闭: 服务器发 EOF 时不立刻拆通道, 保住已缓冲的输出
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelActive(context: ChannelHandlerContext) {
        let ch = context.channel
        // 延迟一个事件循环周期, 确保子通道完全激活后再发请求
        ch.eventLoop.execute {
            // SSH 终端操作码: ISIG=42 ICANON=43 ECHO=45 ECHOE=46 ECHOK=47
            // IEXTEN=51 ECHOCTL=52 OPOST=55 TTY_OP_ISPEED=140 OSPEED=141
            let modes = SSHTerminalModes([
                SSHTerminalModes.Opcode(rawValue: 42): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ISIG
                SSHTerminalModes.Opcode(rawValue: 43): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ICANON
                SSHTerminalModes.Opcode(rawValue: 45): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ECHO
                SSHTerminalModes.Opcode(rawValue: 46): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ECHOE
                SSHTerminalModes.Opcode(rawValue: 47): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ECHOK
                SSHTerminalModes.Opcode(rawValue: 51): SSHTerminalModes.OpcodeValue(rawValue: 1),  // IEXTEN
                SSHTerminalModes.Opcode(rawValue: 52): SSHTerminalModes.OpcodeValue(rawValue: 1),  // ECHOCTL
                SSHTerminalModes.Opcode(rawValue: 55): SSHTerminalModes.OpcodeValue(rawValue: 1),  // OPOST
                SSHTerminalModes.Opcode(rawValue: 140): SSHTerminalModes.OpcodeValue(rawValue: 38400), // ISPEED
                SSHTerminalModes.Opcode(rawValue: 141): SSHTerminalModes.OpcodeValue(rawValue: 38400), // OSPEED
            ])
            ch.triggerUserOutboundEvent(
                SSHChannelRequestEvent.PseudoTerminalRequest(
                    wantReply: true,
                    term: "xterm-256color",
                    terminalCharacterWidth: self.cols,
                    terminalRowHeight: self.rows,
                    terminalPixelWidth: self.cols * 10,
                    terminalPixelHeight: self.rows * 18,
                    terminalModes: modes
                ),
                promise: nil
            )
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // pty-req 成功 -> 发送 shell 请求
        if event is ChannelSuccessEvent {
            if !shellRequested {
                shellRequested = true
                context.channel.triggerUserOutboundEvent(
                    SSHChannelRequestEvent.ShellRequest(wantReply: false),
                    promise: nil
                )
                resolveSuccess()
            }
            return
        }
        // pty-req 失败
        if event is ChannelFailureEvent {
            if !shellRequested {
                resolveFailure(InteractiveSSHSession.SessionError.ptyRejected)
            }
            return
        }
        if let exitEvent = event as? SSHChannelRequestEvent.ExitStatus {
            onExit(exitEvent.exitStatus)
            finish()
            return
        }
        if event is SSHChannelRequestEvent.ExitSignal {
            onExit(128)
            finish()
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let payload = self.unwrapInboundIn(data)
        if case .byteBuffer(var buffer) = payload.data {
            if let bytes = buffer.readData(length: buffer.readableBytes) {
                onOutput(bytes)
            }
        }
        // 终端处理器消费全部数据, 不再向下游转发
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !resolved {
            resolveFailure(InteractiveSSHSession.SessionError.disconnected)
        }
        finish()
        onInactive()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !resolved {
            resolveFailure(InteractiveSSHSession.SessionError.disconnected)
        }
        context.close(promise: nil)
    }

    private func resolveSuccess() {
        guard !resolved else { return }
        resolved = true
        readyPromise.succeed(())
    }

    private func resolveFailure(_ error: Error) {
        guard !resolved else { return }
        resolved = true
        readyPromise.fail(error)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
    }
}