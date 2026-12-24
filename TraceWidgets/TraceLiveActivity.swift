import ActivityKit
import SwiftUI
import WidgetKit

private typealias ActivityContext = ActivityViewContext<TraceActivityAttributes>

struct TraceLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TraceActivityAttributes.self) { context in
            StatusRow(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    StatusRow(context: context)
                }
            } compactLeading: {
                StatusIcon(context: context).activityText(size: 13)
            } compactTrailing: {
                Group {
                    switch context.status {
                    case .heartbeatLost:
                        timeSince(context.state.lastHeartbeat).foregroundStyle(context.statusColor)
                    case .snoozed(let until):
                        timeUntil(until).foregroundStyle(context.statusColor)
                    case .live:
                        if let health = context.state.health {
                            HealthMetrics(health: health, spacing: 6)
                        } else {
                            Text(clockTime(context.state.lastFix, "HH:mm:ss")).foregroundStyle(context.statusColor)
                        }
                    }
                }
                .activityText(size: 13)
            } minimal: {
                StatusIcon(context: context).activityText(size: 13)
            }
        }
    }
}

private enum Status {
    case live
    case snoozed(until: Date)
    case heartbeatLost
}

private extension ActivityContext {
    var status: Status {
        guard let snoozedUntil = state.snoozedUntil else { return isStale ? .heartbeatLost : .live }
        if state.isTracking { return isStale ? .snoozed(until: snoozedUntil) : .live }
        return isStale ? .heartbeatLost : .snoozed(until: snoozedUntil)
    }

    var statusColor: Color {
        switch status {
        case .live: state.isTracking ? .green : .red
        case .snoozed: .white
        case .heartbeatLost: .red
        }
    }

    var statusIcon: String {
        switch status {
        case .live: state.isTracking ? "location.fill" : "location.slash.fill"
        case .snoozed: "zzz"
        case .heartbeatLost: "heart.slash.fill"
        }
    }
}

private struct StatusRow: View {
    let context: ActivityContext

    var body: some View {
        HStack(spacing: 0) {
            switch context.status {
            case .live:
                leading(Text(clockTime(context.state.lastFix, "HH:mm:ss"))).fixedSize()
                Spacer(minLength: 10)
                healthMetrics(spacing: 10)
            case .snoozed(let until):
                leading(clockAndDuration(until, timeUntil(until)))
                    .activityText(size: 13)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                healthMetrics(spacing: 6).activityText(size: 13)
            case .heartbeatLost:
                leading(Text("No heartbeat")).fixedSize()
                Spacer(minLength: 10)
                clockAndDuration(context.state.lastHeartbeat, timeSince(context.state.lastHeartbeat))
                    .multilineTextAlignment(.trailing)
            }
        }
        .foregroundStyle(context.statusColor)
        .activityText(size: 16)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .activityBackgroundTint(.clear)
    }

    private func leading(_ label: Text) -> some View {
        HStack(spacing: 6) {
            StatusIcon(context: context)
            label
        }
    }

    @ViewBuilder private func healthMetrics(spacing: CGFloat) -> some View {
        if let health = context.state.health {
            HealthMetrics(health: health, spacing: spacing)
        }
    }

    private func clockAndDuration(_ date: Date, _ duration: Text) -> Text {
        Text("\(clockTime(date, "HH:mm")) · \(duration)")
    }
}

private struct StatusIcon: View {
    let context: ActivityContext

    var body: some View {
        Icon(name: context.statusIcon).foregroundStyle(context.statusColor)
    }
}

private struct HealthMetrics: View {
    private static let teal = Color(red: 0.2, green: 0.78, blue: 0.82)
    let health: TraceActivityAttributes.Health
    let spacing: CGFloat

    var body: some View {
        HStack(spacing: spacing) {
            metric("figure.walk", shortCount(health.steps))
            metric("flame.fill", "\(health.kcal)")
            metric("figure.run", String(format: "%.1f", health.km))
            metric("figure.stairs", "\(health.flights)")
        }
        .foregroundStyle(Self.teal)
        .fixedSize()
    }

    private func metric(_ icon: String, _ value: String) -> some View {
        HStack(spacing: 2) {
            Icon(name: icon)
            Text(value)
        }
    }
}

private struct Icon: View {
    let name: String

    var body: some View {
        Image(systemName: name).frame(width: 17, height: 17)
    }
}

private extension View {
    func activityText(size: CGFloat) -> some View {
        font(.system(size: size, design: .monospaced))
            .kerning(-0.5)
            .lineLimit(1)
            .contentTransition(.numericText())
    }
}

/// Elapsed time as "1h 4m". The system keeps it counting while the app isn't running.
private func timeSince(_ date: Date) -> Text {
    Text(
        .durationOffset(to: date),
        format: Duration.UnitsFormatStyle(
            allowedUnits: [.hours, .minutes], width: .narrow, fractionalPart: .hide(rounded: .down)
        )
    )
}

/// Time left as "1h 4m", also counted by the system. Stops at "0m".
private func timeUntil(_ date: Date) -> Text {
    Text(.dateRange(endingAt: date), format: Date.ComponentsFormatStyle(style: .narrow, fields: [.hour, .minute]))
}

private func clockTime(_ date: Date, _ format: String) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = format
    return formatter.string(from: date)
}

/// 950, 8.2k, 21k: short enough that the row doesn't truncate.
private func shortCount(_ count: Int) -> String {
    switch count {
    case 10_000...: "\(count / 1000)k"
    case 1_000...: String(format: "%.1fk", Double(count) / 1000)
    default: "\(count)"
    }
}

#Preview("Lock Screen", as: .content, using: TraceActivityAttributes()) {
    TraceLiveActivity()
} contentStates: {
    TraceActivityAttributes.ContentState(
        lastHeartbeat: .now,
        lastFix: .now,
        isTracking: true,
        health: .init(steps: 21_100, kcal: 312, km: 5.4, flights: 8)
    )
    TraceActivityAttributes.ContentState(
        lastHeartbeat: .now,
        lastFix: .now,
        isTracking: false,
        snoozedUntil: .now.addingTimeInterval(7450),
        health: .init(steps: 21_100, kcal: 312, km: 5.4, flights: 8)
    )
}
