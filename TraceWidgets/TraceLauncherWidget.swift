import SwiftUI
import WidgetKit

private struct LauncherEntry: TimelineEntry {
    let date: Date
    let isSnoozed: Bool
}

private struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry {
        LauncherEntry(date: .now, isSnoozed: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (LauncherEntry) -> Void) {
        completion(entries()[0])
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: entries(), policy: .never))
    }

    /// Schedules the end of a snooze now, so the icon changes back even if Trace isn't running.
    private func entries() -> [LauncherEntry] {
        let now = Date()
        guard let snoozedUntil = SnoozeStore.snoozedUntil, snoozedUntil > now else {
            return [LauncherEntry(date: now, isSnoozed: false)]
        }
        return [LauncherEntry(date: now, isSnoozed: true), LauncherEntry(date: snoozedUntil, isSnoozed: false)]
    }
}

private struct LauncherView: View {
    let entry: LauncherEntry

    var body: some View {
        Image(systemName: entry.isSnoozed ? "zzz" : "location.fill")
            .font(.title2)
            .widgetAccentable()
            .containerBackground(.clear, for: .widget)
            .accessibilityLabel(entry.isSnoozed ? "Open Trace, alerts snoozed" : "Open Trace")
    }
}

struct TraceLauncherWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SnoozeStore.launcherWidgetKind, provider: LauncherProvider()) { entry in
            LauncherView(entry: entry)
        }
        .configurationDisplayName("Trace")
        .supportedFamilies([.accessoryCircular])
    }
}

#Preview(as: .accessoryCircular) {
    TraceLauncherWidget()
} timeline: {
    LauncherEntry(date: .now, isSnoozed: false)
    LauncherEntry(date: .now, isSnoozed: true)
}
