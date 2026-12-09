import SwiftUI

struct DayStatsSheet: View {
    let days: [DailyStats]
    @Binding var selectedID: String?

    private var scrollPosition: Binding<String?> {
        Binding(
            get: { selectedID },
            set: { if let id = $0 { selectedID = id } }
        )
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(days) { day in
                    ScrollView {
                        DayStatsPage(day: day)
                            .padding(.horizontal, 20)
                            .padding(.top, 28)
                            .padding(.bottom, 24)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .containerRelativeFrame(.horizontal)
                    .id(day.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: scrollPosition)
        .sensoryFeedback(.selection, trigger: selectedID) { old, new in
            old != nil && new != nil
        }
        .scrollIndicators(.hidden)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .environment(\.colorScheme, .dark)
    }
}

private struct DayStatsPage: View {
    let day: DailyStats

    private var activities: [(type: String, breakdown: MotionStats.MotionTypeBreakdown)] {
        MotionTypeDisplay.activeBreakdowns(day.motionType)
    }

    private var metrics: [(title: String, value: String)] {
        var metrics: [(title: String, value: String)] = [
            ("Max speed", "\(StatsTableColumn.maxSpeed.cellText(for: day)) km/h"),
            ("Avg speed", "\(StatsTableColumn.avgSpeed.cellText(for: day)) km/h"),
            ("Ascended", "\(StatsFormatting.meters(day.altitudeAscendedM)) m"),
            ("Descended", "\(StatsFormatting.meters(day.altitudeDescendedM)) m"),
        ]
        if day.steps != nil {
            metrics.append(("Steps", StatsTableColumn.steps.cellText(for: day)))
        }
        if day.kcals != nil {
            metrics.append(("Kcal", StatsTableColumn.kcal.cellText(for: day)))
        }
        if day.flightsClimbed != nil {
            metrics.append(("Flights", StatsTableColumn.flights.cellText(for: day)))
        }
        return metrics
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(StatsFormatting.longDate(day.date))
                .font(.title3.weight(.semibold))

            hero

            if !activities.isEmpty {
                activityBar
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(metrics, id: \.title) { metric in
                    metricTile(title: metric.title, value: metric.value)
                }
            }

            if !activities.isEmpty {
                VStack(spacing: 10) {
                    ForEach(activities, id: \.type) { activity in
                        activityRow(type: activity.type, breakdown: activity.breakdown)
                    }
                }
            }
        }
        .foregroundStyle(TraceStyle.primaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hero: some View {
        HStack(alignment: .lastTextBaseline) {
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(StatsFormatting.kilometers(day.totalKm))
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("km")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(TraceStyle.secondaryText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(StatsFormatting.durationHM(day.timeSpentSeconds))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text("Active")
                    .font(.caption)
                    .foregroundStyle(TraceStyle.secondaryText)
            }
        }
    }

    private var activityBar: some View {
        let totalSeconds = activities.reduce(0) { $0 + $1.breakdown.timeSeconds }

        return GeometryReader { geometry in
            let spacing: CGFloat = 3
            let minSegmentWidth: CGFloat = 4
            let count = CGFloat(activities.count)
            let proportional = geometry.size.width - spacing * (count - 1) - minSegmentWidth * count
            HStack(spacing: spacing) {
                ForEach(activities, id: \.type) { activity in
                    let share = totalSeconds > 0 ? activity.breakdown.timeSeconds / totalSeconds : 1 / count
                    Capsule()
                        .fill(MotionTypeDisplay.color(for: activity.type))
                        .frame(width: minSegmentWidth + max(0, proportional) * share)
                }
            }
        }
        .frame(height: 10)
    }

    private func metricTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(TraceStyle.secondaryText)
            Text(value)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(TraceStyle.raisedCard, in: RoundedRectangle(cornerRadius: TraceStyle.controlRadius, style: .continuous))
    }

    private func activityRow(type: String, breakdown: MotionStats.MotionTypeBreakdown) -> some View {
        let color = MotionTypeDisplay.color(for: type)

        return HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
            Text(MotionTypeDisplay.label(for: type))
                .font(.callout)
            Spacer()
            Text("\(StatsFormatting.kilometers(breakdown.distanceKm)) km")
                .font(.callout.monospacedDigit())
            Text(StatsFormatting.durationHM(breakdown.timeSeconds))
                .font(.callout.monospacedDigit())
                .foregroundStyle(TraceStyle.secondaryText)
                .frame(minWidth: 64, alignment: .trailing)
        }
    }
}
