import SwiftUI
import UIKit

// MARK: - 终端字符度量

struct TerminalMetrics {
    let font: UIFont
    let boldFont: UIFont
    /// 宽字符 (CJK/emoji) 字体: 字号经过缩放, 使字身恰好占满两格
    let wideFont: UIFont
    let wideBoldFont: UIFont
    let cellWidth: CGFloat
    let cellHeight: CGFloat

    init(fontSize: CGFloat) {
        font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        boldFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let width = ("W" as NSString).size(withAttributes: attrs).width
        cellWidth = max(1, width)
        cellHeight = max(1, font.lineHeight)

        // CJK 不在 SF Mono 字形库内, 会回退到全角字体 (advance ≈ 1em),
        // 通常不等于等宽格宽的 2 倍, 导致中文与光标错位。
        // 实测一个汉字的步进宽度, 反推字号让宽字符恰好占满 2*cellWidth。
        let cjkWidth = ("字" as NSString).size(withAttributes: attrs).width
        let wideSize = min(max(fontSize * (2 * cellWidth) / max(1, cjkWidth), fontSize * 0.5), fontSize * 3)
        wideFont = UIFont.monospacedSystemFont(ofSize: wideSize, weight: .regular)
        wideBoldFont = UIFont.monospacedSystemFont(ofSize: wideSize, weight: .bold)
    }
}

// MARK: - 行内补全提示 (ghost text)

/// 终端行内暗色提示: 展示最佳候选相对当前输入行的剩余部分
struct TerminalGhost: Equatable {
    let text: String
    let row: Int
    let col: Int
}

// MARK: - 终端 Canvas 渲染视图

/// 用 Canvas 绘制 TerminalScreen 的字符网格, 支持 256 色/真彩/粗体/下划线/反显/闪烁光标。
struct TerminalCanvasView: View {
    @ObservedObject var session: TerminalSession
    let fontSize: CGFloat
    /// 行内补全提示 (幽灵文本)
    var ghost: TerminalGhost?

    @State private var metrics = TerminalMetrics(fontSize: 12.5)
    /// 拖拽回看状态
    @State private var dragActive = false
    @State private var dragBaseOffset = 0

    private let backgroundColor = UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1)
    private let defaultFG = UIColor(white: 0.92, alpha: 1)
    private let defaultBG = UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1)

    var body: some View {
        // 读取 renderVersion 触发重绘
        let _ = session.renderVersion

        return GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 0.5, paused: !session.isRunning)) { timeline in
                Canvas(rendersAsynchronously: false) { context, size in
                    let blinkOn = Int(timeline.date.timeIntervalSince1970 / 0.5) % 2 == 0
                    render(context: &context, size: size, blinkOn: blinkOn)
                }
                .onChange(of: geo.size) { _, newSize in
                    handleResize(newSize)
                }
                .onChange(of: fontSize) { _, _ in
                    metrics = TerminalMetrics(fontSize: fontSize)
                    handleResize(geo.size)
                }
                .onAppear {
                    handleResize(geo.size)
                }
                .gesture(
                    // 上下拖拽 = 回看历史输出
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            if !dragActive {
                                dragActive = true
                                dragBaseOffset = session.screen.scrollOffset
                            }
                            let lines = Int(value.translation.height / metrics.cellHeight)
                            let newOffset = min(max(dragBaseOffset + lines, 0), session.screen.scrollbackCount)
                            if newOffset != session.screen.scrollOffset {
                                session.setScrollOffset(newOffset)
                            }
                        }
                        .onEnded { _ in
                            dragActive = false
                        }
                )
            }
        }
        .background(Color(UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1)))
    }

    // MARK: 尺寸

    private func handleResize(_ size: CGSize) {
        guard size.width > 20, size.height > 20 else { return }
        let cols = max(2, Int((size.width + 0.5) / metrics.cellWidth))
        let rows = max(2, Int((size.height + 0.5) / metrics.cellHeight))
        if cols != session.screen.cols || rows != session.screen.rows {
            session.resize(cols: cols, rows: rows)
        }
    }

    // MARK: 绘制

    private func render(context: inout GraphicsContext, size: CGSize, blinkOn: Bool) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1))))

        let screen = session.screen
        let m = metrics
        let cols = screen.cols
        let rows = screen.rows
        let visibleRows = min(rows, Int(size.height / m.cellHeight) + 1)
        let offset = min(screen.scrollOffset, screen.scrollbackCount)
        let sbCount = screen.scrollbackCount

        // 按回看偏移取 (row, col) 单元格
        func cellAt(row: Int, col: Int) -> TerminalCell {
            if offset == 0 { return screen.cell(row: row, col: col) }
            let vr = sbCount - offset + row
            if vr < sbCount { return screen.scrollbackCell(row: vr, col: col) }
            return screen.cell(row: vr - sbCount, col: col)
        }

        for row in 0..<visibleRows {
            let y = CGFloat(row) * m.cellHeight
            var col = 0
            while col < cols {
                let cell = cellAt(row: row, col: col)
                if cell.isWideContinuation {
                    col += 1
                    continue
                }

                var fgColor = TerminalPalette.uiColor(for: TerminalPalette.resolvedFG(cell), fallback: defaultFG)
                var bgColor = TerminalPalette.uiColor(for: cell.bg, fallback: defaultBG)
                if cell.flags.contains(.inverse) {
                    swap(&fgColor, &bgColor)
                }
                let hasBG = cell.bg != .default || cell.flags.contains(.inverse)
                let opacity: Double = cell.flags.contains(.faint) ? 0.55 : 1.0

                if cell.isWideStart {
                    // 宽字符 (CJK/emoji): 单独绘制, 用加宽字体占满两格并垂直居中,
                    // 避免与窄字符混排时按字体度量漂移导致光标错位
                    let x = CGFloat(col) * m.cellWidth
                    let w = 2 * m.cellWidth
                    if hasBG {
                        context.fill(Path(CGRect(x: x, y: y, width: w, height: m.cellHeight)), with: .color(Color(bgColor)))
                    }
                    if !cell.flags.contains(.hidden), cell.character != " " {
                        let wfont = cell.flags.contains(.bold) ? m.wideBoldFont : m.wideFont
                        let text = Text(String(cell.character))
                            .font(Font(wfont))
                            .foregroundColor(Color(fgColor).opacity(opacity))
                        // 与窄字符基线对齐: 宽字体更大, 按 ascender 差值上移
                        let wideTopY = y + m.font.ascender - m.wideFont.ascender
                        context.draw(text, at: CGPoint(x: x + m.cellWidth, y: wideTopY), anchor: UnitPoint(x: 0.5, y: 0))
                    }
                    if cell.flags.contains(.underline) {
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: y + m.cellHeight - 1))
                        path.addLine(to: CGPoint(x: x + w, y: y + m.cellHeight - 1))
                        context.stroke(path, with: .color(Color(fgColor)), lineWidth: 1)
                    }
                    col += 2
                    continue
                }

                // 窄字符: 合并连续同样式的窄字符为一个 run (每个恰好一格, 不漂移)
                var runText = String(cell.character)
                var runEnd = col + 1
                var runCol = col + 1
                while runCol < cols {
                    let next = cellAt(row: row, col: runCol)
                    if next.isWideContinuation {
                        runEnd += 1
                        runCol += 1
                        continue
                    }
                    if next.isWideStart { break }
                    if next.fg == cell.fg && next.bg == cell.bg && next.flags == cell.flags {
                        runText.append(next.character)
                        runEnd += 1
                        runCol += 1
                    } else {
                        break
                    }
                }

                let x = CGFloat(col) * m.cellWidth
                let runWidth = CGFloat(runEnd - col) * m.cellWidth
                if hasBG {
                    context.fill(Path(CGRect(x: x, y: y, width: runWidth, height: m.cellHeight)), with: .color(Color(bgColor)))
                }
                if !cell.flags.contains(.hidden) {
                    let font = cell.flags.contains(.bold) ? m.boldFont : m.font
                    let text = Text(runText)
                        .font(Font(font))
                        .foregroundColor(Color(fgColor).opacity(opacity))
                    context.draw(text, at: CGPoint(x: x, y: y), anchor: .topLeading)
                }
                if cell.flags.contains(.underline) {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: y + m.cellHeight - 1))
                    path.addLine(to: CGPoint(x: x + runWidth, y: y + m.cellHeight - 1))
                    context.stroke(path, with: .color(Color(fgColor)), lineWidth: 1)
                }

                col = runCol
            }
        }

        // 行内补全提示: 暗色显示候选的剩余部分 (画在光标右侧, 不遮挡光标)
        if offset == 0, let ghost, !ghost.text.isEmpty {
            let gx = CGFloat(ghost.col + 1) * m.cellWidth
            let gy = CGFloat(ghost.row) * m.cellHeight
            let maxWidth = size.width - gx
            if maxWidth > m.cellWidth {
                let text = Text(ghost.text)
                    .font(Font(m.font))
                    .foregroundStyle(Color(white: 0.95, opacity: 0.38))
                context.draw(text, at: CGPoint(x: gx, y: gy), anchor: .topLeading)
            }
        }

        // 光标 (仅最新屏幕时显示)
        if offset == 0, screen.cursorVisible, blinkOn, session.isRunning {
            let cx = CGFloat(screen.cursorCol) * m.cellWidth
            let cy = CGFloat(screen.cursorRow) * m.cellHeight
            let cursorColor = UIColor(white: 0.85, alpha: 1)
            let cursorRect = CGRect(x: cx, y: cy, width: m.cellWidth, height: m.cellHeight)

            switch screen.cursorStyle {
            case 1: // 下划线
                context.fill(
                    Path(CGRect(x: cx, y: cy + m.cellHeight - 2, width: m.cellWidth, height: 2)),
                    with: .color(Color(cursorColor))
                )
            case 2: // 竖线
                context.fill(
                    Path(CGRect(x: cx, y: cy, width: 2, height: m.cellHeight)),
                    with: .color(Color(cursorColor))
                )
            default: // 块状
                let cell = screen.cell(row: screen.cursorRow, col: screen.cursorCol)
                if cell.character != " " {
                    context.fill(Path(cursorRect), with: .color(Color(cursorColor)))
                    let text = Text(String(cell.character))
                        .font(Font(m.font))
                        .foregroundColor(Color(defaultBG))
                    context.draw(text, at: CGPoint(x: cx, y: cy), anchor: .topLeading)
                } else {
                    context.fill(Path(cursorRect), with: .color(Color(cursorColor).opacity(0.85)))
                }
            }
        }
    }
}