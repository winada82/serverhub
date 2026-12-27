import Foundation

#if canImport(ActivityKit)
import ActivityKit

/// SSH 会话的灵动岛 / 锁屏实时活动控制
///
/// - 连接建立时启动 Activity, 之后只更新状态文案
/// - 计时器由系统按 startedAt 自行渲染 (不需要 App 频繁推送更新)
/// - 断开时结束 Activity
@MainActor
final class SSHLiveActivityController {
    static let shared = SSHLiveActivityController()

    private var activity: Activity<SSHActivityAttributes>?

    private init() {}

    /// 用户在系统设置里关闭了实时活动
    var isEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func start(host: String, user: String, title: String, detail: String = "") {
        guard isEnabled else { return }
        // 已有活动时先结束, 避免重复
        if activity != nil { end() }

        let attributes = SSHActivityAttributes(host: host, user: user, title: title)
        let state = SSHActivityAttributes.ContentState(
            status: "已连接",
            startedAt: Date(),
            detail: detail
        )
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
        } catch {
            activity = nil
        }
    }

    /// 更新状态 (重连中 / 已连接 等)
    func update(status: String, detail: String? = nil) {
        guard let activity else { return }
        var state = activity.content.state
        state.status = status
        if let detail, !detail.isEmpty { state.detail = detail }
        Task {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    /// 结束实时活动 (断开时调用)
    func end() {
        guard let activity else { return }
        let finalState = activity.content.state
        self.activity = nil
        Task {
            await activity.end(
                ActivityContent(state: finalState, staleDate: nil),
                dismissalPolicy: .immediate
            )
        }
    }
}
#endif
