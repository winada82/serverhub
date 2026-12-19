import SwiftUI
import UIKit

/// 模块: SSH 终端 (通过 Agent 在服务器上执行命令)
/// 参考 Termius: 持久会话状态、命令历史、自定义命令片段、键盘快捷栏、输出复制/分享、字号调节
struct SSHView: View {
    /// 独立 SSH 主机 (来自 SSH 模块自己的主机列表, 与监控服务器无关)
    let host: SSHHostConfig
    @StateObject private var ssh = SSHStore()

    init(host: SSHHostConfig) {
        self.host = host
    }

    @State private var input = ""
    @FocusState private var inputFocused: Bool
    @State private var historyDraft = ""
    @State private var historyIndex: Int?

    @State private var showHistory = false
    @State private var showSnippets = false
    @State private var showClearConfirm = false
    @State private var toastMessage: String?

    private let terminalBackground = Color(red: 0.055, green: 0.062, blue: 0.075)
    private let terminalOutputColor = Color(white: 0.92)

    var body: some View {
        VStack(spacing: 0) {
            connectionHeader
            transcript
            snippetBar
            inputBar
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if inputFocused {
                shortcutBar
            }
        }
        .navigationTitle("SSH 终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showHistory = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .accessibilityLabel("命令历史")

                Button {
                    showSnippets = true
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .accessibilityLabel("命令片段")

                Menu {
                    Button {
                        copyTranscript()
                    } label: {
                        Label("复制终端输出", systemImage: "doc.on.doc")
                    }

                    ShareLink(item: ssh.transcript()) {
                        Label("分享终端输出", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button("缩小字号") { ssh.changeFontSize(-0.5) }
                    Button("放大字号") { ssh.changeFontSize(0.5) }
                    Button("恢复默认字号") { ssh.resetFontSize() }

                    Divider()

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清空终端记录", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showHistory) {
            SSHHistoryView(input: $input, inputFocused: Binding(
                get: { inputFocused },
                set: { inputFocused = $0 }
            ))
            .environmentObject(ssh)
        }
        .sheet(isPresented: $showSnippets) {
            SnippetManagerView()
                .environmentObject(ssh)
        }
        .confirmationDialog("清空终端记录？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                ssh.clear()
                toast("已清空终端输出")
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("只清空当前终端输出，命令历史和自定义片段会保留。")
        }
        .overlay(alignment: .bottom) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(.thinMaterial))
                    .padding(.bottom, 96)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.28), value: toastMessage)
        .onAppear {
            SSHHostStore.shared.touch(host.id)
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: 会话状态栏

    private var connectionHeader: some View {
        let configured = !host.trimmedHost.isEmpty
        let address = configured ? host.addressText : "未配置地址"

        return HStack(spacing: 10) {
            Circle()
                .fill(configured ? Color.green : Color.orange)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(configured ? "SSH 直连终端" : "地址未配置")
                    .font(.caption.bold())
                    .foregroundStyle(configured ? Color.primary : Color.orange)
                Text(address)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text("持久 Bash 会话")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(ssh.cwd ?? "/root")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.green)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }

    // MARK: 终端输出

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if ssh.lines.isEmpty {
                        emptyState
                            .padding(.top, 36)
                    }

                    ForEach(ssh.lines) { line in
                        transcriptRow(line)
                    }

                    if ssh.isRunning {
                        HStack(spacing: 7) {
                            ProgressView()
                                .controlSize(.small)
                            Text("执行中…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(terminalBackground)
            .scrollIndicators(.automatic)
            .onChange(of: ssh.lines.count) {
                if let last = ssh.lines.last {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.green.opacity(0.8))
            Text("SSH 会话已就绪")
                .font(.subheadline.bold())
                .foregroundStyle(.white)
            Text("通过 SSH 直连服务器执行命令\n支持命令历史、常用片段和键盘快捷键")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func transcriptRow(_ line: SSHStore.Line) -> some View {
        Group {
            switch line.kind {
            case .input:
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("$")
                        .font(.system(size: ssh.fontSize, weight: .bold, design: .monospaced))
                        .foregroundStyle(.green)
                    Text(line.text)
                        .font(.system(size: ssh.fontSize, design: .monospaced))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }

            case .output:
                Text(line.text)
                    .font(.system(size: ssh.fontSize, design: .monospaced))
                    .foregroundStyle(terminalOutputColor)
                    .textSelection(.enabled)

            case .stderr:
                Text(line.text)
                    .font(.system(size: ssh.fontSize, design: .monospaced))
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)

            case .meta:
                let ok = (line.exitCode ?? 0) == 0
                HStack(spacing: 5) {
                    Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption2)
                    Text(ssh.metaText(for: line))
                        .font(.caption2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(ok ? Color.green.opacity(0.78) : Color.orange)

            case .system:
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                    Text(ssh.metaText(for: line))
                        .font(.caption)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.cyan.opacity(0.85))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 常用片段

    private var snippetBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    showSnippets = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.footnote)
                        .frame(width: 34, height: 30)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color(.tertiarySystemFill)))
                }

                ForEach(ssh.snippets.prefix(14)) { snippet in
                    Button {
                        submit(snippet.command)
                    } label: {
                        Text(snippet.name)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                    .contextMenu {
                        Button {
                            input = snippet.command
                            inputFocused = true
                        } label: {
                            Label("填入输入框", systemImage: "text.cursor")
                        }
                        Button {
                            showSnippets = true
                        } label: {
                            Label("管理片段", systemImage: "slider.horizontal.3")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: 命令输入

    private var inputBar: some View {
        HStack(spacing: 10) {
            Button {
                inputFocused.toggle()
            } label: {
                Image(systemName: "keyboard")
                    .font(.title3)
                    .foregroundStyle(inputFocused ? .green : .secondary)
            }
            .accessibilityLabel(inputFocused ? "隐藏快捷键" : "显示快捷键")

            TextField("输入命令，回车执行", text: $input)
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
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.green)
            }
            .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || ssh.isRunning)
        }
        .padding(12)
        .background(.ultraThinMaterial)
    }

    // MARK: Termius 风格键盘快捷栏

    private var shortcutBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                keyButton("ESC") {
                    input = ""
                }
                keyButton("Tab") {
                    tabPressed()
                }
                keyButton(systemImage: "chevron.up") {
                    historyUp()
                }
                keyButton(systemImage: "chevron.down") {
                    historyDown()
                }

                keyButton("粘贴") {
                    pasteFromClipboard()
                }

                ForEach(["/", "-", "|", "~", "$", ":", ";", "=", ".", "_", "'", "\"", "\\"], id: \.self) { symbol in
                    keyButton(symbol) {
                        input += symbol
                    }
                }

                keyButton(systemImage: "delete.left") {
                    if !input.isEmpty { input.removeLast() }
                }
                keyButton(systemImage: "keyboard.chevron.compact.down") {
                    inputFocused = false
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(height: 46)
        .frame(maxWidth: .infinity)
        .background(terminalBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private func keyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .frame(minWidth: 42, minHeight: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.10)))
        }
        .buttonStyle(.plain)
    }

    private func keyButton(systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .frame(minWidth: 42, minHeight: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.10)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 交互

    private func submit(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !ssh.isRunning else {
            toast("上一条命令执行中，请稍候")
            return
        }
        input = ""
        historyDraft = ""
        historyIndex = nil
        ssh.run(host: host, command: trimmed)
    }

    private func tabPressed() {
        if let completed = ssh.completeCommand(input) {
            input = completed
        } else {
            input += "\t"
        }
        inputFocused = true
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string else { return }
        let clean = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: "")
        input += clean
        inputFocused = true
        toast("已从剪贴板粘贴")
    }

    private func historyUp() {
        guard !ssh.history.isEmpty else { return }
        let nextIndex: Int
        if let current = historyIndex {
            guard current > 0 else { return }
            nextIndex = current - 1
        } else {
            historyDraft = input
            nextIndex = ssh.history.count - 1
        }
        historyIndex = nextIndex
        input = ssh.history[nextIndex]
        inputFocused = true
    }

    private func historyDown() {
        guard let current = historyIndex else { return }
        if current < ssh.history.count - 1 {
            let nextIndex = current + 1
            historyIndex = nextIndex
            input = ssh.history[nextIndex]
        } else {
            historyIndex = nil
            input = historyDraft
            historyDraft = ""
        }
        inputFocused = true
    }

    private func copyTranscript() {
        guard !ssh.lines.isEmpty else {
            toast("终端暂无输出")
            return
        }
        UIPasteboard.general.string = ssh.transcript()
        toast("已复制终端输出")
    }

    private func toast(_ message: String) {
        toastMessage = message
        let messageToClear = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if toastMessage == messageToClear {
                toastMessage = nil
            }
        }
    }
}

// MARK: - 命令历史

private struct SSHHistoryView: View {
    @EnvironmentObject var ssh: SSHStore
    @Environment(\.dismiss) private var dismiss

    @Binding var input: String
    @Binding var inputFocused: Bool
    @State private var query = ""

    private var visibleHistory: [String] {
        let reversed = ssh.history.reversed()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Array(reversed) }
        return Array(reversed.filter { $0.localizedCaseInsensitiveContains(text) })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(visibleHistory, id: \.self) { command in
                        Button {
                            input = command
                            inputFocused = true
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(command)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                ssh.removeHistory(command: command)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("最近命令")
                } footer: {
                    Text("点击命令会填入输入框，可修改后再次执行；最多保留 200 条。")
                }
            }
            .navigationTitle("命令历史")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索命令")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("清空全部历史", role: .destructive) {
                            ssh.clearHistory()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .overlay {
                if visibleHistory.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
    }
}

// MARK: - 命令片段管理

private struct SnippetManagerView: View {
    @EnvironmentObject var ssh: SSHStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        SnippetEditView(existing: nil)
                    } label: {
                        Label("新建命令片段", systemImage: "plus.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                ForEach(ssh.groupedSnippets, id: \.group) { section in
                    Section(section.group) {
                        ForEach(section.items) { item in
                            NavigationLink {
                                SnippetEditView(existing: item)
                            } label: {
                                snippetRow(item)
                            }
                            .swipeActions(edge: .trailing) {
                                if !item.isBuiltin {
                                    Button(role: .destructive) {
                                        ssh.removeSnippet(id: item.id)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("命令片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func snippetRow(_ item: SSHSnippet) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.name)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                if item.isBuiltin {
                    Text("内置")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.blue.opacity(0.14)))
                        .foregroundStyle(.blue)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Text(item.command)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 3)
    }
}

private struct SnippetEditView: View {
    @EnvironmentObject var ssh: SSHStore
    @Environment(\.dismiss) private var dismiss

    let existing: SSHSnippet?
    @State private var name = ""
    @State private var command = ""
    @State private var group = "自定义"

    private let groups = ["系统", "进程", "Docker", "GPU", "存储", "网络", "日志", "硬件", "自定义"]

    private var allGroups: [String] {
        groups.contains(group) ? groups : groups + [group]
    }

    var body: some View {
        Form {
            Section("片段内容") {
                TextField("名称", text: $name)
                TextField("命令", text: $command, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2...6)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("分组", selection: $group) {
                    ForEach(allGroups, id: \.self) { group in
                        Text(group).tag(group)
                    }
                }
                .pickerStyle(.menu)
            }

            Section {
                Button("保存") {
                    save()
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty ||
                          command.trimmingCharacters(in: .whitespaces).isEmpty)
            } footer: {
                if existing?.isBuiltin == true {
                    Text("内置片段不能直接修改，保存后会生成一份可自定义的副本。")
                } else {
                    Text("片段会保存在本机，点击模块页的片段按钮即可快速执行。")
                }
            }
        }
        .navigationTitle(existing == nil ? "新建片段" : "编辑片段")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            name = existing?.name ?? ""
            command = existing?.command ?? ""
            group = existing?.group ?? "自定义"
        }
    }

    private func save() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanCommand.isEmpty else { return }

        if let existing {
            var updated = existing
            updated.name = cleanName
            updated.command = cleanCommand
            updated.group = group
            updated.isBuiltin = false
            ssh.updateSnippet(updated)
        } else {
            ssh.addSnippet(name: cleanName, command: cleanCommand, group: group)
        }
    }
}