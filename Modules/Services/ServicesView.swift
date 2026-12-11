import SwiftUI

/// 模块: 服务管理 (systemd / docker 服务启停)
struct ServicesView: View {
    @EnvironmentObject var store: MetricsStore
    @StateObject private var services = ServicesStore()

    var body: some View {
        Group {
            if store.config.host.isEmpty {
                ContentUnavailableView(
                    "未配置服务器",
                    systemImage: "server.rack",
                    description: Text("请先在「设置」中配置服务器")
                )
            } else {
                content
            }
        }
        .navigationTitle("服务管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    services.load(config: store.config)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(services.isLoading)
            }
        }
        .onAppear {
            if services.services.isEmpty {
                services.load(config: store.config)
            }
        }
    }

    private var content: some View {
        List {
            if let message = services.message {
                Section {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            if let error = services.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Section {
                ForEach(services.services) { service in
                    serviceRow(service)
                }
            } header: {
                Text("服务列表")
            } footer: {
                Text("服务列表在服务器 /opt/serverhub/services.json 中配置")
            }

            Section {
                ForEach(services.containers) { container in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(container.name)
                                .font(.body)
                            Spacer()
                            Text(containerRunning(container.status) ? "运行中" : container.status)
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(containerRunning(container.status)
                                                    ? Color.green.opacity(0.15)
                                                    : Color.red.opacity(0.15))
                                )
                                .foregroundStyle(containerRunning(container.status) ? .green : .red)
                        }
                        Text(container.image)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let cpu = container.cpu, !cpu.isEmpty {
                            HStack(spacing: 12) {
                                Label(cpu, systemImage: "cpu")
                                if let mem = container.memPerc {
                                    Label(mem, systemImage: "memorychip")
                                }
                                if let net = container.net {
                                    Label(net, systemImage: "network")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        if !container.ports.isEmpty {
                            Text(container.ports)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Docker 容器 (自动发现, 共 \(services.containers.count) 个)")
            }
            if services.isLoading && services.services.isEmpty {
                Section {
                    HStack {
                        ProgressView()
                        Text("加载中…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func serviceRow(_ service: ServiceItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.label.isEmpty ? service.name : service.label)
                        .font(.body)
                    Text("\(service.name) · \(service.type == "docker" ? "Docker" : "systemd")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                statusBadge(service.status)
            }
            HStack(spacing: 10) {
                actionButton("启动", service: service, action: "start",
                             icon: "play.fill", tint: .green)
                actionButton("停止", service: service, action: "stop",
                             icon: "stop.fill", tint: .red)
                actionButton("重启", service: service, action: "restart",
                             icon: "arrow.clockwise", tint: .orange)
                Spacer()
            }
        }
        .padding(.vertical, 4)
    }

    private func containerRunning(_ status: String) -> Bool {
        status.lowercased().hasPrefix("up")
    }

    private func statusBadge(_ status: String) -> some View {
        let running = ["active", "running"].contains(status.lowercased())
        return Text(status)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(running ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
            )
            .foregroundStyle(running ? .green : .red)
    }

    private func actionButton(_ title: String, service: ServiceItem,
                              action: String, icon: String, tint: Color) -> some View {
        Button {
            services.act(config: store.config, name: service.name, action: action)
        } label: {
            Label(title, systemImage: icon)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(tint.opacity(0.15)))
                .foregroundStyle(tint)
        }
        .disabled(services.busyName == service.name)
        .opacity(services.busyName == service.name ? 0.5 : 1)
    }
}
