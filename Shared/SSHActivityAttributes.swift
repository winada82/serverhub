import Foundation

#if canImport(ActivityKit)
import ActivityKit

/// SSH 灵动岛 / 锁屏实时活动的数据模型
/// (主 App 与 Widget Extension 两个 target 都要编译这个文件)
struct SSHActivityAttributes: ActivityAttributes {

    /// 会话状态 (可动态更新)
    struct ContentState: Codable, Hashable {
        /// 已连接 / 重连中 / 已断开
        var status: String
        /// 连接建立时间 —— 灵动岛上的计时器由系统按这个时间自行渲染
        var startedAt: Date
        /// 补充信息 (例如启动命令 tmux 会话名)
        var detail: String

        init(status: String, startedAt: Date, detail: String = "") {
            self.status = status
            self.startedAt = startedAt
            self.detail = detail
        }
    }

    /// 主机
    var host: String
    /// 用户名
    var user: String
    /// 会话标题 (例如主机显示名)
    var title: String

    init(host: String, user: String, title: String) {
        self.host = host
        self.user = user
        self.title = title
    }
}
#endif
