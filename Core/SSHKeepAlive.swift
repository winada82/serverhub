import Foundation
import UIKit
import AVFoundation

/// SSH 会话相关的保活偏好
enum SSHSessionPreferences {
    private static let keepScreenAwakeKey = "serverhub.ssh.keepScreenAwake"
    private static let keepAliveInBackgroundKey = "serverhub.ssh.keepAliveInBackground"

    /// 会话期间禁止手机自动锁屏 (App 留在前台, socket 不会被系统回收)
    static var keepScreenAwake: Bool {
        get { UserDefaults.standard.object(forKey: keepScreenAwakeKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: keepScreenAwakeKey) }
    }

    /// 后台保活: 手动锁屏 / 切到别的 App 时, 尽量让 App 不被挂起
    static var keepAliveInBackground: Bool {
        get { UserDefaults.standard.object(forKey: keepAliveInBackgroundKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: keepAliveInBackgroundKey) }
    }
}

/// iOS 后台保活 (系统限制的绕行方案)
///
/// iOS 会把进入后台的 App 挂起, 挂起后 socket 随时可能被回收, SSH 连接必然断开,
/// 这是系统行为, 无法通过"发心跳"绕开。常见绕行方式:
///   1. 声明 UIBackgroundModes (voip / audio)
///   2. 播放一段静音音频保持音频会话活跃 —— 系统不会挂起正在播放音频的 App
///   3. 进入后台瞬间申请 background task, 拿到约 30s 宽限期
///
/// 注意: 即便如此, 系统仍可能在资源紧张时终止 App。所以"断线后自动重连" +
/// "服务端 tmux 承载长任务" 才是完整方案。
final class SSHBackgroundKeepAlive {
    static let shared = SSHBackgroundKeepAlive()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var active = false

    private init() {}

    /// 会话开始时调用
    func start() {
        guard SSHSessionPreferences.keepAliveInBackground else { return }
        DispatchQueue.main.async { [weak self] in
            self?.startSilentAudio()
        }
    }

    /// 会话结束/断开时调用
    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.stopSilentAudio()
            self?.endBackgroundTask()
        }
    }

    /// App 将要进后台: 申请一段额外时间, 让连接有机会优雅收尾 (或被系统挂起前先标记)
    func beginBackgroundTask() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTask == .invalid else { return }
            self.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SSHKeepAlive") { [weak self] in
                self?.endBackgroundTask()
            }
        }
    }

    func endBackgroundTask() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTask)
            self.backgroundTask = .invalid
        }
    }

    // MARK: - 静音音频会话

    private func startSilentAudio() {
        guard !active else { return }
        active = true

        let session = AVAudioSession.sharedInstance()
        do {
            // .mixWithOthers: 不打断用户正在听的音乐
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            active = false
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            active = false
            return
        }
        buffer.frameLength = 4096  // 全零样本 = 静音
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        do {
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            self.engine = nil
            self.player = nil
            active = false
        }
    }

    private func stopSilentAudio() {
        guard active else { return }
        active = false
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
