import SwiftUI
import UIKit

// MARK: - 终端键盘输入 (隐藏 UITextField 捕获逐键输入)

/// 用隐藏 UITextField 捕获键盘输入: 每按一个键把 replacementString 原样发给远程,
/// 输入框本身永远保持为空 (退格/回车等由回调处理)。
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
        context.coordinator.field = field
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        let tokenChanged = context.coordinator.lastToken != focusToken
        if tokenChanged {
            context.coordinator.lastToken = focusToken
        }
        if isFocused {
            if tokenChanged || uiView.window != nil, uiView.window != nil, !uiView.isFirstResponder {
                DispatchQueue.main.async { [weak uiView] in
                    uiView?.becomeFirstResponder()
                }
            }
        } else if uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: TerminalKeyboardView
        weak var field: UITextField?
        var lastToken = -1

        init(_ parent: TerminalKeyboardView) {
            self.parent = parent
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            if !string.isEmpty {
                parent.onText(string)
            }
            return false // 输入框保持为空
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onReturn()
            return false // 不收起键盘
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
            coord.parent.onText("\u{7f}")
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil,
           let coord = delegate as? TerminalKeyboardView.Coordinator,
           coord.parent.isFocused,
           !isFirstResponder {
            becomeFirstResponder()
        }
    }
}