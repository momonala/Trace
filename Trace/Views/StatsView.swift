import Charts
import SwiftUI

struct StatsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var apiManager = ServerAPIManager.shared
    @State private var lookbackDays = 7
    @State private var selectedTrace = StatTrace.defaultTrace
    @State private var load = StatsLoad.loading
    @State private var pinchDays: Int?
    @State private var selectedRowID: String?
    @State private var wasInBackground = false
    @State private var sortColumn: StatsTableColumn?
    @State private var sortAscending = false

    private var dailyStats: [DailyStats] {
        guard case .loaded(_, let rows) = load else { return [] }
        return rows
    }

    private var isLoading: Bool {
        guard case .loading = load else { return false }
        return true
    }

    private var loadedDays: Int? {
        guard case .loaded(let days, _) = load else { return nil }
        return days
    }

    private var isFetchingNewRange: Bool {
        guard case .loaded(let days, _) = load else { return false }
        return days != lookbackDays
    }

    private var displayDays: Int {
        pinchDays ?? lookbackDays
    }

    private var visibleStats: [DailyStats] {
        Array(dailyStats.suffix(displayDays))
    }

    private var displayedStats: [DailyStats] {
        guard let sortColumn else {
            return Array(visibleStats.reversed())
        }
        return visibleStats.sorted { lhs, rhs in
            let ordered = sortColumn.sortKey(from: lhs) < sortColumn.sortKey(from: rhs)
            return sortAscending ? ordered : !ordered
        }
    }

    private var cumulativeTotals: DailyStatsCumulative {
        DailyStatsCumulative.from(rows: visibleStats)
    }

    private var traceScrollPosition: Binding<StatTrace?> {
        Binding(
            get: { selectedTrace },
            set: { if let trace = $0 { selectedTrace = trace } }
        )
    }

    private var isDaySheetPresented: Binding<Bool> {
        Binding(
            get: { selectedRowID != nil },
            set: { if !$0 { selectedRowID = nil } }
        )
    }

    private func chartPoints(for trace: StatTrace) -> [StatsChartPoint] {
        visibleStats.compactMap { row in
            guard let value = trace.value(from: row) else { return nil }
            guard let day = StatsFormatting.parseDate(row.date) else { return nil }
            return StatsChartPoint(date: row.date, day: day, value: value)
        }
    }

    private func chartXAxisLabels(for points: [StatsChartPoint]) -> [Date] {
        guard points.count > 1 else {
            return points.map(\.day)
        }

        let desiredCount = points.count <= 8 ? points.count : 6
        guard points.count > desiredCount else {
            return points.map(\.day)
        }

        let lastIndex = points.count - 1
        let step = Double(lastIndex) / Double(desiredCount - 1)
        var labels: [Date] = []
        var previousIndex = -1

        for tick in 0..<desiredCount {
            let index = min(lastIndex, Int((Double(tick) * step).rounded()))
            guard index != previousIndex else { continue }
            labels.append(points[index].day)
            previousIndex = index
        }

        if labels.last != points[lastIndex].day {
            labels.append(points[lastIndex].day)
        }

        return labels
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    chartSection
                    tableSection
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(TraceStyle.background.ignoresSafeArea())
            .foregroundStyle(TraceStyle.primaryText)
            .navigationTitle("Stats")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { traceMenu }
            }
            .refreshable {
                await loadStats()
            }
            .sheet(isPresented: isDaySheetPresented) {
                DayStatsSheet(days: visibleStats, selectedID: $selectedRowID)
            }
            .task(id: lookbackDays) {
                await loadStats()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    wasInBackground = true
                }
                guard phase == .active, wasInBackground else { return }
                wasInBackground = false
                Task { await loadStats() }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var traceMenu: some View {
        Menu {
            Picker("Metric", selection: $selectedTrace) {
                ForEach(StatTrace.allTraces) { trace in
                    Text(trace.label).tag(trace)
                }
            }
        } label: {
            Label(selectedTrace.compactLabel, systemImage: "chart.xyaxis.line")
                .labelStyle(.titleAndIcon)
        }
    }

    private var chartSection: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(StatTrace.allTraces) { trace in
                    chartPage(for: trace)
                        .padding(12)
                        .containerRelativeFrame(.horizontal)
                        .id(trace)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: traceScrollPosition)
        .scrollIndicators(.hidden)
        .simultaneousGesture(lookbackPinch)
        .sensoryFeedback(.selection, trigger: selectedTrace)
        .sensoryFeedback(.selection, trigger: pinchDays) { old, new in
            old != nil && new != nil
        }
        .statsCard(padding: 0)
    }

    private static let lookbackStops = [1, 7, 14, 30, 90, 180, 365]

    private var lookbackPinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let stops = Self.lookbackStops
                let start = stops.firstIndex(of: lookbackDays)!
                let magnificationPerStop = 1.4
                let steps = Int((log(1 / value.magnification) / log(magnificationPerStop)).rounded())
                pinchDays = stops[min(max(start + steps, 0), stops.count - 1)]
            }
            .onEnded { _ in
                if let pinchDays {
                    lookbackDays = pinchDays
                }
                pinchDays = nil
            }
    }

    private func chartPage(for trace: StatTrace) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                sectionHeader(
                    trace.label,
                    subtitle: "Last \(displayDays) days"
                )
                Spacer()
                if isFetchingNewRange {
                    ProgressView()
                        .controlSize(.small)
                        .tint(TraceStyle.secondaryText)
                }
            }
            chartBody(for: trace)
        }
    }

    @ViewBuilder
    private func chartBody(for trace: StatTrace) -> some View {
        let points = chartPoints(for: trace)

        if isLoading {
            HStack {
                Spacer()
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: TraceStyle.primaryText))
                Spacer()
            }
            .frame(height: 188)
        } else if case .failed(let message) = load {
            chartMessage(message, color: TraceStyle.accent)
        } else if points.isEmpty {
            chartMessage("No data for this range.", color: TraceStyle.secondaryText)
        } else {
            Chart(points) { point in
                if trace.usesLineMark {
                    LineMark(
                        x: .value("Date", point.day, unit: .day),
                        y: .value(trace.label, point.value)
                    )
                    .foregroundStyle(TraceStyle.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    PointMark(
                        x: .value("Date", point.day, unit: .day),
                        y: .value(trace.label, point.value)
                    )
                    .foregroundStyle(TraceStyle.accent)
                    .symbolSize(point.date == selectedRowID ? 70 : 18)
                } else {
                    BarMark(
                        x: .value("Date", point.day, unit: .day),
                        y: .value(trace.label, point.value)
                    )
                    .foregroundStyle(TraceStyle.accent.gradient)
                    .cornerRadius(3)
                    .opacity(selectedRowID == nil || point.date == selectedRowID ? 1 : 0.3)
                }
            }
            .chartXAxis {
                AxisMarks(values: chartXAxisLabels(for: points)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                        .font(.caption2)
                        .foregroundStyle(TraceStyle.secondaryText)
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                        .foregroundStyle(TraceStyle.separator)
                    AxisValueLabel()
                        .font(.caption2)
                        .foregroundStyle(TraceStyle.secondaryText)
                }
            }
            .chartPlotStyle { plotArea in
                plotArea
                    .background(Color.white.opacity(0.025))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .frame(height: 188)
            .animation(Motion.fast, value: selectedRowID)
            .animation(Motion.fast, value: loadedDays)
            .animation(Motion.quick, value: displayDays)
        }
    }

    @ViewBuilder
    private var tableSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Daily breakdown")

            if isLoading {
                placeholderTable
                    .transition(.blurReplace)
            } else if visibleStats.isEmpty {
                Text("No rows to show.")
                    .font(.caption)
                    .foregroundColor(TraceStyle.secondaryText)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        tableHeader
                        tableTotalsRow
                        Divider()
                            .background(TraceStyle.separator)
                        ForEach(displayedStats) { row in
                            tableRow(row)
                            Divider()
                                .background(TraceStyle.separator)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .transition(.blurReplace)
            }
        }
        .animation(Motion.slow, value: isLoading)
        .statsCard()
    }

    private var placeholderTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            tableHeader
            ForEach(0..<7, id: \.self) { _ in
                HStack(spacing: 8) {
                    ForEach(StatsTableColumn.allColumns) { column in
                        Text("00.0")
                            .font(.caption)
                            .frame(minWidth: column.width, alignment: .leading)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
                .redacted(reason: .placeholder)
                Divider()
                    .background(TraceStyle.separator)
            }
        }
        .padding(.vertical, 4)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
    }

    private func sectionHeader(
        _ title: String,
        subtitle: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline.weight(.semibold))
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundColor(TraceStyle.secondaryText)
            }
        }
    }

    private func chartMessage(_ message: String, color: Color) -> some View {
        Text(message)
            .font(.caption)
            .foregroundColor(color)
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
    }

    private var tableHeader: some View {
        HStack(spacing: 8) {
            ForEach(StatsTableColumn.allColumns) { column in
                sortableHeaderCell(column)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .background(TraceStyle.raisedCard)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func sortableHeaderCell(_ column: StatsTableColumn) -> some View {
        Button {
            toggleSort(for: column)
        } label: {
            HStack(spacing: 2) {
                Text(column.title)
                    .font(.caption2)
                    .foregroundColor(headerColor(for: column))
                    .fixedSize(horizontal: true, vertical: false)
                if sortColumn == column {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(headerColor(for: column))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(minWidth: column.width, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func headerColor(for column: StatsTableColumn) -> Color {
        if let motionType = column.motionTypeKey {
            return MotionTypeDisplay.color(for: motionType)
        }
        return sortColumn == column ? .accentColor : TraceStyle.secondaryText
    }

    private func toggleSort(for column: StatsTableColumn) {
        withAnimation(Motion.fast) {
            if sortColumn == column {
                sortAscending.toggle()
            } else {
                sortColumn = column
                sortAscending = false
            }
        }
    }

    private var tableTotalsRow: some View {
        HStack(spacing: 8) {
            ForEach(StatsTableColumn.allColumns) { column in
                tableCell(
                    for: column,
                    rowText: column.cumulativeCellText(for: cumulativeTotals),
                    motionBreakdown: column.motionBreakdown(for: cumulativeTotals),
                    emphasized: true
                )
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .background(TraceStyle.accent.opacity(0.13))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func tableRow(_ row: DailyStats) -> some View {
        let isSelected = selectedRowID == row.id

        return HStack(spacing: 8) {
            ForEach(StatsTableColumn.allColumns) { column in
                tableCell(
                    for: column,
                    rowText: column.cellText(for: row),
                    motionBreakdown: column.motionBreakdown(for: row)
                )
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            selectedRowID = row.id
        }
    }

    @ViewBuilder
    private func tableCell(
        for column: StatsTableColumn,
        rowText: String,
        motionBreakdown: MotionStats.MotionTypeBreakdown?,
        emphasized: Bool = false
    ) -> some View {
        if column.isMotionColumn, let breakdown = motionBreakdown {
            motionTableValueCell(
                motionType: column.motionTypeKey ?? "unknown",
                distanceKm: breakdown.distanceKm,
                timeSeconds: breakdown.timeSeconds,
                width: column.width,
                emphasized: emphasized
            )
        } else if column.isMotionColumn {
            tableValueCell(
                rowText,
                width: column.width,
                monospaced: column.usesMonospacedDigits,
                emphasized: emphasized,
                color: MotionTypeDisplay.color(for: column.motionTypeKey ?? "unknown").opacity(0.45)
            )
        } else {
            tableValueCell(
                rowText,
                width: column.width,
                monospaced: column.usesMonospacedDigits,
                emphasized: emphasized
            )
        }
    }

    private func motionTableValueCell(
        motionType: String,
        distanceKm: Double,
        timeSeconds: Double,
        width: CGFloat,
        emphasized: Bool = false
    ) -> some View {
        let color = MotionTypeDisplay.color(for: motionType)

        return HStack(spacing: 0) {
            Text(StatsFormatting.motionDistanceText(distanceKm))
            Spacer(minLength: 4)
            Text(StatsFormatting.motionTimeText(timeSeconds))
        }
        .font(.caption.monospacedDigit())
        .fontWeight(emphasized ? .semibold : .regular)
        .foregroundColor(color.opacity(emphasized ? 1 : 0.92))
        .frame(minWidth: width, alignment: .leading)
    }

    private func tableValueCell(
        _ value: String,
        width: CGFloat,
        monospaced: Bool = false,
        emphasized: Bool = false,
        color: Color? = nil
    ) -> some View {
        Text(value)
            .font(monospaced ? .caption.monospacedDigit() : .caption)
            .fontWeight(emphasized ? .semibold : .regular)
            .foregroundColor(
                color ?? (emphasized ? TraceStyle.primaryText : TraceStyle.primaryText.opacity(0.9))
            )
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: width, alignment: .leading)
    }

    @MainActor
    private func loadStats() async {
        let days = lookbackDays
        let result: StatsLoad
        do {
            result = .loaded(days: days, rows: try await apiManager.fetchDailyStats(days: days))
        } catch {
            result = .failed(error.localizedDescription)
        }
        guard !Task.isCancelled, days == lookbackDays else { return }
        load = result
    }
}

private enum StatsLoad {
    case loading
    case loaded(days: Int, rows: [DailyStats])
    case failed(String)
}

private extension View {
    func statsCard(padding: CGFloat = 12) -> some View {
        self
            .padding(padding)
            .background(TraceStyle.card)
            .clipShape(RoundedRectangle(cornerRadius: TraceStyle.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: TraceStyle.cardRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            }
    }
}
