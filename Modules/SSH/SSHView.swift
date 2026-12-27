import SwiftUI
import UIKit

/// 模块: SSH 终端 (PTY 交互式会话)
/// 支持 codex / vim / top / htop 等交互式 TUI 程序。
/// 参考 Termius: 持久会话、命令历史、自定义片段、特殊键工具栏、字号调节、输出复制。
struct SSHView: View {
    /// 独立 SSH 主机 (来自 SSH 模块自己的主机列表, 与监控服务器无关)
    let host: SSHHostConfig
    @StateObject private var session = TerminalSession()
    @StateObject private var ssh = SSHStore()

    @State private var keyboardFocused = false
    @State private var focusToken = 0
    @State private var ctrlSticky = false
    @State private var showHistory = false
    @State private var showSnippets = false
    @State private var showClearConfirm = false
    @State private var toastMessage: String?
    /// 切换输入法时 hide->show 间隔内延迟确认收起, 避免 resign 打断第三方输入法会话
    @State private var hideConfirmWork: DispatchWorkItem?
    /// 命令补全候选与远程命令列表缓存
    @State private var candidates: [CommandCompletion.Candidate] = []
    @State private var selectedIndex = 0
    /// 上次计算候选时的输入行, 用于避免重复计算
    @State private var lastCompletionLine = ""
    /// 刚被接受的候选文本: 该行不再重复弹面板, 直到用户继续输入
    @State private var acceptedLine: String?
    @State private var remoteCommands: [String] = []

    private let terminalBackground = Color(red: 0.055, green: 0.062, blue: 0.075)
    /// 补全面板高度 (标题行 + 4 条候选)
    private static let completionPanelHeight: CGFloat = 152

    var body: some View {
        VStack(spacing: 0) {
            connectionHeader
            terminalArea
            specialKeyBar
            snippetBar
            hiddenKeyboard
        }
        .navigationTitle("SSH 终端")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    if keyboardFocused {
                        dismissKeyboard()
                    } else {
                        keyboardFocused = true
                        focusToken += 1
                    }
                } label: {
                    Image(systemName: "keyboard")
                }
                .accessibilityLabel("显示/隐藏键盘")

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
                        copyScreen()
                    } label: {
                        Label("复制屏幕内容", systemImage: "doc.on.doc")
                    }

                    ShareLink(item: session.copyScreen()) {
                        Label("分享屏幕内容", systemImage: "square.and.arrow.up")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清屏", systemImage: "trash")
                    }

                    Divider()

                    Button("缩小字号") { ssh.changeFontSize(-0.5) }
                    Button("放大字号") { ssh.changeFontSize(0.5) }
                    Button("恢复默认字号") { ssh.resetFontSize() }

                    Divider()

                    if session.isRunning {
                        Button {
                            session.disconnect()
                            dismissKeyboard()
                        } label: {
                            Label("断开连接", systemImage: "link.badge.plus")
                        }
                    } else {
                        Button {
                            Task {
                                session.reconnect()
                            }
                        } label: {
                            Label("重新连接", systemImage: "arrow.clockwise")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showHistory) {
            SSHHistoryView { command in
                runCommand(command)
            }
            .environmentObject(ssh)
        }
        .sheet(isPresented: $showSnippets) {
            SnippetManagerView()
                .environmentObject(ssh)
        }
        .confirmationDialog("清空屏幕？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清屏", role: .destructive) {
                session.clearScreen()
                toast("屏幕已清空")
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("只清空当前屏幕内容，命令历史和片段会保留。")
        }
        // Termius 风格: 首次连接 / 密钥变化时让用户确认主机密钥指纹
        .alert(
            session.pendingHostKeyChallenge?.isChanged == true ? "主机密钥已变化" : "未信任的主机密钥",
            isPresented: Binding(
                get: { session.pendingHostKeyChallenge != nil },
                set: { if !$0 { session.pendingHostKeyChallenge = nil } }
            )
        ) {
            Button("信任并连接") {
                session.trustHostKeyAndReconnect()
            }
            Button("取消", role: .cancel) {
                session.pendingHostKeyChallenge = nil
            }
        } message: {
            if let c = session.pendingHostKeyChallenge {
                Text(c.promptText)
            }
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
            session.onCommand = { localLine in
                // 优先用屏幕回显的当前行, 这样方向键调出的历史命令也能正确入库;
                // 长命令折行时屏幕只有尾巴, 这种情况回退到本地跟踪
                let raw = session.screen.lineText(row: session.screen.cursorRow)
                let screenLine = CommandCompletion.stripPrompt(raw).trimmingCharacters(in: .whitespaces)
                let command: String
                if !localLine.isEmpty, localLine.hasSuffix(screenLine) {
                    command = localLine
                } else if !screenLine.isEmpty {
                    command = screenLine
                } else {
                    command = localLine
                }
                if !command.isEmpty { ssh.pushHistory(command) }
            }
        }
        .onDisappear {
            // 离开终端: 断开连接并释放保活资源 (屏幕常亮 / 后台静音声)
            session.disconnect()
            UIApplication.shared.isIdleTimerDisabled = false
            SSHBackgroundKeepAlive.shared.stop()
        }
        // 本地输入变化时立刻刷新候选 (比定时轮询更跟手)
        .onChange(of: session.typedInputVersion) { _, _ in
            refreshSuggestions()
        }
        .task {
            if !session.isRunning {
                await session.connect(
                    to: host,
                    cols: session.screen.cols,
                    rows: session.screen.rows
                )
            }
        }
        // 键盘通知同步真实状态: 避免 keyboardFocused 与实际键盘脱节 (如第三方输入法自动激活)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            hideConfirmWork?.cancel()
            keyboardFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            // 切换输入法时系统先 hide 再 show (间隔很短): 延迟确认收起。
            // 避免交换期间 resign 第一响应者打断搜狗等第三方输入法的会话,
            // 否则切回来时输入法会新开 session, 中英文状态被重置为默认英文。
            hideConfirmWork?.cancel()
            let work = DispatchWorkItem { keyboardFocused = false }
            hideConfirmWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
        .task {
            await loadRemoteCommandsIfNeeded()
            // 兜底轮询: 覆盖方向键调历史等由远程改变输入行的场景
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                await MainActor.run { refreshSuggestions() }
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    // MARK: 会话状态栏

    private var connectionHeader: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(session.isRunning ? Color.green : Color.orange)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(host.name.isEmpty ? "SSH 交互式终端" : host.name)
                    .font(.caption.bold())
                    .foregroundStyle(.primary)
                Text(host.addressText)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(session.statusText)
                    .font(.caption2)
                    .foregroundStyle(session.isRunning ? Color.green : Color.secondary)
                if let title = session.remoteTitle, !title.isEmpty {
                    Text(title)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
    }

    // MARK: 终端区域

    private var terminalArea: some View {
        ZStack(alignment: .bottom) {
            // 候选面板出现时终端整体上移让位 (不改终端行列数, 避免远程重排丢输出)
            TerminalCanvasView(session: session, fontSize: ssh.fontSize, ghost: ghostHint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -completionPanelOffset)

            completionPanel
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(terminalBackground)
        .clipped()
        .contentShape(Rectangle())
        .animation(.spring(duration: 0.26), value: candidates.count)
        .overlay(alignment: .bottomTrailing) {
                // 回看历史时显示"回到底部"按钮
                if session.screen.scrollOffset > 0 {
                    Button {
                        session.setScrollOffset(0)
                    } label: {
                        Label("回到底部", systemImage: "arrow.down")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(.thinMaterial))
                    }
                    .padding(.trailing, 12)
                    .padding(.bottom, 10)
                }
            }
            .onTapGesture {
                focusToken += 1
                keyboardFocused = true
            }
    }

    // MARK: 命令补全 (Termius 风格)

    /// 加载远程命令列表: 优先用 7 天缓存, 缺失时后台 exec 抓取并缓存
    private func loadRemoteCommandsIfNeeded() async {
        if let cached = CommandCompletion.cachedCommands(hostId: "\(host.id)") {
            await MainActor.run {
                remoteCommands = cached
                refreshSuggestions(force: true)
            }
            return
        }
        let fetched = await CommandCompletion.fetchRemoteCommands(host: host)
        guard !fetched.isEmpty else { return }
        CommandCompletion.saveCommands(fetched, hostId: "\(host.id)")
        await MainActor.run {
            remoteCommands = fetched
            refreshSuggestions(force: true)
        }
    }

    /// 当前输入行 (去掉提示符):
    /// 优先本地输入跟踪 (远程回显可能滞后), 本地为空或与屏幕分叉 (方向键调历史) 时以屏幕为准
    private func effectiveTypedLine() -> String {
        let raw = session.screen.lineText(row: session.screen.cursorRow)
        let screenLine = CommandCompletion.stripPrompt(raw).trimmingCharacters(in: .whitespaces)
        let local = session.currentTypedLine
        if local.isEmpty { return screenLine }
        if screenLine.isEmpty || local.hasPrefix(screenLine) { return local }
        return screenLine
    }

    /// 生成补全候选 (整条历史命令 / 片段 / 远程命令)
    private func refreshSuggestions(force: Bool = false) {
        // 全屏程序 (vim/top/codex 等) 不做补全
        guard !session.screen.isAltScreen else {
            if !candidates.isEmpty { candidates = [] }
            return
        }
        let line = effectiveTypedLine()
        if !force, line == lastCompletionLine { return }
        lastCompletionLine = line

        // 刚接受过的候选行不再重复弹面板 (用户继续输入后恢复)
        if let accepted = acceptedLine {
            if line == accepted {
                if !candidates.isEmpty { candidates = [] }
                return
            }
            acceptedLine = nil
        }

        let source = CommandCompletion.Source(
            history: ssh.history,
            snippets: ssh.customSnippets.map { $0.command } + SSHStore.builtinSnippets.map { $0.command },
            remoteCommands: remoteCommands
        )
        let next = CommandCompletion.candidates(for: line, source: source)
        if next != candidates {
            candidates = next
            selectedIndex = 0
        }
    }

    /// 行内 ghost 提示: 最佳候选相对当前输入行的剩余部分 (像 fish 那样暗色显示)
    private var ghostHint: TerminalGhost? {
        guard !candidates.isEmpty else { return nil }
        let candidate = candidates.indices.contains(selectedIndex) ? candidates[selectedIndex] : candidates[0]
        let line = effectiveTypedLine()
        guard !line.isEmpty, candidate.text.count > line.count, candidate.text.hasPrefix(line) else { return nil }
        // 光标必须落在提示符之后
        let raw = session.screen.lineText(row: session.screen.cursorRow)
        let promptLength = raw.count - CommandCompletion.stripPrompt(raw).count
        guard session.screen.cursorCol > promptLength else { return nil }
        return TerminalGhost(
            text: String(candidate.text.dropFirst(line.count)),
            row: session.screen.cursorRow,
            col: session.screen.cursorCol
        )
    }

    /// 接受候选: 候选以当前行开头时只补差值, 否则清空远程当前行后整行插入。
    /// 绝不重复发送已输入的内容 (codex -> codexcodex 那类问题)
    private func accept(_ candidate: CommandCompletion.Candidate) {
        let line = effectiveTypedLine()
        let text = candidate.text
        if !line.isEmpty, text.hasPrefix(line) {
            let suffix = String(text.dropFirst(line.count))
            session.sendText(suffix)
            session.noteTyped(suffix)
        } else {
            // Ctrl+U 清掉远程当前行 (bash/zsh/fish 通用), 再插入整条候选
            session.sendText("\u{15}")
            session.noteLineCleared()
            session.sendText(text)
            session.noteTyped(text)
        }
        acceptedLine = text
        candidates = []
        selectedIndex = 0
    }

    /// 候选上下移动
    private func moveSelection(_ delta: Int) {
        guard !candidates.isEmpty else { return }
        let next = selectedIndex + delta
        guard next >= 0, next < candidates.count else { return }
        selectedIndex = next
    }

    /// 接受当前选中的候选
    private func acceptSelected() {
        guard candidates.indices.contains(selectedIndex) else { return }
        accept(candidates[selectedIndex])
    }

    /// 关闭候选面板 (Esc)
    private func dismissCandidates() {
        candidates = []
        selectedIndex = 0
    }

    /// 上下键: 候选面板可见时用于选择, 否则发给远程 (浏览命令历史)
    private func handleArrowKey(_ delta: Int) {
        if !candidates.isEmpty {
            moveSelection(delta)
        } else {
            session.send(session.screen.arrowSequence(delta < 0 ? 1 : 2))
        }
    }

    /// Termius 风格补全面板: 位于终端与特殊键栏之间的竖排候选列表。
    /// 面板占用真实布局空间, 终端随之变高, 正在输入的那一行始终可见
    private var completionPanel: some View {
        ZStack {
            if !candidates.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.caption2)
                            .foregroundStyle(Color.blue)
                        Text("补全 \(candidates.count)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.white.opacity(0.85))
                        Spacer()
                        Text("↑↓ 选择 · Tab 插入 · Esc 关闭")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)

                    Divider().overlay(Color.white.opacity(0.08))

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 0) {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                                candidateRow(candidate, selected: index == selectedIndex)
                            }
                        }
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(height: candidates.isEmpty ? 0 : Self.completionPanelHeight)
        .clipped()
        .background(terminalBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    /// 候选面板占位高度 (终端相应上移)
    private var completionPanelOffset: CGFloat {
        candidates.isEmpty ? 0 : Self.completionPanelHeight
    }

    /// 单条候选
    private func candidateRow(_ candidate: CommandCompletion.Candidate, selected: Bool) -> some View {
        Button {
            accept(candidate)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: candidate.kind.symbolName)
                    .font(.caption2)
                    .foregroundStyle(selected ? Color.blue : Color.secondary)
                    .frame(width: 14)
                Text(candidate.text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(candidate.kind.label)
                    .font(.caption2)
                    .foregroundStyle(selected ? Color.blue.opacity(0.95) : Color.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? Color.blue.opacity(0.22) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Termius 风格特殊键工具栏

    private var specialKeyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                keyButton("ESC") {
                    session.sendText("\u{1B}")
                }
                keyButton("TAB") {
                    if candidates.isEmpty {
                        session.sendText("\u{9}")
                    } else {
                        acceptSelected()
                    }
                }
                keyButton("^", active: ctrlSticky) {
                    ctrlSticky.toggle()
                    if ctrlSticky { toast("Ctrl 已激活，按下一个键组合发送") }
                }
                keyButton(systemImage: "chevron.left") {
                    session.send(session.screen.arrowSequence(4))
                }
                keyButton(systemImage: "chevron.up") {
                    handleArrowKey(-1)
                }
                keyButton(systemImage: "chevron.down") {
                    handleArrowKey(1)
                }
                keyButton(systemImage: "chevron.right") {
                    session.send(session.screen.arrowSequence(3))
                }
                keyButton(systemImage: "delete.left") {
                    session.sendText("\u{7F}")
                    session.noteTyped("\u{7F}")
                }
                keyButton("粘贴") {
                    pasteFromClipboard()
                }

                ForEach(["/", "-", "|", "~", "$", ":", ";", "=", ".", "_", "'", "\"", "\\"], id: \.self) { symbol in
                    keyButton(symbol) {
                        handleKeyboardText(symbol)
                    }
                }

                keyButton(systemImage: "keyboard.chevron.compact.down") {
                    dismissKeyboard()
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

    private func keyButton(_ title: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(active ? Color.black : Color.white.opacity(0.92))
                .frame(minWidth: 42, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(active ? Color.green : Color.white.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
    }

    private func keyButton(systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .frame(minWidth: 42, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.white.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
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
                        runCommand(snippet.command)
                    } label: {
                        Text(snippet.name)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                    }
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = snippet.command
                            toast("片段已复制")
                        } label: {
                            Label("复制命令", systemImage: "doc.on.doc")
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

    // MARK: 隐藏键盘输入

    private var hiddenKeyboard: some View {
        TerminalKeyboardView(
            isFocused: $keyboardFocused,
            focusToken: focusToken,
            onText: handleKeyboardText,
            onReturn: {
                dismissCandidates()
                session.sendText("\r")
                session.noteTyped("\r")
            }
        )
        .frame(width: 1, height: 1)
        .opacity(0.02)
    }

    // MARK: 交互

    /// 键盘字符输入 (含 Ctrl 组合处理)
    private func handleKeyboardText(_ text: String) {
        if ctrlSticky {
            ctrlSticky = false
            for ch in text {
                let code = Self.controlCode(ch)
                session.send(Data([code]))
                // Ctrl+C / Ctrl+U 会清空远程当前行, 同步清掉本地跟踪
                if code == 3 || code == 21 { session.noteLineCleared() }
            }
            return
        }
        // 候选面板可见时: 上下键选择候选, Tab 插入, Esc 关闭面板
        if !candidates.isEmpty {
            switch text {
            case "\u{1B}[A", "\u{1B}OA": moveSelection(-1); return
            case "\u{1B}[B", "\u{1B}OB": moveSelection(1); return
            case "\u{1B}": dismissCandidates(); return
            case "\t": acceptSelected(); return
            default: break
            }
        }
        session.sendText(text)
        session.noteTyped(text)
    }

    /// Ctrl + 字符 -> 控制码
    private static func controlCode(_ ch: Character) -> UInt8 {
        guard let scalar = ch.unicodeScalars.first else { return 0 }
        let v = scalar.value
        switch v {
        case 97...122: return UInt8(v - 96)   // a-z -> 0x01-0x1A
        case 65...90: return UInt8(v - 64)    // A-Z -> 0x01-0x1A
        case 32, 64: return 0                 // 空格 / @ -> NUL
        case 91...96: return UInt8(v - 64)    // [ \ ] ^ _ ` -> 0x1B-0x20
        default: return UInt8(v & 0x1F)
        }
    }

    /// 发送命令并回车 (片段/历史)
    private func runCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.sendText(trimmed + "\r")
        session.noteTyped(trimmed + "\r")
        focusToken += 1
        keyboardFocused = true
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string else {
            toast("剪贴板为空")
            return
        }
        // 统一换行为 \r, 并按括号粘贴模式包装
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r")
        if session.screen.bracketedPaste {
            session.sendText("\u{1B}[200~" + normalized + "\u{1B}[201~")
        } else {
            session.sendText(normalized)
        }
        session.noteTyped(normalized)
        toast("已粘贴")
    }

    private func copyScreen() {
        let text = session.copyScreen()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            toast("屏幕暂无内容")
            return
        }
        UIPasteboard.general.string = text
        toast("已复制屏幕内容")
    }

    /// 收起键盘: 绑定置 false + 系统级兜底 (让当前第一响应者直接 resign)
    private func dismissKeyboard() {
        hideConfirmWork?.cancel()
        keyboardFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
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

    var onSelect: (String) -> Void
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
                            onSelect(command)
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
                    Text("点击命令会直接发送到终端执行；最多保留 200 条。")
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
                    Text("片段会保存在本机，点击终端页的片段按钮即可快速执行。")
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
