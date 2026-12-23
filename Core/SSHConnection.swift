import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Crypto

// MARK: - 主机密钥指纹

/// 服务器主机密钥的算法与 OpenSSH SHA256 指纹。
struct SSHHostKeyInfo: Equatable, Hashable {
    let algorithm: String
    let fingerprint: String

    init?(key: NIOSSHPublicKey) {
        let openSSH = String(openSSHPublicKey: key)
        let fields = openSSH.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard fields.count == 2,
              let blob = Data(base64Encoded: String(fields[1])) else {
            return nil
        }

        let digest = Data(SHA256.hash(data: blob))
        let encoded = digest.base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        self.algorithm = String(fields[0])
        self.fingerprint = "SHA256:\(encoded)"
    }

    init(algorithm: String, fingerprint: String) {
        self.algorithm = algorithm
        self.fingerprint = fingerprint
    }
}

/// 首次连接或服务器更换主机密钥时交给 UI 的确认信息。
struct SSHHostKeyChallenge: Identifiable, Equatable {
    let id = UUID()
    let host: String
    let port: Int
    let algorithm: String
    let fingerprint: String
    let previousFingerprint: String?

    var isChanged: Bool { previousFingerprint != nil }
}

extension SSHHostKeyChallenge {
    /// UI 确认框的统一文案
    var promptText: String {
        var text = "主机 \(host):\(port) 的密钥指纹：\n\(algorithm)  \(fingerprint)"
        if isChanged {
            text += "\n\n注意：与上次保存的指纹 (\(previousFingerprint ?? "未知")) 不一致！"
            text += "\n只有当你确认服务器重装过或更换过密钥时才应继续，否则可能是中间人攻击。"
        } else {
            text += "\n\n请与服务器上的指纹核对 (ssh-keygen -lf /etc/ssh/ssh_host_*.pub)，确认一致后再信任。"
        }
        return text
    }
}

struct SSHHostKeyValidationError: LocalizedError, Equatable {
    let challenge: SSHHostKeyChallenge

    var errorDescription: String? {
        if let previous = challenge.previousFingerprint {
            return "服务器主机密钥已变化（原 \(previous)，本次 \(challenge.fingerprint)）。确认是服务器重装或轮换密钥后再更新信任。"
        }
        return "尚未信任服务器主机密钥 \(challenge.algorithm) \(challenge.fingerprint)。请确认指纹后重连。"
    }
}

private final class SSHHostKeyValidationDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let host: String
    private let port: Int
    private let pinnedKeys: [String: String]
    private let lock = NSLock()
    private var validationError: SSHHostKeyValidationError?

    init(host: String, port: Int, pinnedKeys: [String: String]) {
        self.host = host
        self.port = port
        self.pinnedKeys = pinnedKeys
    }

    func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        guard let info = SSHHostKeyInfo(key: hostKey) else {
            validationCompletePromise.fail(SSHConnectionError.invalidHostKey)
            return
        }

        let previous = pinnedKeys[info.algorithm]
        if previous == info.fingerprint {
            validationCompletePromise.succeed(())
            return
        }

        let challenge = SSHHostKeyChallenge(
            host: host,
            port: port,
            algorithm: info.algorithm,
            fingerprint: info.fingerprint,
            previousFingerprint: previous
        )
        let error = SSHHostKeyValidationError(challenge: challenge)
        lock.lock()
        validationError = error
        lock.unlock()
        validationCompletePromise.fail(error)
    }

    func capturedError() -> SSHHostKeyValidationError? {
        lock.lock()
        defer { lock.unlock() }
        return validationError
    }
}

// MARK: - 共享 SSH 传输连接

enum SSHConnectionError: LocalizedError {
    case notConnected
    case closed
    case invalidHostKey

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "SSH 连接已断开"
        case .closed:
            return "SSH 连接已关闭"
        case .invalidHostKey:
            return "服务器返回了无法识别的主机密钥"
        }
    }
}

/// 一条 SSH 传输连接，可同时承载多个 exec 和 PTY session channel。
///
/// PTY、命令补全、连接测试共享同一条经过认证的 SSH 连接；某个 channel 结束
/// 不会断开其他 channel。连接意外断开后，下一次访问会自动重新握手。
final class SSHConnection {
    let info: SSHConnectionInfo

    private let group: MultiThreadedEventLoopGroup
    private let lock = NSLock()

    private var channel: Channel?
    private var sshHandler: NIOSSHHandler?
    private var ready = false
    private var closed = false
    private var connectTask: Task<Void, Error>?
    private var connectToken: UUID?

    init(info: SSHConnectionInfo) {
        self.info = info
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    deinit {
        close()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready && channel?.isActive == true && !closed
    }

    /// 建立 TCP、完成 SSH 主机密钥校验和用户认证。可被多个任务并发调用。
    func connect() async throws {
        let token = UUID()
        let task: Task<Void, Error> = {
            lock.lock()
            defer { lock.unlock() }

            if closed {
                return Task<Void, Error> { throw SSHConnectionError.closed }
            }
            if ready, channel?.isActive == true {
                return Task<Void, Error> { () }
            }
            if let connectTask {
                return connectTask
            }

            let created = Task<Void, Error> { [weak self] in
                guard let self else { throw SSHConnectionError.closed }
                try await self.establishConnection()
            }
            connectTask = created
            connectToken = token
            return created
        }()

        do {
            try await task.value
            clearConnectTask(ifMatching: token)
        } catch {
            clearConnectTask(ifMatching: token)
            throw error
        }
    }

    /// 在当前共享连接上打开一个 session channel（例如 exec 或 PTY shell）。
    func openSessionChannel(
        initializer: @escaping (Channel, SSHChannelType) -> EventLoopFuture<Void>
    ) async throws -> Channel {
        try await connect()
        do {
            return try await createSessionChannel(initializer: initializer)
        } catch {
            // 连接可能在 acquire 与创建 channel 之间断开；重建一次再试。
            if error is SSHHostKeyValidationError {
                throw error
            }
            invalidateTransport()
            try await connect()
            return try await createSessionChannel(initializer: initializer)
        }
    }

    /// 创建与传输连接同一 EventLoop 的 promise，供 child channel handler 使用。
    func makePromise<T>(of type: T.Type = T.self) throws -> EventLoopPromise<T> {
        let loop: EventLoop? = {
            lock.lock()
            defer { lock.unlock() }
            guard !closed, channel?.isActive == true, ready else { return nil }
            return channel?.eventLoop
        }()
        guard let loop else { throw SSHConnectionError.notConnected }
        return loop.makePromise(of: T.self)
    }

    /// 连接失效时清空 transport，但保留 EventLoopGroup 以便同一连接对象自动重连。
    func invalidateTransport() {
        lock.lock()
        ready = false
        channel = nil
        sshHandler = nil
        lock.unlock()
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        ready = false
        let oldChannel = channel
        let task = connectTask
        channel = nil
        sshHandler = nil
        connectTask = nil
        connectToken = nil
        lock.unlock()

        task?.cancel()
        oldChannel?.close(promise: nil)
        try? group.syncShutdownGracefully()
    }

    private func clearConnectTask(ifMatching token: UUID) {
        lock.lock()
        if connectToken == token {
            connectTask = nil
            connectToken = nil
        }
        lock.unlock()
    }

    private func establishConnection() async throws {
        guard !info.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHConnectionError.notConnected
        }

        lock.lock()
        let alreadyClosed = closed
        lock.unlock()
        if alreadyClosed { throw SSHConnectionError.closed }

        let hostKeyDelegate = SSHHostKeyValidationDelegate(
            host: info.host,
            port: info.port,
            pinnedKeys: info.pinnedHostKeys
        )
        let userAuthDelegate = DirectSSHPasswordDelegate(
            username: info.username,
            password: info.password,
            privateKeyText: info.privateKey
        )
        let baseBootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .connectTimeout(.seconds(12))

        // TCP keepalive 探测空闲期: 系统默认 (~2h) 远大于常见 NAT 超时 (1~5min),
        // 调到 30s 以维持 NAT 映射并更快发现死连接。
        #if canImport(Darwin)
        // Apple: TCP_KEEPALIVE (0x10) = keepalive idle 秒数
        let keepaliveOption = ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), 0x10)
        #else
        // Linux: TCP_KEEPIDLE (4)
        let keepaliveOption = ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), 0x4)
        #endif
        let bootstrap = baseBootstrap
            .channelOption(keepaliveOption, value: 30)
            .channelInitializer { [weak self] channel in
                channel.eventLoop.makeCompletedFuture {
                    let configuration = SSHClientConfiguration(
                        userAuthDelegate: userAuthDelegate,
                        serverAuthDelegate: hostKeyDelegate
                    )
                    let ssh = NIOSSHHandler(
                        role: .client(configuration),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(
                        SSHConnectionObserverHandler(onInactive: { [weak self, weak channel] in
                            guard let channel else { return }
                            self?.transportDidClose(channel)
                        })
                    )
                    self?.setTransport(channel: channel, handler: ssh)
                }
            }

        let connected: Channel
        do {
            connected = try await bootstrap.connect(host: info.host, port: info.port).get()
        } catch {
            throw error
        }

        do {
            let probePromise = connected.eventLoop.makePromise(of: Channel.self)
            try await connected.eventLoop.submit {
                guard let ssh = self.currentSSHHandler(on: connected) else {
                    probePromise.fail(SSHConnectionError.notConnected)
                    return
                }
                ssh.createChannel(probePromise, channelType: .session, nil)
            }.get()

            let probe = try await probePromise.futureResult.get()
            probe.close(promise: nil)

            lock.lock()
            if !closed, channel === connected {
                ready = true
            }
            lock.unlock()
        } catch {
            transportDidClose(connected)
            connected.close(promise: nil)
            if let hostKeyError = hostKeyDelegate.capturedError() {
                throw hostKeyError
            }
            throw error
        }
    }

    private func createSessionChannel(
        initializer: @escaping (Channel, SSHChannelType) -> EventLoopFuture<Void>
    ) async throws -> Channel {
        let snapshot: (Channel, NIOSSHHandler)? = {
            lock.lock()
            defer { lock.unlock() }
            guard ready, let channel, channel.isActive, let sshHandler else { return nil }
            return (channel, sshHandler)
        }()
        guard let (parent, ssh) = snapshot else {
            throw SSHConnectionError.notConnected
        }

        let childPromise = parent.eventLoop.makePromise(of: Channel.self)
        try await parent.eventLoop.submit {
            ssh.createChannel(
                childPromise,
                channelType: .session,
                initializer
            )
        }.get()
        return try await childPromise.futureResult.get()
    }

    private func setTransport(channel: Channel, handler: NIOSSHHandler) {
        lock.lock()
        if !closed {
            self.channel = channel
            self.sshHandler = handler
        }
        lock.unlock()
    }

    private func currentSSHHandler(on channel: Channel) -> NIOSSHHandler? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, self.channel === channel else { return nil }
        return sshHandler
    }

    private func transportDidClose(_ channel: Channel) {
        lock.lock()
        if self.channel === channel {
            ready = false
            self.channel = nil
            sshHandler = nil
        }
        lock.unlock()
    }
}

private final class SSHConnectionObserverHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    private let onInactive: () -> Void
    private var notified = false

    init(onInactive: @escaping () -> Void) {
        self.onInactive = onInactive
    }

    func channelInactive(context: ChannelHandlerContext) {
        notifyInactive()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        notifyInactive()
        context.close(promise: nil)
    }

    private func notifyInactive() {
        guard !notified else { return }
        notified = true
        onInactive()
    }
}

// MARK: - 连接租约管理 (引用计数)

/// 临时/终端调用方各持有一个 lease；最后一个 lease 释放时关闭底层传输。
final class SSHConnectionLease {
    let connection: SSHConnection
    private let entryID: UUID
    private let manager: SSHConnectionManager
    private let lock = NSLock()
    private var released = false

    fileprivate init(connection: SSHConnection, entryID: UUID, manager: SSHConnectionManager) {
        self.connection = connection
        self.entryID = entryID
        self.manager = manager
    }

    deinit {
        release()
    }

    func release() {
        lock.lock()
        guard !released else {
            lock.unlock()
            return
        }
        released = true
        lock.unlock()
        manager.release(entryID: entryID)
    }
}

final class SSHConnectionManager {
    static let shared = SSHConnectionManager()

    private struct Entry {
        let id: UUID
        let connection: SSHConnection
        var leases: Int
    }

    private let lock = NSLock()
    private var entriesByKey: [String: Entry] = [:]
    private var keyByID: [UUID: String] = [:]

    private init() {}

    func acquire(_ info: SSHConnectionInfo) -> SSHConnectionLease {
        let key = Self.cacheKey(for: info)

        lock.lock()
        if var entry = entriesByKey[key] {
            entry.leases += 1
            entriesByKey[key] = entry
            lock.unlock()
            return SSHConnectionLease(
                connection: entry.connection,
                entryID: entry.id,
                manager: self
            )
        }

        let id = UUID()
        let connection = SSHConnection(info: info)
        entriesByKey[key] = Entry(id: id, connection: connection, leases: 1)
        keyByID[id] = key
        lock.unlock()

        return SSHConnectionLease(connection: connection, entryID: id, manager: self)
    }

    fileprivate func release(entryID: UUID) {
        var connectionToClose: SSHConnection?

        lock.lock()
        guard let key = keyByID[entryID], var entry = entriesByKey[key] else {
            lock.unlock()
            return
        }
        entry.leases -= 1
        if entry.leases <= 0 {
            entriesByKey.removeValue(forKey: key)
            keyByID.removeValue(forKey: entryID)
            connectionToClose = entry.connection
        } else {
            entriesByKey[key] = entry
        }
        lock.unlock()

        connectionToClose?.close()
    }

    private static func cacheKey(for info: SSHConnectionInfo) -> String {
        let credentialMaterial = [
            info.password,
            info.privateKey,
            String(info.port),
        ].joined(separator: "\u{0}")
        let credentialDigest = Data(SHA256.hash(data: Data(credentialMaterial.utf8)))
            .base64EncodedString()

        let pins = info.pinnedHostKeys
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        let pinDigest = Data(SHA256.hash(data: Data(pins.utf8))).base64EncodedString()

        return [
            info.host.lowercased(),
            String(info.port),
            info.username,
            credentialDigest,
            pinDigest,
        ].joined(separator: "|")
    }
}
