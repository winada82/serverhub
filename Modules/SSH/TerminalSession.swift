import Foundation
import SwiftUI
import UIKit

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
    /// 本地输入版本号: 每次输入变化递增, 驱动补全列表刷新
    @Published private(set) var typedInputVersion = 0

    let screen: TerminalScreen

    /// 用户提交了一条命令 (回车), 用于命令历史
    var onCommand: ((String) -> Void)?

    private var ssh: InteractiveSSHSession?
    private var hostConfig: SSHHostConfig?
    private var pendingInput = ""
    private var renderScheduled = false
    private var connecting = false

    // MARK: 保活 / 自动重连状态
    /// 用户主动断开: 不触发自动重连
    private var userDisconnected = false
    /// 远程 shell 正常退出 (exit): 不触发自动重连
    private var sessionEnded = false
    private var reconnectAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private static let maxAutoReconnectAttempts = 5

    init(cols: Int = 80, rows: Int = 24) {
        screen = TerminalScreen(cols: cols, rows: rows)
        screen.onTitleChange = { [weak self] title in
            self?.remoteTitle = title
        }
        screen.onReply = { [weak self] data in
            self?.ssh?.send(data)
        }
        // iOS 把 App 挂起时 socket 会被系统回收 (系统限制, 无法在后台保持连接);
        // 回到前台时如果连接已死, 自动恢复一次。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.recoverAfterBackground()
        }
        // 即将进后台: 申请一段宽限期, 尽量让连接平稳过渡 (静音声保活同时生效)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            SSHBackgroundKeepAlive.shared.beginBackgroundTask()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            SSHBackgroundKeepAlive.shared.endBackgroundTask()
        }
    }

    // MARK: 灵动岛实时活动

    /// SSH 连上后启动实时活动 (灵动岛 / 锁屏显示主机与连接时长)
    private func startLiveActivity(for host: SSHHostConfig) {
        Task { @MainActor in
            let detail: String
            let cmd = host.startupCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            if cmd.contains("tmux") {
                // tmux new-session -A -s codex -> 显示 "tmux: codex"
                let parts = cmd.split(separator: "-s").last.map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                } ?? ""
                detail = parts.isEmpty ? "tmux" : "tmux: \(parts)"
            } else {
                detail = cmd
            }
            SSHLiveActivityController.shared.start(
                host: host.trimmedHost,
                user: host.username.isEmpty ? "root" : host.username,
                title: host.displayName,
                detail: detail
            )
        }
    }

    private func endLiveActivity() {
        Task { @MainActor in
            SSHLiveActivityController.shared.end()
        }
    }

    /// 会话存活期间: 禁止自动锁屏 (App 留在前台) + 后台静音保活
    private func applyKeepAlive(active: Bool) {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = active && SSHSessionPreferences.keepScreenAwake
            if active {
                SSHBackgroundKeepAlive.shared.start()
            } else {
                SSHBackgroundKeepAlive.shared.stop()
            }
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
        userDisconnected = false
        sessionEnded = false
        reconnectTask?.cancel()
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
        let session = InteractiveSSHSession(
            info: info,
            cols: cols,
            rows: rows,
            startupCommand: host.startupCommand
        )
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
                self.reconnectAttempts = 0
                self.statusText = "已连接"
                self.screen.clearAll()
                self.scheduleRender()
            }
            self.applyKeepAlive(active: true)
            self.startLiveActivity(for: host)
        } catch {
            await MainActor.run {
                if let hostKeyError = error as? SSHHostKeyValidationError {
                    self.pendingHostKeyChallenge = hostKeyError.challenge
                    self.statusText = hostKeyError.challenge.isChanged
                        ? "主机密钥已变化, 需要重新确认"
                        : "主机密钥尚未信任"
                } else {
                    self.statusText = "连接失败: \(error.localizedDescription)"
                    // 自动重连过程中的失败也走退避重试; 主机密钥待确认时不重试 (等用户操作)
                    if self.reconnectAttempts > 0 && self.pendingHostKeyChallenge == nil {
                        self.scheduleAutoReconnect()
                    }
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
        userDisconnected = true
        reconnectTask?.cancel()
        ssh?.stop()
        ssh = nil
        isRunning = false
        statusText = "已断开"
        applyKeepAlive(active: false)
        endLiveActivity()
    }

    private func handleExit(_ code: Int) {
        lastExitCode = Int(code)
        sessionEnded = true
        isRunning = false
        statusText = code == 0 ? "会话已结束" : "会话结束 (退出码 \(code))"
        applyKeepAlive(active: false)
        endLiveActivity()
    }

    private func handleDisconnect() {
        isRunning = false
        endLiveActivity()
        guard statusText == "已连接" || statusText == "连接中…" else { return }
        if userDisconnected {
            statusText = "已断开"
            applyKeepAlive(active: false)
            return
        }
        // 进入自动重连窗口: 保活保持开启 (后台静音音频帮助网络存活, 提高重连成功率)
        scheduleAutoReconnect()
    }

    // MARK: 自动重连 (指数退避, 最多 5 次)

    private func scheduleAutoReconnect() {
        guard hostConfig != nil else { return }
        guard pendingHostKeyChallenge == nil else { return }  // 等用户确认主机密钥
        guard reconnectAttempts < Self.maxAutoReconnectAttempts else {
            statusText = "自动重连失败, 请检查网络后手动重连"
            applyKeepAlive(active: false)
            return
        }
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        let delay = min(Double(1 << (attempt - 1)), 8.0)  // 1s, 2s, 4s, 8s, 8s
        statusText = "连接断开, \(Int(delay))s 后自动重连 (\(attempt)/\(Self.maxAutoReconnectAttempts))…"
        Task { @MainActor in
            SSHLiveActivityController.shared.update(status: "重连中…")
        }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await MainActor.run { self.reconnect() }
        }
    }

    /// App 回到前台: 之前连着但现在已断 (后台被系统回收 socket), 自动恢复
    private func recoverAfterBackground() {
        guard !isRunning, !connecting, !userDisconnected, !sessionEnded else { return }
        guard hostConfig != nil, pendingHostKeyChallenge == nil else { return }
        guard statusText.contains("断开") || statusText.contains("重连") || statusText.contains("失败") else { return }
        reconnectAttempts = 0
        reconnect()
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
        typedInputVersion &+= 1
    }

    /// 本地跟踪的当前输入行 (上次回车以来)。
    /// 远程回显有延迟, 补全与替换以本地跟踪为准, 避免按过期回显算出重复输入
    var currentTypedLine: String { pendingInput }

    /// 远程当前行被清空 (Ctrl+U / Ctrl+C) 时同步清空本地跟踪
    func noteLineCleared() {
        pendingInput = ""
        typedInputVersion &+= 1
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
