import Foundation
import UIKit

// MARK: - 终端颜色

enum TerminalColor: Hashable {
    case `default`
    case indexed(Int)
    case rgb(UInt8, UInt8, UInt8)
}

enum TerminalPalette {
    /// xterm 标准 16 色
    static let base16: [(UInt8, UInt8, UInt8)] = [
        (0, 0, 0), (205, 0, 0), (0, 205, 0), (205, 205, 0),
        (0, 0, 238), (205, 0, 205), (0, 205, 205), (229, 229, 229),
        (127, 127, 127), (255, 0, 0), (0, 255, 0), (255, 255, 0),
        (92, 92, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255),
    ]

    /// xterm/Moba 渲染规则: bold + 基本色 (0-7) 映射到亮色变体 (8-15)。
    /// 例如 ls 目录色 01;34 应渲染为亮蓝, 与 MobaXterm/xterm 一致。
    static func resolvedFG(_ cell: TerminalCell) -> TerminalColor {
        if cell.flags.contains(.bold), case let .indexed(i) = cell.fg, (0...7).contains(i) {
            return .indexed(i + 8)
        }
        return cell.fg
    }

    static func uiColor(for color: TerminalColor, fallback: UIColor) -> UIColor {
        switch color {
        case .default:
            return fallback
        case .rgb(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        case .indexed(let idx):
            if idx < 16 {
                let (r, g, b) = base16[idx]
                return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
            }
            if idx < 232 {
                let n = idx - 16
                let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
                let r = levels[n / 36]
                let g = levels[(n / 6) % 6]
                let b = levels[n % 6]
                return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
            }
            let v = 8 + 10 * (idx - 232)
            return UIColor(white: CGFloat(v) / 255, alpha: 1)
        }
    }
}

// MARK: - 单元格属性

struct CellFlags: OptionSet {
    let rawValue: UInt8
    static let bold = CellFlags(rawValue: 1 << 0)
    static let faint = CellFlags(rawValue: 1 << 1)
    static let italic = CellFlags(rawValue: 1 << 2)
    static let underline = CellFlags(rawValue: 1 << 3)
    static let inverse = CellFlags(rawValue: 1 << 4)
    static let hidden = CellFlags(rawValue: 1 << 5)
    static let strikethrough = CellFlags(rawValue: 1 << 6)
}

struct TerminalCell {
    var character: Character = " "
    var fg: TerminalColor = .default
    var bg: TerminalColor = .default
    var flags: CellFlags = []
    /// 宽字符 (CJK/emoji) 的占位续格
    var isWideContinuation = false
    /// 本格是一个宽字符的起始格
    var isWideStart = false
}

// MARK: - VT100/xterm 终端屏幕模拟器

/// 维护一个 cols x rows 的字符网格, 解析 ANSI/VT100/xterm 转义序列。
/// 支持: 光标移动/擦除/滚动区域/SGR 颜色 (16/256/真彩)/插入删除行列字符/
///       备用屏幕/自动换行/组合字符/宽字符/OSC 标题/DSR 光标位置报告等。
final class TerminalScreen {
    private(set) var cols: Int
    private(set) var rows: Int

    private var grid: [[TerminalCell]]
    private var savedMainGrid: [[TerminalCell]]?
    private var useAltScreen = false

    /// 是否处于全屏程序 (vim/top/codex 等 TUI): 此时不做命令补全
    var isAltScreen: Bool { useAltScreen }

    private(set) var cursorRow = 0
    private(set) var cursorCol = 0
    private(set) var cursorVisible = true
    /// 0 块状 / 1 下划线 / 2 竖线
    private(set) var cursorStyle = 0
    private(set) var title: String?

    // SGR 当前状态
    private var fg: TerminalColor = .default
    private var bg: TerminalColor = .default
    private var bold = false
    private var faint = false
    private var italic = false
    private var underline = false
    private var inverse = false
    private var hidden = false
    private var strikethrough = false

    // 模式
    private var autoWrap = true
    private var insertMode = false
    private var originMode = false
    private(set) var bracketedPaste = false
    private var applicationCursorKeys = false

    // 滚动区域 (0-based, bottom 为开区间)
    private var scrollTop = 0
    private var scrollBottom = 0

    // 自动换行挂起标记
    private var pendingWrap = false

    // 保存的光标
    private var savedCursor: (row: Int, col: Int)?
    private var altSavedCursor: (row: Int, col: Int)?

    // 回看缓冲 (scrollback): 滚出屏幕顶部的历史行
    private var scrollback: [[TerminalCell]] = []
    private static let maxScrollbackLines = 3000
    /// 回看偏移: 0 = 最新屏幕; N = 向上回看 N 行
    private(set) var scrollOffset = 0

    // 解析器状态
    private enum ParserState {
        case ground, escape, csi, osc, oscEscape, dcs, charset
    }
    private var state: ParserState = .ground
    private var params: [Int] = []
    private var paramCurrent = 0
    private var hasParam = false
    private var privateMode = false
    private var intermediates: [Character] = []
    private var oscBuffer: [UInt8] = []

    // UTF-8 增量解码
    private var utf8Bytes: [UInt8] = []
    private var utf8Remaining = 0

    /// 响铃回调
    var onBell: (() -> Void)?
    /// 窗口标题变化回调
    var onTitleChange: ((String?) -> Void)?
    /// 需要回传给远程的响应 (DSR/DA 等), 写入 stdin
    var onReply: ((Data) -> Void)?

    init(cols: Int, rows: Int) {
        self.cols = max(2, cols)
        self.rows = max(2, rows)
        self.grid = TerminalScreen.blankGrid(cols: self.cols, rows: self.rows)
        self.scrollBottom = self.rows
    }

    // MARK: 公共访问

    func cell(row: Int, col: Int) -> TerminalCell {
        guard row >= 0, row < rows, col >= 0, col < cols else { return TerminalCell() }
        return grid[row][col]
    }

    /// 读取指定行的文本 (补全引擎取当前输入行用; 跳过宽字符续格)
    func lineText(row: Int) -> String {
        guard row >= 0, row < rows else { return "" }
        var s = ""
        for col in 0..<cols {
            let c = grid[row][col]
            if c.isWideContinuation { continue }
            s.append(c.character)
        }
        return s
    }

    var scrollbackCount: Int { scrollback.count }

    func scrollbackCell(row: Int, col: Int) -> TerminalCell {
        guard row >= 0, row < scrollback.count else { return TerminalCell() }
        let line = scrollback[row]
        guard col >= 0, col < line.count else { return TerminalCell() }
        return line[col]
    }

    /// 设置回看偏移 (0 = 最新屏幕, 最大 = scrollback.count)
    func setScrollOffset(_ n: Int) {
        scrollOffset = min(max(n, 0), scrollback.count)
    }

    var isApplicationCursorKeys: Bool { applicationCursorKeys }

    /// 方向键序列: 1上 2下 3右 4左
    func arrowSequence(_ direction: Int) -> Data {
        let letters = ["A", "B", "C", "D"]
        let letter = letters[min(max(direction - 1, 0), 3)]
        if applicationCursorKeys {
            return Data("\u{1B}O\(letter)".utf8)
        }
        return Data("\u{1B}[\(letter)".utf8)
    }

    /// 当前屏幕文本 (用于复制)
    func snapshotText() -> String {
        var lines: [String] = []
        // 包含回看缓冲 (历史内容), 方便整屏复制
        for row in 0..<scrollback.count {
            var line = ""
            for col in 0..<scrollback[row].count {
                let cell = scrollback[row][col]
                if cell.isWideContinuation { continue }
                line.append(cell.character)
            }
            lines.append(rtrim(line))
        }
        for row in 0..<rows {
            var line = ""
            for col in 0..<cols {
                let cell = grid[row][col]
                if cell.isWideContinuation { continue }
                line.append(cell.character)
            }
            lines.append(rtrim(line))
        }
        while let last = lines.last, last.isEmpty, lines.count > 1 {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    func clearAll() {
        for row in 0..<rows { grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg) }
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        scrollback.removeAll()
        scrollOffset = 0
    }

    // MARK: 尺寸变化

    func resize(cols newCols: Int, rows newRows: Int) {
        let c = max(2, newCols)
        let r = max(2, newRows)
        guard c != cols || r != rows else { return }

        var newGrid = TerminalScreen.blankGrid(cols: c, rows: r)
        let copyRows = min(rows, r)
        let copyCols = min(cols, c)
        for row in 0..<copyRows {
            for col in 0..<copyCols {
                newGrid[row][col] = grid[row][col]
            }
        }
        grid = newGrid
        if let saved = savedMainGrid {
            var newSaved = TerminalScreen.blankGrid(cols: c, rows: r)
            for row in 0..<copyRows {
                for col in 0..<copyCols {
                    newSaved[row][col] = saved[row][col]
                }
            }
            savedMainGrid = newSaved
        }
        cols = c
        rows = r
        scrollBottom = r
        scrollTop = 0
        cursorRow = min(cursorRow, r - 1)
        cursorCol = min(cursorCol, c - 1)
        pendingWrap = false
    }

    // MARK: 字节输入

    func feed(_ bytes: [UInt8]) {
        for b in bytes { process(b) }
    }

    private func process(_ b: UInt8) {
        // UTF-8 续字节
        if utf8Remaining > 0 {
            if b & 0xC0 == 0x80 {
                utf8Bytes.append(b)
                utf8Remaining -= 1
                if utf8Remaining == 0 { flushUTF8() }
                return
            }
            utf8Bytes.removeAll()
            utf8Remaining = 0
        }

        switch state {
        case .ground: processGround(b)
        case .escape: processEscape(b)
        case .csi: processCSI(b)
        case .osc: processOSC(b)
        case .oscEscape: processOSCEscape(b)
        case .dcs: processDCS(b)
        case .charset: state = .ground
        }
    }

    private func flushUTF8() {
        guard !utf8Bytes.isEmpty else { return }
        let text = String(decoding: utf8Bytes, as: UTF8.self)
        utf8Bytes.removeAll()
        if let ch = text.first {
            putPrintable(ch)
        }
    }

    // MARK: Ground 态 (普通字符与控制码)

    private func processGround(_ b: UInt8) {
        switch b {
        case 0x1B:
            state = .escape
        case 0x07:
            onBell?()
        case 0x08: // BS 退格
            if cursorCol > 0 { cursorCol -= 1 }
            pendingWrap = false
        case 0x09: // HT 制表符
            tabForward()
        case 0x0A, 0x0B, 0x0C: // LF / VT / FF
            lineFeed()
        case 0x0D: // CR
            cursorCol = 0
            pendingWrap = false
        case 0x0E, 0x0F: // SO / SI (字符集切换, 忽略)
            break
        default:
            if b < 0x20 {
                break // 其余 C0 控制码忽略
            }
            if b < 0x80 {
                putPrintable(Character(UnicodeScalar(b)))
            } else if b & 0xE0 == 0xC0 {
                utf8Bytes = [b]; utf8Remaining = 1
            } else if b & 0xF0 == 0xE0 {
                utf8Bytes = [b]; utf8Remaining = 2
            } else if b & 0xF8 == 0xF0 {
                utf8Bytes = [b]; utf8Remaining = 3
            }
        }
    }

    // MARK: Escape 态

    private func processEscape(_ b: UInt8) {
        switch b {
        case 0x5B: // [
            state = .csi
            params = []
            paramCurrent = 0
            hasParam = false
            privateMode = false
            intermediates = []
        case 0x5D: // ]
            state = .osc
            oscBuffer = []
        case 0x50: // P (DCS)
            state = .dcs
            oscBuffer = []
        case 0x58, 0x5E, 0x5F: // X ^ _ (SOS/PM/APC)
            state = .osc
            oscBuffer = []
        case 0x28, 0x29, 0x2A, 0x2B: // ( ) * + 字符集 designation
            state = .charset
        case 0x44: // D IND
            cursorDown(1, clampToScreen: false)
        case 0x45: // E NEL
            cursorCol = 0
            lineFeed()
        case 0x4D: // M RI 反向换行
            cursorUp(1, clampToScreen: false)
        case 0x43: // C HPA
            tabForward()
        case 0x37: // 7 DECSC 保存光标
            savedCursor = (cursorRow, cursorCol)
        case 0x38: // 8 DECRC 恢复光标
            if let (r, c) = savedCursor {
                cursorRow = min(r, rows - 1)
                cursorCol = min(c, cols - 1)
            }
        case 0x3D, 0x3E: // = > 小键盘模式
            break
        case 0x63: // c RIS 完全复位
            fullReset()
        default:
            state = .ground
        }
    }

    private func fullReset() {
        state = .ground
        grid = TerminalScreen.blankGrid(cols: cols, rows: rows)
        savedMainGrid = nil
        useAltScreen = false
        cursorRow = 0
        cursorCol = 0
        cursorVisible = true
        cursorStyle = 0
        fg = .default
        bg = .default
        bold = false; faint = false; italic = false; underline = false
        inverse = false; hidden = false; strikethrough = false
        autoWrap = true
        insertMode = false
        originMode = false
        bracketedPaste = false
        applicationCursorKeys = false
        scrollTop = 0
        scrollBottom = rows
        pendingWrap = false
        savedCursor = nil
        altSavedCursor = nil
        params = []
        intermediates = []
    }

    // MARK: CSI 态

    private func processCSI(_ b: UInt8) {
        switch b {
        case 0x30...0x39: // 0-9 参数
            paramCurrent = paramCurrent * 10 + Int(b - 0x30)
            hasParam = true
            if paramCurrent > 65535 { paramCurrent = 65535 }
        case 0x3B: // ; 参数分隔
            params.append(hasParam ? paramCurrent : 0)
            paramCurrent = 0
            hasParam = false
        case 0x3F: // ? 私有模式前缀
            privateMode = true
        case 0x3C...0x3E: // < = >
            break
        case 0x20...0x2F: // 中间字节
            intermediates.append(Character(Unicode.Scalar(b)))
        case 0x40...0x7E: // 终结字节
            if hasParam { params.append(paramCurrent) }
            dispatchCSI(final: b)
            state = .ground
        default:
            state = .ground
        }
    }

    private func num(_ idx: Int, _ fallback: Int) -> Int {
        guard idx < params.count else { return fallback }
        let v = params[idx]
        return v > 0 ? v : fallback
    }

    private func dispatchCSI(final: UInt8) {
        let p = params

        switch final {
        case 0x41: // A 光标上移
            cursorUp(num(0, 1), clampToScreen: true)
        case 0x42: // B 光标下移
            cursorDown(num(0, 1), clampToScreen: true)
        case 0x43: // C 光标右移
            cursorCol = min(cursorCol + num(0, 1), cols - 1)
            pendingWrap = false
        case 0x44: // D 光标左移
            cursorCol = max(cursorCol - num(0, 1), 0)
            pendingWrap = false
        case 0x45: // E 光标到下方 n 行行首
            cursorCol = 0
            cursorDown(num(0, 1), clampToScreen: true)
        case 0x46: // F 光标到上方 n 行行首
            cursorCol = 0
            cursorUp(num(0, 1), clampToScreen: true)
        case 0x47: // G 列定位 (CHA)
            cursorCol = min(max(num(0, 1) - 1, 0), cols - 1)
            pendingWrap = false
        case 0x60: // ` 列定位 (HPA, 同 G)
            cursorCol = min(max(num(0, 1) - 1, 0), cols - 1)
            pendingWrap = false
        case 0x64: // d 行定位 (VPA)
            let row = num(0, 1) - 1 + (originMode ? scrollTop : 0)
            cursorRow = min(max(row, originMode ? scrollTop : 0), rows - 1)
            pendingWrap = false
        case 0x48, 0x66: // H / f 光标定位 (CUP)
            let row = num(0, 1) - 1 + (originMode ? scrollTop : 0)
            let col = num(1, 1) - 1
            cursorRow = min(max(row, originMode ? scrollTop : 0), rows - 1)
            cursorCol = min(max(col, 0), cols - 1)
            pendingWrap = false
        case 0x4A: // J 擦除显示
            eraseDisplay(num(0, 0))
        case 0x4B: // K 擦除行
            eraseLine(num(0, 0))
        case 0x4C: // L 插入行
            insertLines(num(0, 1))
        case 0x4D: // M 删除行
            deleteLines(num(0, 1))
        case 0x50: // P 删除字符
            deleteChars(num(0, 1))
        case 0x40: // @ 插入空格
            insertChars(num(0, 1))
        case 0x58: // X 擦除字符
            eraseChars(num(0, 1))
        case 0x53: // S 上卷
            scrollRegionUp(num(0, 1))
        case 0x54: // T 下卷
            scrollRegionDown(num(0, 1))
        case 0x72: // r 设置滚动区域 (DECSTBM)
            setScrollRegion(top: num(0, 1), bottom: p.count > 1 ? num(1, rows) : rows)
        case 0x73: // s 保存光标 (ANSI.SYS)
            savedCursor = (cursorRow, cursorCol)
        case 0x75: // u 恢复光标
            if let (r, c) = savedCursor {
                cursorRow = min(r, rows - 1)
                cursorCol = min(c, cols - 1)
            }
        case 0x6D: // m SGR
            applySGR()
        case 0x68: // h 设置模式
            setModes(set: true)
        case 0x6C: // l 重置模式
            setModes(set: false)
        case 0x6E: // n 设备状态报告 (DSR)
            handleDSR()
        case 0x63: // c 设备属性 (DA)
            onReply?(Data("\u{1B}[?1;2c".utf8))
        case 0x71: // q 光标样式 (DECSCUSR, 中间字节 SP)
            if intermediates.contains(" ") {
                cursorStyle = min(max(num(0, 0), 0), 2)
            }
        case 0x74: // t 窗口操作 (忽略)
            break
        case 0x7A: // z 光标位置 (忽略)
            break
        default:
            break
        }

        // Kitty 键盘协议查询: CSI ? u -> 回复 CSI ? 0 u (无增强功能)
        if final == 0x75 && privateMode && p.isEmpty && intermediates.isEmpty {
            onReply?(Data("\u{1B}[?0u".utf8))
        }
    }

    private func handleDSR() {
        switch num(0, 0) {
        case 5:
            onReply?(Data("\u{1B}[0n".utf8))
        case 6:
            onReply?(Data("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R".utf8))
        default:
            break
        }
    }

    // MARK: SGR

    private func applySGR() {
        let list = params.isEmpty ? [0] : params
        var i = 0
        while i < list.count {
            let v = list[i]
            switch v {
            case 0:
                fg = .default; bg = .default
                bold = false; faint = false; italic = false; underline = false
                inverse = false; hidden = false; strikethrough = false
            case 1: bold = true
            case 2: faint = true
            case 3: italic = true
            case 4: underline = true
            case 5, 6: break
            case 7: inverse = true
            case 8: hidden = true
            case 9: strikethrough = true
            case 21: underline = true
            case 22: bold = false; faint = false
            case 23: italic = false
            case 24: underline = false
            case 25: break
            case 26: break
            case 27: inverse = false
            case 28: hidden = false
            case 29: strikethrough = false
            case 30...37: fg = .indexed(v - 30)
            case 38:
                if i + 1 < list.count && list[i + 1] == 5 && i + 2 < list.count {
                    fg = .indexed(list[i + 2])
                    i += 2
                } else if i + 1 < list.count && list[i + 1] == 2 && i + 4 < list.count {
                    fg = .rgb(UInt8(clamping: list[i + 2]), UInt8(clamping: list[i + 3]), UInt8(clamping: list[i + 4]))
                    i += 4
                }
            case 39: fg = .default
            case 40...47: bg = .indexed(v - 40)
            case 48:
                if i + 1 < list.count && list[i + 1] == 5 && i + 2 < list.count {
                    bg = .indexed(list[i + 2])
                    i += 2
                } else if i + 1 < list.count && list[i + 1] == 2 && i + 4 < list.count {
                    bg = .rgb(UInt8(clamping: list[i + 2]), UInt8(clamping: list[i + 3]), UInt8(clamping: list[i + 4]))
                    i += 4
                }
            case 49: bg = .default
            case 90...97: fg = .indexed(v - 90 + 8)
            case 100...107: bg = .indexed(v - 100 + 8)
            default: break
            }
            i += 1
        }
    }

    private var currentFlags: CellFlags {
        var flags: CellFlags = []
        if bold { flags.insert(.bold) }
        if faint { flags.insert(.faint) }
        if italic { flags.insert(.italic) }
        if underline { flags.insert(.underline) }
        if inverse { flags.insert(.inverse) }
        if hidden { flags.insert(.hidden) }
        if strikethrough { flags.insert(.strikethrough) }
        return flags
    }

    // MARK: 模式设置/重置

    private func setModes(set: Bool) {
        let values = params.isEmpty ? [0] : params
        for v in values {
            switch v {
            case 1: applicationCursorKeys = set
            case 4: insertMode = set
            case 6: originMode = set
            case 7: autoWrap = set
            case 25: cursorVisible = set
            case 1049:
                if set { enterAltScreen(saveCursor: true) } else { leaveAltScreen() }
            case 1047, 47:
                if set { enterAltScreen(saveCursor: false) } else { leaveAltScreen() }
            case 2004: bracketedPaste = set
            default: break
            }
        }
    }

    private func enterAltScreen(saveCursor: Bool) {
        guard !useAltScreen else { return }
        if saveCursor { altSavedCursor = (cursorRow, cursorCol) }
        savedMainGrid = grid
        grid = TerminalScreen.blankGrid(cols: cols, rows: rows)
        useAltScreen = true
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
    }

    private func leaveAltScreen() {
        guard useAltScreen else { return }
        useAltScreen = false
        if let saved = savedMainGrid { grid = saved }
        savedMainGrid = nil
        if let (r, c) = altSavedCursor {
            cursorRow = min(r, rows - 1)
            cursorCol = min(c, cols - 1)
        }
        altSavedCursor = nil
        pendingWrap = false
    }

    // MARK: 滚动区域

    private func setScrollRegion(top: Int, bottom: Int) {
        var t = max(1, top) - 1
        var b = min(max(bottom, t + 1), rows)
        if t >= rows { t = 0 }
        if b <= t { b = rows }
        scrollTop = t
        scrollBottom = b
        cursorRow = t
        cursorCol = 0
        pendingWrap = false
    }

    private func scrollRegionUp(_ n: Int) {
        let top = scrollTop
        let bottom = scrollBottom
        let count = min(n, bottom - top)
        guard count > 0 else { return }
        // 全屏滚动时, 滚出顶部的行存入回看缓冲
        if top == 0 && bottom == rows {
            pushScrollback(grid, from: 0, count: count)
        }
        for row in top..<(bottom - count) {
            grid[row] = grid[row + count]
        }
        for row in (bottom - count)..<bottom {
            grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg)
        }
    }

    /// 把网格 [from, from+count) 行复制进回看缓冲
    private func pushScrollback(_ lines: [[TerminalCell]], from: Int, count: Int) {
        for i in from..<min(from + count, lines.count) {
            scrollback.append(lines[i])
            if scrollback.count > TerminalScreen.maxScrollbackLines {
                scrollback.removeFirst(1)
            }
        }
    }

    private func scrollRegionDown(_ n: Int) {
        let top = scrollTop
        let bottom = scrollBottom
        let count = min(n, bottom - top)
        guard count > 0 else { return }
        var row = bottom - 1
        while row >= top + count {
            grid[row] = grid[row - count]
            row -= 1
        }
        while row >= top {
            grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg)
            row -= 1
        }
    }

    private func insertLines(_ n: Int) {
        let count = min(n, scrollBottom - cursorRow)
        guard count > 0 else { return }
        // 全屏顶行插入时, 底部滚出的行存入回看缓冲
        if scrollTop == 0 && scrollBottom == rows && cursorRow == 0 {
            pushScrollback(grid, from: rows - count, count: count)
        }
        scrollRegionDown(from: cursorRow, n: count)
        var row = cursorRow
        while row < cursorRow + count && row < scrollBottom {
            grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg)
            row += 1
        }
    }

    private func deleteLines(_ n: Int) {
        let count = min(n, scrollBottom - cursorRow)
        guard count > 0 else { return }
        scrollRegionUp(from: cursorRow, to: scrollBottom, n: count)
    }

    /// 区域内 [from, to) 下卷 n 行
    private func scrollRegionDown(from: Int, n: Int) {
        let to = scrollBottom
        var row = to - 1
        while row >= from + n {
            grid[row] = grid[row - n]
            row -= 1
        }
        while row >= from {
            grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg)
            row -= 1
        }
    }

    /// 区域内 [from, to) 上卷 n 行
    private func scrollRegionUp(from: Int, to: Int, n: Int) {
        var row = from
        while row < to - n {
            grid[row] = grid[row + n]
            row += 1
        }
        while row < to {
            grid[row] = TerminalScreen.blankRow(cols: cols, bg: bg)
            row += 1
        }
    }

    // MARK: 光标移动

    private func cursorUp(_ n: Int, clampToScreen: Bool) {
        let limit = clampToScreen ? 0 : scrollTop
        cursorRow = max(cursorRow - n, limit)
        pendingWrap = false
    }

    private func cursorDown(_ n: Int, clampToScreen: Bool) {
        let limit = clampToScreen ? rows - 1 : scrollBottom - 1
        cursorRow = min(cursorRow + n, limit)
        pendingWrap = false
    }

    private func lineFeed() {
        if cursorRow == scrollBottom - 1 {
            scrollRegionUp(1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
        pendingWrap = false
    }

    private func tabForward() {
        let next = (cursorCol / 8 + 1) * 8
        cursorCol = min(next, cols - 1)
        pendingWrap = false
    }

    // MARK: 擦除

    private func blankRow() -> [TerminalCell] {
        TerminalScreen.blankRow(cols: cols, bg: bg)
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            for row in (cursorRow + 1)..<rows { grid[row] = blankRow() }
        case 1:
            for row in 0..<cursorRow { grid[row] = blankRow() }
            eraseLine(1)
        case 2, 3:
            for row in 0..<rows { grid[row] = blankRow() }
        default:
            break
        }
    }

    private func eraseLine(_ mode: Int) {
        switch mode {
        case 0:
            for col in cursorCol..<cols { grid[cursorRow][col] = emptyCell() }
        case 1:
            for col in 0...min(cursorCol, cols - 1) { grid[cursorRow][col] = emptyCell() }
        case 2:
            for col in 0..<cols { grid[cursorRow][col] = emptyCell() }
        default:
            break
        }
    }

    private func eraseChars(_ n: Int) {
        for col in cursorCol..<min(cursorCol + n, cols) {
            grid[cursorRow][col] = emptyCell()
        }
    }

    private func insertChars(_ n: Int) {
        let count = min(n, cols - cursorCol)
        guard count > 0 else { return }
        var col = cols - 1
        while col >= cursorCol + count {
            grid[cursorRow][col] = grid[cursorRow][col - count]
            col -= 1
        }
        while col >= cursorCol {
            grid[cursorRow][col] = emptyCell()
            col -= 1
        }
    }

    private func deleteChars(_ n: Int) {
        let count = min(n, cols - cursorCol)
        guard count > 0 else { return }
        var col = cursorCol
        while col < cols - count {
            grid[cursorRow][col] = grid[cursorRow][col + count]
            col += 1
        }
        while col < cols {
            grid[cursorRow][col] = emptyCell()
            col += 1
        }
    }

    // MARK: 可打印字符

    private func emptyCell() -> TerminalCell {
        TerminalCell()
    }

    private func putPrintable(_ ch: Character) {
        guard let first = ch.unicodeScalars.first else { return }
        // 越界保险: 光标超出网格时直接丢弃, 避免数组越界崩溃
        guard cursorRow >= 0, cursorRow < rows, cursorCol >= 0, cursorCol < cols else { return }
        let width = TerminalScreen.scalarWidth(first)

        // 组合字符: 合并到前一格 (形成字素簇)
        if width == 0 {
            if cursorCol > 0 {
                let idx = cursorCol - 1
                var prev = grid[cursorRow][idx]
                let merged = String(prev.character) + String(ch)
                if let mergedChar = merged.first {
                    prev.character = mergedChar
                    grid[cursorRow][idx] = prev
                }
            }
            return
        }

        if pendingWrap {
            cursorCol = 0
            pendingWrap = false
            lineFeed()
        }

        if insertMode {
            var col = cols - 1
            while col >= cursorCol {
                let src = col - width
                grid[cursorRow][col] = src >= cursorCol ? grid[cursorRow][src] : emptyCell()
                col -= 1
            }
        }

        // 覆盖旧宽字符时清理其占位格
        let old = grid[cursorRow][cursorCol]
        if old.isWideContinuation, cursorCol > 0 {
            grid[cursorRow][cursorCol - 1] = emptyCell()
        } else if old.isWideStart, cursorCol + 1 < cols {
            grid[cursorRow][cursorCol + 1] = emptyCell()
        }

        var cell = emptyCell()
        cell.character = ch
        cell.fg = fg
        cell.bg = bg
        cell.flags = currentFlags
        if width == 2 { cell.isWideStart = true }
        grid[cursorRow][cursorCol] = cell

        if width == 2 && cursorCol + 1 < cols {
            var cont = emptyCell()
            cont.isWideContinuation = true
            cont.fg = fg
            cont.bg = bg
            grid[cursorRow][cursorCol + 1] = cont
        }

        cursorCol += width
        if cursorCol >= cols {
            cursorCol = cols - 1
            if autoWrap { pendingWrap = true }
        }
    }

    // MARK: 字符宽度

    static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        // 组合字符 (Mn/Mc/Me 类)
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return 0
        default:
            break
        }
        switch v {
        case 0x0300...0x036F, 0x200B...0x200F, 0x20D0...0x20F0, 0xFE00...0xFE0F,
             0x1AB0...0x1AFF, 0x1DC0...0x1DFF:
            return 0
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF,
             0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6,
             0x1F300...0x1F64F, 0x1F900...0x1F9FF, 0x20000...0x2FFFD, 0x30000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    // MARK: OSC

    private func processOSC(_ b: UInt8) {
        if b == 0x07 { // BEL 结束
            finishOSC()
            return
        }
        if b == 0x1B {
            state = .oscEscape
            return
        }
        if oscBuffer.count < 4096 { oscBuffer.append(b) }
    }

    private func processOSCEscape(_ b: UInt8) {
        if b == 0x5C { // \ (ST 结束)
            finishOSC()
        } else {
            // 非 ST: 结束并按 ground 重新处理
            state = .ground
            process(b)
        }
    }

    private func finishOSC() {
        state = .ground
        guard !oscBuffer.isEmpty else { return }
        let text = String(decoding: oscBuffer, as: UTF8.self)
        oscBuffer = []
        guard let sep = text.firstIndex(of: ";") else { return }
        let code = String(text[text.startIndex..<sep])
        let payload = String(text[text.index(after: sep)...])
        switch code {
        case "0", "2":
            title = payload.isEmpty ? nil : payload
            onTitleChange?(title)
        default:
            break
        }
    }

    // MARK: DCS

    private func processDCS(_ b: UInt8) {
        if b == 0x1B {
            state = .oscEscape // 等待 ST (\)
            return
        }
        if oscBuffer.count < 4096 { oscBuffer.append(b) }
    }

    // MARK: 静态工具

    private static func blankRow(cols: Int, bg: TerminalColor = .default) -> [TerminalCell] {
        (0..<cols).map { _ in TerminalCell(bg: bg) }
    }

    private static func blankGrid(cols: Int, rows: Int) -> [[TerminalCell]] {
        (0..<rows).map { _ in blankRow(cols: cols) }
    }
}

private func rtrim(_ s: String) -> String {
    var end = s.endIndex
    while end > s.startIndex {
        let prev = s.index(before: end)
        if s[prev] == " " {
            end = prev
        } else {
            break
        }
    }
    return String(s[s.startIndex..<end])
}
