import SwiftUI
import WidgetKit

private struct LauncherEntry: TimelineEntry {
    let date: Date
}

private struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry {
        LauncherEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (LauncherEntry) -> Void) {
        completion(LauncherEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: [LauncherEntry(date: .now)], policy: .never))
    }
}

private struct LauncherView: View {
    var body: some View {
        Image(systemName: "location.fill")
            .font(.title2)
            .widgetAccentable()
            .containerBackground(.clear, for: .widget)
            .accessibilityLabel("Open Trace")
    }
}

struct TraceLauncherWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TraceLauncher", provider: LauncherProvider()) { _ in
            LauncherView()
        }
        .configurationDisplayName("Trace")
        .supportedFamilies([.accessoryCircular])
    }
}

#Preview(as: .accessoryCircular) {
    TraceLauncherWidget()
} timeline: {
    LauncherEntry(date: .now)
}
