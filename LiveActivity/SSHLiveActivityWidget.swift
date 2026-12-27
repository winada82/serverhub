import SwiftUI
import WidgetKit
import ActivityKit

/// SSH 会话的灵动岛 / 锁屏实时活动
struct SSHLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SSHActivityAttributes.self) { context in
            // 锁屏 / 通知横幅
            HStack(spacing: 12) {
                Image(systemName: "terminal.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.title.isEmpty ? context.attributes.host : context.attributes.title)
                        .font(.headline)
                    Text("\(context.attributes.user)@\(context.attributes.host)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(context.state.status)
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                Spacer()
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                    .font(.system(.caption, design: .monospaced).bold())
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .activityBackgroundTint(Color(red: 0.08, green: 0.09, blue: 0.11))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                // 展开态
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(context.attributes.host).font(.caption.bold()).lineLimit(1)
                    } icon: {
                        Image(systemName: "terminal.fill").foregroundStyle(.green)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.system(.caption, design: .monospaced).bold())
                        .foregroundStyle(.green)
                        .multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 8) {
                        Text(context.state.status)
                            .font(.caption2)
                            .foregroundStyle(.green)
                        if !context.state.detail.isEmpty {
                            Text(context.state.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(context.attributes.user)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(.green)
            } compactTrailing: {
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                    .font(.system(.caption2, design: .monospaced).bold())
                    .foregroundStyle(.green)
                    .frame(width: 42)
            } minimal: {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(.green)
            }
            .keylineTint(.green)
        }
    }
}
