import SwiftUI

/// 模块中心: 所有功能模块入口
struct ModulesView: View {
    @EnvironmentObject var store: MetricsStore

    private struct Module: Identifiable {
        let id = UUID()
        let name: String
        let icon: String
        let tint: Color
        let description: String
        let destination: AnyView
    }

    private var modules: [Module] {
        [
            Module(name: "资源监控", icon: "cpu", tint: .cyan,
                   description: "CPU / 内存 / 显卡 / 磁盘 / 网络 实时状态",
                   destination: AnyView(MonitoringInlineView())),
            Module(name: "SSH 终端", icon: "terminal", tint: .green,
                   description: "Termius 风格主机列表 · SSH 直连 · 命令历史与片段",
                   destination: AnyView(SSHHostsView())),
            Module(name: "服务管理", icon: "rectangle.stack.badge.play", tint: .orange,
                   description: "Docker / systemd 服务的启动、停止、重启",
                   destination: AnyView(ServicesView())),
            Module(name: "告警通知", icon: "bell.badge", tint: .red,
                   description: "CPU、内存、显卡、磁盘超限告警与推送",
                   destination: AnyView(AlertsView())),
            Module(name: "qBittorrent", icon: "arrow.down.circle", tint: .blue,
                   description: "监控下载速度、任务进度 (支持配置网址端口)",
                   destination: AnyView(QBittorrentView())),
            Module(name: "AI 推理", icon: "brain", tint: .purple,
                   description: "自动发现 llama.cpp / sd.cpp / strata 等推理服务及显存载入模型",
                   destination: AnyView(AIView())),
            Module(name: "硬件健康", icon: "waveform.path.ecg", tint: .mint,
                   description: "功耗 / 温度 / 电源 / 磁盘 SMART / 证书 / 探活 / 系统更新",
                   destination: AnyView(HardwareHealthView())),
        ]
    }

    var body: some View {
        NavigationStack {
            List(modules) { module in
                NavigationLink {
                    module.destination
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: module.icon)
                            .font(.title2)
                            .foregroundStyle(module.tint)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(module.name)
                                .font(.body)
                            Text(module.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("功能模块")
        }
    }
}

/// 模块页里的"资源监控"内嵌版 (不再套一层 NavigationStack)
struct MonitoringInlineView: View {
    @EnvironmentObject var store: MetricsStore

    var body: some View {
        MonitoringContent()
            .navigationTitle("资源监控")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.isLoading)
                }
            }
    }
}
