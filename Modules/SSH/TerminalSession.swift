import Foundation
import SwiftUI

// MARK: - 终端会话控制器 (连接 + 屏幕 + 渲染调度)

final class TerminalSession: ObservableObject {
    @Published private(set) var statusText = "未连接"
    @Published private(set) var isRunning = false
    @Published private(set) var remoteTitle: String?
    @Published private(set) var lastExitCode: Int?
    /// 主机密钥未信任/已变化: 非空时 UI 应弹出确认框 (Termius 风格)
    @Published var pendingHostKeyChallenge: SSHHostKeyChallenge?
    /// 每次屏幕内容更新时递增, 驱动 Canvas 重绘
    @Published var renderVersion = 0

    let screen: TerminalScreen

    /// 用户提交了一条命令 (回车), 用于命令历史
    var onCommand: ((String) -> Void)?

    private var ssh: InteractiveSSHSession?
    private var hostConfig: SSHHostConfig?
    private var pendingInput = ""
    private var renderScheduled = false
    private var connecting = false

    init(cols: Int = 80, rows: Int = 24) {
        screen = TerminalScreen(cols: cols, rows: rows)
        screen.onTitleChange = { [weak self] title in
            self?.remoteTitle = title
        }
        screen.onReply = { [weak self] data in
            self?.ssh?.send(data)
        }
    }

    // MARK: 连接管理

    func connect(to host: SSHHostConfig, cols: Int, rows: Int) async {
        guard !connecting else { return }
        guard !host.trimmedHost.isEmpty else {
            statusText = "未配置地址"
            return
        }
        connecting = true
        statusText = "连接中…"
        ssh?.stop()

        let info = SSHConnectionInfo(
            host: host.trimmedHost,
            port: host.port > 0 ? host.port : 22,
            username: host.username.isEmpty ? "root" : host.username,
            password: host.password,
            privateKey: host.privateKey,
            pinnedHostKeys: host.pinnedHostKeys
        )
        let session = InteractiveSSHSession(info: info, cols: cols, rows: rows)
        session.onData = { [weak self] data in
            self?.feed(data)
        }
        session.onExit = { [weak self] code in
            self?.handleExit(code)
        }
        session.onDisconnect = { [weak self] in
            self?.handleDisconnect()
        }

        do {
            try await session.start()
            await MainActor.run {
                self.ssh = session
                self.hostConfig = host
                self.isRunning = true
                self.statusText = "已连接"
                self.screen.clearAll()
                self.scheduleRender()
            }
        } catch {
            await MainActor.run {
                if let hostKeyError = error as? SSHHostKeyValidationError {
                    self.pendingHostKeyChallenge = hostKeyError.challenge
                    self.statusText = hostKeyError.challenge.isChanged
                        ? "主机密钥已变化, 需要重新确认"
                        : "主机密钥尚未信任"
                } else {
                    self.statusText = "连接失败: \(error.localizedDescription)"
                }
            }
        }
        await MainActor.run {
            self.connecting = false
        }
    }

    /// 用户在确认框里点了"信任": 把指纹写进主机档案 (含持久化) 并重连
    @MainActor
    func trustHostKeyAndReconnect() {
        guard let challenge = pendingHostKeyChallenge, var host = hostConfig else { return }
        pendingHostKeyChallenge = nil
        host.pinnedHostKeys[challenge.algorithm] = challenge.fingerprint
        hostConfig = host
        // 持久化到主机列表 (按 地址+端口 匹配; 匹配不到说明该主机不在列表里, 跳过持久化)
        if let id = SSHHostStore.shared.hostID(host: host.trimmedHost, port: host.port) {
            var stored = host
            stored.id = id
            SSHHostStore.shared.trustHostKey(stored)
        }
        reconnect()
    }

    func reconnect() {
        guard let host = hostConfig else { return }
        let cols = screen.cols
        let rows = screen.rows
        Task { @Sendable in
            await self.connect(to: host, cols: cols, rows: rows)
        }
    }

    func disconnect() {
        ssh?.stop()
        ssh = nil
        isRunning = false
        statusText = "已断开"
    }

    private func handleExit(_ code: Int) {
        lastExitCode = Int(code)
        isRunning = false
        statusText = code == 0 ? "会话已结束" : "会话结束 (退出码 \(code))"
    }

    private func handleDisconnect() {
        isRunning = false
        if statusText == "已连接" || statusText == "连接中…" {
            statusText = "已断开"
        }
    }

    // MARK: 数据流

    /// 远程输出 -> 屏幕 (已在主线程)
    func feed(_ data: Data) {
        screen.feed([UInt8](data))
        scheduleRender()
    }

    /// 键盘输入 -> 远程
    func send(_ data: Data) {
        ssh?.send(data)
    }

    func sendText(_ text: String) {
        ssh?.send(Data(text.utf8))
    }

    /// 记录用户输入的命令 (回车时提交), 用于命令历史
    func noteTyped(_ text: String) {
        for ch in text {
            if ch == "\r" || ch == "\n" {
                let line = pendingInput.trimmingCharacters(in: .whitespaces)
                if !line.isEmpty { onCommand?(line) }
                pendingInput = ""
            } else if ch == "\u{7f}" || ch == "\u{8}" {
                if !pendingInput.isEmpty { pendingInput.removeLast() }
            } else if ch.isASCII, ch.unicodeScalars.first!.value < 0x20 {
                continue // 其他控制码不记录
            } else {
                pendingInput.append(ch)
                if pendingInput.count > 500 { pendingInput.removeFirst(100) }
            }
        }
    }

    // MARK: 尺寸 / 清理

    /// 回看滚动 (拖拽手势 / 回到底部按钮)
    func setScrollOffset(_ n: Int) {
        screen.setScrollOffset(n)
        renderVersion &+= 1
    }

    func resize(cols: Int, rows: Int) {
        screen.resize(cols: cols, rows: rows)
        ssh?.resize(cols: screen.cols, rows: screen.rows)
        scheduleRender()
    }

    func clearScreen() {
        screen.clearAll()
        scheduleRender()
    }

    func copyScreen() -> String {
        screen.snapshotText()
    }

    // MARK: 渲染调度 (合并高频刷新, 约 40fps 上限)

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            self.renderVersion &+= 1
        }
    }
}