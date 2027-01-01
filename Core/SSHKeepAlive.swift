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
/// 这是系统行为, 无法通过"发心跳"绕开。常用绕行方式:
///   1. 声明 UIBackgroundModes (voip / audio)
///   2. 播放一路极低振幅的音频保持音频会话活跃 —— 系统不会挂起正在播放音频的 App
///      (Termius 等商业 SSH 客户端也是这个思路)
///   3. 进入后台瞬间申请 background task, 拿到约 30s 宽限期
///
/// 本版加固点 (对标 Termius 的后台存活体验):
///   - 音频内容从"全零静音"改为 -80dB 级的极低振幅正弦波: 部分 iOS 版本会
///     对纯数字静音做特殊处理, 真实信号更稳
///   - 监听音频会话中断 (来电/Siri/其他 App 抢音频) 与媒体服务重置, 结束后自动恢复播放
///   - 看门狗每 5s 检查音频引擎状态, 引擎被系统停掉 (拔耳机/蓝牙切换/内存压力)
///     时自动重建, 保证保活音频持续在放
///
/// 注意: 即便如此, 系统仍可能在资源紧张时终止 App。所以"断线后自动重连" +
/// "服务端 tmux 承载长任务" 才是完整方案。
final class SSHBackgroundKeepAlive: NSObject {
    static let shared = SSHBackgroundKeepAlive()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var active = false
    private var watchdog: DispatchSourceTimer?
    private var observersAdded = false

    private override init() {}

    /// 会话开始时调用
    func start() {
        guard SSHSessionPreferences.keepAliveInBackground else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.active = true
            self.addObserversIfNeeded()
            self.startSilentAudio()
            self.startWatchdog()
        }
    }

    /// 会话结束/断开时调用
    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.active = false
            self.stopWatchdog()
            self.stopSilentAudio()
            self.endBackgroundTask()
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
            guard let self else { return }
            if self.backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
    }

    // MARK: 系统通知 (仅主线程收发, 无需加锁)

    private func addObserversIfNeeded() {
        guard !observersAdded else { return }
        observersAdded = true
        let center = NotificationCenter.default
        // 音频被其他 App 打断 (来电/Siri/导航播报等): 打断结束后恢复播放
        center.addObserver(
            self,
            selector: #selector(audioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        // 系统媒体服务重启 (偶尔发生): 引擎全部失效, 需要整体重建
        center.addObserver(
            self,
            selector: #selector(mediaServicesReset),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(mediaServicesReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
    }

    @objc private func audioInterruption(_ note: Notification) {
        guard active else { return }
        guard let info = note.userInfo,
              let type = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: type) == .ended else { return }
        // 给系统一点时间把音频焦点还回来, 再重建
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.teardownEngine()
            self?.startSilentAudio()
        }
    }

    @objc private func mediaServicesReset(_ note: Notification) {
        guard active else { return }
        teardownEngine()
        startSilentAudio()
    }

    // MARK: 看门狗 (引擎被系统停掉时自动拉起来)

    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.active else { return }
            // 引擎在跑且播放器在放 = 保活有效, 什么都不做
            if let engine = self.engine, engine.isRunning,
               let player = self.player, player.isPlaying {
                return
            }
            self.teardownEngine()
            self.startSilentAudio()
        }
        timer.resume()
        watchdog = timer
    }

    private func stopWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    // MARK: 音频会话

    /// 生成一路 -80dB 级的极低振幅正弦波 (人耳不可闻, 但对系统是"真实音频"),
    /// 比全零静音更不容易被系统特殊处理。997Hz 质数频率避免循环叠加出谐波。
    private static func makeKeepAliveBuffer() -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else {
            return nil
        }
        buffer.frameLength = 44_100  // 1 秒
        guard let channels = buffer.floatChannelData else { return nil }
        let samples = channels[0]
        let amplitude: Float = 0.0001  // ≈ -80dBFS
        let frequency: Float = 997
        for i in 0..<44_100 {
            samples[i] = amplitude * sinf(2 * .pi * frequency * Float(i) / 44_100)
        }
        return buffer
    }

    private func startSilentAudio() {
        guard engine == nil else { return }  // 已在播放就不重复启动

        let session = AVAudioSession.sharedInstance()
        do {
            // .mixWithOthers: 不打断用户正在听的音乐
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return  // 看门狗会重试
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let buffer = Self.makeKeepAliveBuffer() else { return }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: buffer.format)
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        do {
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            self.engine = nil
            self.player = nil
        }
        // 失败时不标记状态, 看门狗 5s 后自动重试
    }

    private func teardownEngine() {
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
    }

    private func stopSilentAudio() {
        teardownEngine()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
