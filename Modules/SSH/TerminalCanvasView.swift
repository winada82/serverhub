import SwiftUI
import UIKit

// MARK: - 终端字符度量

struct TerminalMetrics {
    let font: UIFont
    let boldFont: UIFont
    let cellWidth: CGFloat
    let cellHeight: CGFloat

    init(fontSize: CGFloat) {
        font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        boldFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let width = ("W" as NSString).size(withAttributes: attrs).width
        cellWidth = max(1, width)
        cellHeight = max(1, font.lineHeight)
    }
}

// MARK: - 终端 Canvas 渲染视图

/// 用 Canvas 绘制 TerminalScreen 的字符网格, 支持 256 色/真彩/粗体/下划线/反显/闪烁光标。
struct TerminalCanvasView: View {
    @ObservedObject var session: TerminalSession
    let fontSize: CGFloat

    @State private var metrics = TerminalMetrics(fontSize: 12.5)

    private let backgroundColor = UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1)
    private let defaultFG = UIColor(white: 0.92, alpha: 1)
    private let defaultBG = UIColor(red: 0.055, green: 0.062, blue: 0.075, alpha: 1)

    var body: some View {
        // 读取 renderVersion 触发重绘
        let _ = session.renderVersion

        return GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 0.5, paused: !session.isRunning)) { timeline in
                Canvas(rendersAsynchronously: true) { context, size in
                    let blinkOn = Int(timeline.date.timeIntervalSince1970 / 0.5) % 2 == 0
                    render(context: &context, size: size, blinkOn: blinkOn)
                }
                .onChange(of: geo.size) { newSize in
                    handleResize(newSize)
                }
                .onChange(of: fontSize) { _ in
                    metrics = TerminalMetrics(fontSize: fontSize)
                    handleResize(geo.size)
                }
                .onAppear {
                    handleResize(geo.size)
                }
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

        for row in 0..<visibleRows {
            let y = CGFloat(row) * m.cellHeight
            var col = 0
            while col < cols {
                let cell = screen.cell(row: row, col: col)
                if cell.isWideContinuation {
                    col += 1
                    continue
                }

                // 合并同样式的连续单元格为一个文本 run
                var runText = String(cell.character)
                var runEnd = col + 1
                var runCol = col + 1
                while runCol < cols {
                    let next = screen.cell(row: row, col: runCol)
                    if next.isWideContinuation {
                        runText.append(" ")
                        runEnd += 1
                        runCol += 1
                        continue
                    }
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
                let cellRect = CGRect(x: x, y: y, width: runWidth, height: m.cellHeight)

                var fgColor = TerminalPalette.uiColor(for: cell.fg, fallback: defaultFG)
                var bgColor = TerminalPalette.uiColor(for: cell.bg, fallback: defaultBG)
                if cell.flags.contains(.inverse) {
                    swap(&fgColor, &bgColor)
                }

                // 背景 (非默认色才画)
                if cell.bg != .default || cell.flags.contains(.inverse) {
                    context.fill(Path(cellRect), with: .color(Color(bgColor)))
                }

                // 文字
                if !cell.flags.contains(.hidden) {
                    let font = cell.flags.contains(.bold) ? m.boldFont : m.font
                    let opacity: Double = cell.flags.contains(.faint) ? 0.55 : 1.0
                    let text = Text(runText)
                        .font(Font(font))
                        .foregroundColor(Color(fgColor).opacity(opacity))
                    context.draw(text, at: CGPoint(x: x, y: y), anchor: .topLeading)
                }

                // 下划线
                if cell.flags.contains(.underline) {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: y + m.cellHeight - 1))
                    path.addLine(to: CGPoint(x: x + runWidth, y: y + m.cellHeight - 1))
                    context.stroke(path, with: .color(Color(fgColor)), lineWidth: 1)
                }

                col = runEnd
            }
        }

        // 光标
        if screen.cursorVisible && blinkOn && session.isRunning {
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
                    context.fill(Path(cursorRect), with: .color(Color(cursorColor).withAlphaComponent(0.85)))
                }
            }
        }
    }
}