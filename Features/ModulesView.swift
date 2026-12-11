import SwiftUI

/// 模块中心: 展示所有功能模块, 未上线的显示"敬请期待"
struct ModulesView: View {
    private struct Module: Identifiable {
        let id = UUID()
        let name: String
        let icon: String
        let description: String
        let available: Bool
    }

    private let modules: [Module] = [
        Module(name: "资源监控", icon: "cpu",
               description: "CPU / 内存 / 显卡 / 风扇 / 磁盘 / 网络 实时状态",
               available: true),
        Module(name: "SSH 终端", icon: "terminal",
               description: "在手机上直接执行命令、查看日志",
               available: false),
        Module(name: "服务管理", icon: "rectangle.stack.badge.play",
               description: "Docker / systemd 服务的启停与重启",
               available: false),
        Module(name: "告警通知", icon: "bell.badge",
               description: "CPU、内存、磁盘超限时推送通知到手机",
               available: false),
    ]

    var body: some View {
        NavigationStack {
            List(modules) { module in
                HStack(spacing: 14) {
                    Image(systemName: module.icon)
                        .font(.title2)
                        .foregroundStyle(module.available ? Color.accentColor : Color.secondary)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(module.name)
                            .font(.body)
                        Text(module.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !module.available {
                        Text("敬请期待")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("功能模块")
        }
    }
}
