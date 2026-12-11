import SwiftUI

/// 模块: AI 推理检测 (llama.cpp / sd.cpp / strata / ollama / vllm + 显存载入模型)
struct AIView: View {
    @EnvironmentObject var store: MetricsStore
    @StateObject private var ai = AIStore()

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
        .navigationTitle("AI 推理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    ai.load(config: store.config)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(ai.isLoading)
            }
        }
        .onAppear {
            if ai.info == nil {
                ai.load(config: store.config)
            }
        }
    }

    private var content: some View {
        List {
            if let error = ai.lastError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                let procs = ai.info?.processes ?? []
                if procs.isEmpty {
                    emptyRow("未检测到 AI 推理进程",
                             "支持 llama.cpp / sd.cpp / strata / ollama / vllm")
                } else {
                    ForEach(procs) { proc in
                        aiProcessRow(proc)
                    }
                }
            } header: {
                Text("推理服务 (自动发现, 共 \(ai.info?.processes.count ?? 0) 个)")
            }

            Section {
                let compute = (ai.info?.compute ?? []).filter { $0.vramMB > 0 }
                if compute.isEmpty {
                    emptyRow("显存中暂无载入的模型", "推理进程启动模型后会显示在这里")
                } else {
                    ForEach(compute) { entry in
                        computeRow(entry)
                    }
                }
            } header: {
                Text("显存载入的模型")
            } footer: {
                Text("通过 nvidia-smi 按进程统计显存占用; 未识别类型的进程会显示为未知")
            }

            if ai.isLoading {
                Section {
                    HStack {
                        ProgressView()
                        Text("检测中…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func emptyRow(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func aiProcessRow(_ proc: AIProcess) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(proc.type)
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.purple.opacity(0.15)))
                    .foregroundStyle(.purple)
                Spacer()
                if proc.vramMB > 0 {
                    Text("显存 \(proc.vramMB) MB")
                        .font(.caption.bold())
                        .monospacedDigit()
                        .foregroundStyle(.orange)
                } else {
                    Text("PID \(proc.pid)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if !proc.model.isEmpty {
                Label(proc.model, systemImage: "cube.box")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text(proc.cmd)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
        }
        .padding(.vertical, 4)
    }

    private func computeRow(_ entry: AIComputeEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text((entry.model ?? "").isEmpty
                     ? ((entry.name ?? "").isEmpty ? (entry.type.isEmpty ? "未知进程" : entry.type) : (entry.name ?? ""))
                     : (entry.model ?? ""))
                    .font(.body)
                    .lineLimit(1)
                Text([entry.type, "PID \(entry.pid)"].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(String(format: "%.1f GB", Double(entry.vramMB) / 1024))
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(.orange)
        }
        .padding(.vertical, 4)
    }
}
