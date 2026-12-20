import SwiftUI
import UIKit

// MARK: - 终端键盘输入 (隐藏 UITextField 捕获逐键输入)

/// 用隐藏 UITextField 捕获键盘输入: 每按一个键把 replacementString 原样发给远程。
/// 输入框始终保留一个不可见的哨兵字符: 部分第三方输入法 (搜狗等) 在输入框为空时
/// 会吞掉退格键, 导致删除回调不触发; 有哨兵字符后退格走正常删除路径
/// (deleteBackward / shouldChangeCharactersIn), 两条路径都兜底。
struct TerminalKeyboardView: UIViewRepresentable {
    @Binding var isFocused: Bool
    /// 每次递增都会强制重新聚焦 (点击终端区域时调用)
    var focusToken: Int = 0
    /// 普通字符输入 (含退格 \u{7f})
    var onText: (String) -> Void
    /// 回车键
    var onReturn: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = TerminalInputField()
        field.keyboardType = .asciiCapable
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.keyboardAppearance = .dark
        field.returnKeyType = .default
        field.textContentType = .none
        field.tintColor = .clear
        field.backgroundColor = .clear
        field.textColor = .clear
        field.delegate = context.coordinator
        // 不可见哨兵字符: 保证输入框始终有可删除内容
        field.text = " "
        context.coordinator.field = field
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        let tokenChanged = context.coordinator.lastToken != focusToken
        if tokenChanged {
            context.coordinator.lastToken = focusToken
        }
        let coordinator = context.coordinator
        if isFocused {
            // 仅在 token 变化 (点终端/片段/键盘按钮) 时显式聚焦。
            // 不再每帧自动抢焦点, 避免打断搜狗等第三方输入法的组合输入导致面板错乱。
            if tokenChanged, uiView.window != nil {
                DispatchQueue.main.async {
                    guard coordinator.parent.isFocused,
                          let field = coordinator.field,
                          field.window != nil,
                          !field.isFirstResponder else { return }
                    field.becomeFirstResponder()
                }
            }
        } else if uiView.isFirstResponder {
            // 延迟收起; 直接使用 uiView 确保可靠
            DispatchQueue.main.async {
                uiView.resignFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: TerminalKeyboardView
        weak var field: UITextField?
        var lastToken = -1
        /// 退格去重: 同一次按键可能同时触发 deleteBackward 与 shouldChange, 避免重复发 DEL
        private var lastBackspaceAt = Date.distantPast

        init(_ parent: TerminalKeyboardView) {
            self.parent = parent
        }

        /// 向远程发送 DEL (40ms 内去重)
        func emitBackspace() {
            let now = Date()
            if now.timeIntervalSince(lastBackspaceAt) < 0.04 { return }
            lastBackspaceAt = now
            parent.onText("\u{7f}")
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            moveCursorToEnd(textField)
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            if string.isEmpty {
                // 删除操作 (退格 / 选中删除): 发 DEL
                emitBackspace()
            } else {
                parent.onText(string)
            }
            DispatchQueue.main.async { [weak textField] in
                guard let textField else { return }
                moveCursorToEnd(textField)
            }
            return false // 输入框保持哨兵字符, 由终端回显负责显示
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onReturn()
            return false // 不收起键盘
        }

        /// 光标保持在末尾 (哨兵字符之后), 确保下一次退格命中删除路径
        private func moveCursorToEnd(_ textField: UITextField) {
            guard let doc = textField.beginningOfDocument else { return }
            let length = (textField.text ?? "").utf16.count
            guard let end = textField.position(from: doc, offset: length) else { return }
            textField.selectedTextRange = textField.textRange(from: end, to: end)
        }
    }
}

/// 终端专用输入框: 屏蔽编辑菜单, 退格键直接发 DEL
final class TerminalInputField: UITextField {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        false
    }

    override func deleteBackward() {
        if let coord = delegate as? TerminalKeyboardView.Coordinator {
            coord.emitBackspace()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // 哨兵字符丢失时恢复
            if (text ?? "").isEmpty { text = " " }
            if let coord = delegate as? TerminalKeyboardView.Coordinator,
               coord.parent.isFocused,
               !isFirstResponder {
                becomeFirstResponder()
            }
        }
    }
}