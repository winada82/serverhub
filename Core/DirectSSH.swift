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
    var pinnedHostKeys: [String: String] = [:]

    init(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKey: String = "",
        pinnedHostKeys: [String: String] = [:]
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.privateKey = privateKey
        self.pinnedHostKeys = pinnedHostKeys
    }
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
    private let info: SSHConnectionInfo
    private let manager: SSHConnectionManager
    private let lock = NSLock()
    private var lease: SSHConnectionLease?

    init(info: SSHConnectionInfo, manager: SSHConnectionManager = .shared) {
        self.info = info
        self.manager = manager
    }

    deinit {
        close()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lease?.connection.isConnected == true
    }

    private func acquireLease() -> SSHConnectionLease {
        lock.lock()
        defer { lock.unlock() }
        if let lease { return lease }
        let newLease = manager.acquire(info)
        lease = newLease
        return newLease
    }

    private func currentLease() -> SSHConnectionLease? {
        lock.lock()
        defer { lock.unlock() }
        return lease
    }

    func connect() async throws {
        guard !info.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DirectSSHError.notConnected
        }
        let lease = acquireLease()
        try await lease.connection.connect()
    }

    func exec(
        command: String,
        cwd: String?,
        maxAttempts: Int = 3
    ) async throws -> DirectSSHExecResult {
        try await connect()

        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                try await connect()
            }
            guard let connection = currentLease()?.connection else {
                throw DirectSSHError.notConnected
            }
            let resultPromise = try connection.makePromise(of: DirectSSHExecResult.self)
            let script = Self.wrappedScript(command: command, cwd: cwd)

            let child: Channel
            do {
                child = try await connection.openSessionChannel { childChannel, _ in
                    childChannel.eventLoop.makeCompletedFuture {
                        try childChannel.pipeline.syncOperations.addHandler(
                            DirectSSHExecHandler(command: script, resultPromise: resultPromise)
                        )
                    }
                }
            } catch {
                if attempt == maxAttempts - 1 || error is SSHHostKeyValidationError {
                    throw error
                }
                connection.invalidateTransport()
                continue
            }
            _ = child

            do {
                let result = try await resultPromise.futureResult.get()
                let parsed = Self.parsingMarker(result)

                // 包装脚本完整执行时一定会回传 __SERVERHUB_CWD__ marker (cwd 被解析出来)。
                // 没有 marker 说明命令在路上被截断/丢失, 重试一次 (新 child channel)。
                if parsed.cwd != nil || attempt == maxAttempts - 1 {
                    return parsed
                }
            } catch {
                if attempt == maxAttempts - 1 || error is SSHHostKeyValidationError {
                    throw error
                }
                connection.invalidateTransport()
                continue
            }
        }
        throw DirectSSHError.invalidResponse
    }

    func close() {
        lock.lock()
        let oldLease = lease
        lease = nil
        lock.unlock()
        oldLease?.release()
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

// MARK: - OpenSSH 私钥解析 (Ed25519 / ECDSA, 未加密)

enum OpenSSHKeyParseError: LocalizedError {
    case notOpenSSHFormat
    case encryptedKey(String)
    case unsupportedAlgorithm(String)
    case malformedKey

    var errorDescription: String? {
        switch self {
        case .notOpenSSHFormat:
            return "私钥格式无法识别，请粘贴未加密的 OPENSSH PRIVATE KEY 内容"
        case .encryptedKey(let cipher):
            return "私钥已加密（\(cipher)），请先执行 ssh-keygen -p 移除口令，或改用账号密码登录"
        case .unsupportedAlgorithm(let algorithm):
            return "暂不支持的私钥算法: \(algorithm)（支持 ssh-ed25519、ecdsa-sha2-nistp256/384/521）"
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

    /// 解析 OpenSSH 格式私钥 (未加密)，支持 Ed25519 与 NIST P-256/384/521 ECDSA。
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

        switch keyType {
        case "ssh-ed25519":
            let publicKeyData = try privateReader.readLengthPrefixedData()
            let secretData = [UInt8](try privateReader.readLengthPrefixedData())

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

        case "ecdsa-sha2-nistp256":
            let curveName = try privateReader.readLengthPrefixedString()
            guard curveName == "nistp256" else { throw OpenSSHKeyParseError.malformedKey }
            let publicPoint = try privateReader.readLengthPrefixedData()
            let scalar = try normalizedScalar(
                fromMPInt: privateReader.readLengthPrefixedData(),
                byteCount: 32
            )
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: scalar),
                  key.publicKey.x963Representation == publicPoint else {
                throw OpenSSHKeyParseError.malformedKey
            }
            return NIOSSHPrivateKey(p256Key: key)

        case "ecdsa-sha2-nistp384":
            let curveName = try privateReader.readLengthPrefixedString()
            guard curveName == "nistp384" else { throw OpenSSHKeyParseError.malformedKey }
            let publicPoint = try privateReader.readLengthPrefixedData()
            let scalar = try normalizedScalar(
                fromMPInt: privateReader.readLengthPrefixedData(),
                byteCount: 48
            )
            guard let key = try? P384.Signing.PrivateKey(rawRepresentation: scalar),
                  key.publicKey.x963Representation == publicPoint else {
                throw OpenSSHKeyParseError.malformedKey
            }
            return NIOSSHPrivateKey(p384Key: key)

        case "ecdsa-sha2-nistp521":
            let curveName = try privateReader.readLengthPrefixedString()
            guard curveName == "nistp521" else { throw OpenSSHKeyParseError.malformedKey }
            let publicPoint = try privateReader.readLengthPrefixedData()
            let scalar = try normalizedScalar(
                fromMPInt: privateReader.readLengthPrefixedData(),
                byteCount: 66
            )
            guard let key = try? P521.Signing.PrivateKey(rawRepresentation: scalar),
                  key.publicKey.x963Representation == publicPoint else {
                throw OpenSSHKeyParseError.malformedKey
            }
            return NIOSSHPrivateKey(p521Key: key)

        default:
            throw OpenSSHKeyParseError.unsupportedAlgorithm(keyType)
        }
    }

    /// SSH mpint 可能带符号位 0x00，并省略前导 0；转成 CryptoKit 需要的定长标量。
    private static func normalizedScalar(fromMPInt data: Data, byteCount: Int) throws -> Data {
        var bytes = [UInt8](data)
        while bytes.count > byteCount, bytes.first == 0 {
            bytes.removeFirst()
        }
        guard !bytes.isEmpty, bytes.count <= byteCount else {
            throw OpenSSHKeyParseError.malformedKey
        }
        if bytes.count < byteCount {
            bytes = [UInt8](repeating: 0, count: byteCount - bytes.count) + bytes
        }
        return Data(bytes)
    }
}

final class DirectSSHExecHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private let resultPromise: EventLoopPromise<DirectSSHExecResult>

    private var stdout = Data()
    private var stderr = Data()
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
            if let bytes = buffer.readData(length: buffer.readableBytes) {
                if payload.type == .channel {
                    stdout.append(bytes)
                } else {
                    stderr.append(bytes)
                }
            }
            context.fireChannelRead(self.wrapInboundOut(buffer))
        } else {
            context.fireChannelRead(data)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? SSHChannelRequestEvent.ExitStatus {
            exitCode = event.exitStatus
            finish(context: context)
            return
        }
        if event is SSHChannelRequestEvent.ExitSignal {
            exitCode = exitCode ?? 128
            finish(context: context)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !finished {
            finished = true
            resultPromise.succeed(
                DirectSSHExecResult(
                    stdout: String(decoding: stdout, as: UTF8.self),
                    stderr: String(decoding: stderr, as: UTF8.self),
                    exitCode: exitCode ?? -1,
                    cwd: nil
                )
            )
        }
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        resultPromise.fail(DirectSSHError.notConnected)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        guard !finished else {
            context.close(promise: nil)
            return
        }
        finished = true
        resultPromise.fail(error)
        context.close(promise: nil)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = self.unwrapOutboundIn(data)
        context.write(
            self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))),
            promise: promise
        )
    }

    private func finish(context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        resultPromise.succeed(
            DirectSSHExecResult(
                stdout: String(decoding: stdout, as: UTF8.self),
                stderr: String(decoding: stderr, as: UTF8.self),
                exitCode: exitCode ?? -1,
                cwd: nil
            )
        )
        context.close(promise: nil)
    }
}
