import SwiftUI

/// 模块: SSH 终端 (通过 Agent 在服务器上执行命令)
struct SSHView: View {
    @EnvironmentObject var store: MetricsStore
    @StateObject private var ssh = SSHStore()
    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            transcript
            cwdBar
            quickCommands
            inputBar
        }
        .navigationTitle("SSH 终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    ssh.clear()
                } label: {
                    Image(systemName: "trash")
                }
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if ssh.lines.isEmpty {
                        Text(store.config.host.isEmpty
                             ? "请先在「设置」中配置服务器"
                             : "输入命令回车执行, 或点下方快捷命令")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 20)
                    }
                    ForEach(ssh.lines) { line in
                        Text(line.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(line.isInput ? .cyan : (line.isError ? .orange : .primary))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                    if ssh.isRunning {
                        HStack(spacing: 6) {
                            ProgressView()
                            Text("执行中…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
            }
            .background(Color(.secondarySystemGroupedBackground))
            .onChange(of: ssh.lines.count) {
                if let last = ssh.lines.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private var cwdBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(ssh.cwd ?? "/root")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
            Text("cd 命令跨条命令生效")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private var quickCommands: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ssh.quickCommands, id: \.self) { cmd in
                    Button(cmd) {
                        submit(cmd)
                    }
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color(.tertiarySystemFill)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("命令", text: $input)
                .font(.system(.subheadline, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemGroupedBackground)))
                .focused($inputFocused)
                .submitLabel(.go)
                .onSubmit { submit(input) }
            Button {
                submit(input)
            } label: {
                Image(systemName: "paperplane.fill")
                    .font(.title3)
            }
            .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || ssh.isRunning)
        }
        .padding(12)
    }

    private func submit(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        input = ""
        ssh.run(config: store.config, command: trimmed)
    }
}
