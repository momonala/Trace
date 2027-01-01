//
//  ContentView.swift
//  Trace
//
//  Created by Mohit Nalavadi on 16.04.25.
//

import SwiftUI
import CoreData
import MapKit

// Distinct subclass so rendererFor can apply a different style without extra state
final class GhostPolyline: MKPolyline {}

// Overlay carrying the full flattened path for the moving highlight animation
class GhostHighlightOverlay: NSObject, MKOverlay {
    var windowSize: Int { max(20, flatPath.count / 10) }

    let flatPath: [CLLocationCoordinate2D]
    let segmentStarts: Set<Int>  // indices where a new segment begins (skip drawing across gap)
    var progress: Double = 0     // 0.0→1.0; written on main, read on MapKit draw thread (benign race for animation)

    init(segments: [[CLLocationCoordinate2D]], randomOffset: Bool = false) {
        var flat: [CLLocationCoordinate2D] = []
        var starts = Set<Int>([0])
        for segment in segments {
            if !flat.isEmpty { starts.insert(flat.count) }
            flat.append(contentsOf: segment)
        }
        flatPath = flat
        segmentStarts = starts
        super.init()
        if randomOffset { progress = Double.random(in: 0..<1) }
    }

    var coordinate: CLLocationCoordinate2D {
        flatPath.isEmpty ? CLLocationCoordinate2D() : flatPath[flatPath.count / 2]
    }

    var boundingMapRect: MKMapRect {
        guard !flatPath.isEmpty else { return .null }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for coord in flatPath {
            let p = MKMapPoint(coord)
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let pad = 5000.0
        return MKMapRect(x: minX - pad, y: minY - pad, width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
    }

    // Bounding rect of only the current window — used to limit the redraw region so MapKit
    // renders at full resolution rather than tiling the entire overlay coarsely.
    func currentWindowMapRect() -> MKMapRect {
        let total = flatPath.count
        guard total >= 2 else { return .null }
        let headIdx = min(Int(progress * Double(total)), total - 1)
        let tailIdx = max(0, headIdx - windowSize)
        guard headIdx > tailIdx else { return .null }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for coord in flatPath[tailIdx...headIdx] {
            let p = MKMapPoint(coord)
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let pad = 2000.0
        return MKMapRect(x: minX - pad, y: minY - pad,
                         width: maxX - minX + pad * 2,
                         height: maxY - minY + pad * 2)
    }
}

// Renders a fading gradient window (transparent → opaque orange) that sweeps along the highlight path
final class GhostHighlightRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let ghostOverlay = overlay as? GhostHighlightOverlay else { return }
        let path = ghostOverlay.flatPath
        let total = path.count
        guard total >= 2 else { return }

        let headIdx = min(Int(ghostOverlay.progress * Double(total)), total - 1)
        let tailIdx = max(0, headIdx - ghostOverlay.windowSize)
        guard headIdx > tailIdx else { return }

        context.setLineWidth(CGFloat(4.0 / zoomScale))
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for i in tailIdx..<headIdx {
            guard !ghostOverlay.segmentStarts.contains(i + 1) else { continue }
            let alpha = CGFloat(i - tailIdx + 1) / CGFloat(headIdx - tailIdx)
            context.setStrokeColor(TraceStyle.trackTravelled.withAlphaComponent(alpha).cgColor)
            let p1 = point(for: MKMapPoint(path[i]))
            let p2 = point(for: MKMapPoint(path[i + 1]))
            context.move(to: p1)
            context.addLine(to: p2)
            context.strokePath()
        }
    }
}

/// Gives SwiftUI the map's true visible area; `region` is only what was last asked for.
final class MapViewport {
    fileprivate weak var mapView: MKMapView?

    var visibleRect: MKMapRect? { mapView?.visibleMapRect }
}

// Custom Map View
struct MapView: UIViewRepresentable {
    @Binding var region: MKCoordinateRegion
    @Binding var isTrackingEnabled: Bool
    let viewport: MapViewport
    let loadedPaths: MKMultiPolyline?
    let todayPath: [[CLLocationCoordinate2D]]

    private func todayPathSignature() -> Int {
        var hasher = Hasher()
        hasher.combine(todayPath.reduce(0) { $0 + $1.count })
        hasher.combine(todayPath.last?.last?.latitude)
        hasher.combine(todayPath.last?.last?.longitude)
        return hasher.finalize()
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.showsUserLocation = true
        viewport.mapView = mapView
        return mapView
    }
    
    func updateUIView(_ view: MKMapView, context: Context) {
        if !context.coordinator.isUserInteracting {
            view.setRegion(region, animated: true)
        }
        view.userTrackingMode = isTrackingEnabled ? .follow : .none
        
        // Managed independently so main path redraws don't wipe the ghost and vice-versa.
        let todaySignature = todayPathSignature()
        if context.coordinator.lastTodaySignature != todaySignature {
            context.coordinator.lastTodaySignature = todaySignature

            // Faint base polylines
            view.overlays.filter { $0 is GhostPolyline }.forEach { view.removeOverlay($0) }
            for segment in todayPath where segment.count >= 2 {
                view.addOverlay(GhostPolyline(coordinates: segment, count: segment.count), level: .aboveRoads)
            }

            let previousHighlights = view.overlays.compactMap { $0 as? GhostHighlightOverlay }
            previousHighlights.forEach { view.removeOverlay($0) }
            let todayHighlight = GhostHighlightOverlay(segments: todayPath)
            todayHighlight.progress = previousHighlights.first?.progress ?? 0
            if !todayHighlight.flatPath.isEmpty {
                view.addOverlay(todayHighlight, level: .aboveRoads)
                context.coordinator.startHighlightAnimationIfNeeded()
            }
        }

        if context.coordinator.loadedPaths !== loadedPaths {
            if let previous = context.coordinator.loadedPaths { view.removeOverlay(previous) }
            if let loadedPaths { view.addOverlay(loadedPaths) }
            context.coordinator.loadedPaths = loadedPaths
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(region: $region, isTrackingEnabled: $isTrackingEnabled)
    }

    class Coordinator: NSObject, MKMapViewDelegate {
        var loadedPaths: MKMultiPolyline?
        var lastTodaySignature: Int = 0
        var isUserInteracting = false
        private var regionBinding: Binding<MKCoordinateRegion>
        private var trackingBinding: Binding<Bool>

        // Weak table so renderers are released automatically when MapKit removes their overlays
        private var highlightRenderers = NSHashTable<GhostHighlightRenderer>.weakObjects()
        private var displayLink: CADisplayLink?

        init(region: Binding<MKCoordinateRegion>, isTrackingEnabled: Binding<Bool>) {
            self.regionBinding = region
            self.trackingBinding = isTrackingEnabled
        }

        deinit {
            displayLink?.invalidate()
        }

        func startHighlightAnimationIfNeeded() {
            guard displayLink == nil else { return }
            displayLink = CADisplayLink(target: self, selector: #selector(animationTick))
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            displayLink?.add(to: .main, forMode: .common)
        }

        @objc private func animationTick() {
            guard let link = displayLink else { return }
            for renderer in highlightRenderers.allObjects {
                guard let overlay = renderer.overlay as? GhostHighlightOverlay,
                      !overlay.flatPath.isEmpty else { continue }
                overlay.progress += link.duration / 17.5
                if overlay.progress >= 1.0 { overlay.progress = 0.0 }
                renderer.setNeedsDisplay(overlay.currentWindowMapRect())
            }
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            if !animated {
                isUserInteracting = true
                trackingBinding.wrappedValue = false
            }
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            isUserInteracting = false
            let current = regionBinding.wrappedValue
            let updated = mapView.region
            let latDiff = abs(updated.center.latitude - current.center.latitude)
            let lonDiff = abs(updated.center.longitude - current.center.longitude)
            if latDiff > 0.00001 || lonDiff > 0.00001 {
                regionBinding.wrappedValue = updated
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let highlight = overlay as? GhostHighlightOverlay {
                let renderer = GhostHighlightRenderer(overlay: highlight)
                highlightRenderers.add(renderer)
                return renderer
            }
            if let ghost = overlay as? GhostPolyline {
                let renderer = MKPolylineRenderer(polyline: ghost)
                renderer.strokeColor = TraceStyle.trackDim
                renderer.lineWidth = TraceStyle.trackDimWidth
                return renderer
            }
            if let paths = overlay as? MKMultiPolyline {
                let renderer = MKMultiPolylineRenderer(multiPolyline: paths)
                renderer.strokeColor = TraceStyle.trackTravelled
                renderer.lineWidth = TraceStyle.trackTravelledWidth
                return renderer
            }
            return MKOverlayRenderer()
        }
    }
} 

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var locationManager = LocationManager.shared
    @State private var fileManager = ServerAPIManager.shared
    @State private var pushManager = PushManager.shared
    @State private var selectedTab = 0
    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 52.507328, longitude: 13.393625),
        span: MKCoordinateSpan(latitudeDelta: 0.10, longitudeDelta: 0.10)
    )
    @State private var isMapTrackingEnabled = false
    @State private var hasAutoFocusedOnStartup = false
    @State private var mapViewport = MapViewport()
    @State private var mapOverlay = MapOverlay.hidden
    @AppStorage(MapDrawMode.storageKey) private var drawMode = MapDrawMode.recent
    @State private var largeArea: LargeArea?
    @State private var toasts: [Toast] = []
    @State private var motionStatsLoad: MotionStatsLoad?
    @State private var motionStatsTask: Task<Void, Never>?
    @State private var snoozeSheet: SnoozeSheetRequest?
    @State private var uploadSuccessCount = 0
    @State private var errorToastCount = 0

    /// Landscape iPhone. Only the Live tab ever reaches this; the rest are locked to portrait.
    private var isLandscape: Bool { verticalSizeClass == .compact }

    /// Portrait keeps the column at its historical proportional position. Landscape returns nil,
    /// which turns the leading spacer flexible and pins the column to the bottom-right — a 0.39
    /// offset plus six 44pt buttons overflows a 390pt-tall screen and clips the last two.
    private var fabColumnTopOffset: CGFloat? {
        isLandscape ? nil : UIScreen.main.bounds.height * 0.39
    }

    private func focusOnCurrentLocation() {
        guard let location = locationManager.currentLocation else { return }
        withAnimation(Motion.fast) {
            region = MKCoordinateRegion(
                center: location.coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            )
            isMapTrackingEnabled = true
        }
    }

    private func autoFocusOnStartupIfNeeded() {
        guard !hasAutoFocusedOnStartup, locationManager.currentLocation != nil else { return }
        hasAutoFocusedOnStartup = true
        focusOnCurrentLocation()
    }

    private func show(_ toast: Toast) {
        if toast.isError {
            errorToastCount += 1
        }
        withAnimation(Motion.fast) {
            toasts.removeAll { $0.kind == toast.kind }
            toasts.append(toast)
        }
    }

    private func toggleMapPaths() {
        if mapOverlay.isShown {
            setMapOverlay(.hidden)
            return
        }
        switch drawMode {
        case .recent:
            loadRecentPaths()
        case .area:
            guard let visibleRect = mapViewport.visibleRect else { return }
            loadArea(visibleRect, allowLarge: false)
        }
    }

    private func loadRecentPaths() {
        setMapOverlay(.loading)
        Task {
            do {
                let paths = try await locationManager.fetchMapPaths()
                setMapOverlay(.shown(multiPolyline(paths.map { path in
                    path.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                })))
            } catch {
                setMapOverlay(.hidden)
                show(.refreshFailed(error))
            }
        }
    }

    private func loadArea(_ area: MKMapRect, allowLarge: Bool) {
        setMapOverlay(.loading)
        Task {
            do {
                let trips = try await fileManager.fetchAreaTrips(in: area, allowLarge: allowLarge)
                if let paths = trips.paths {
                    setMapOverlay(.shown(multiPolyline(paths)))
                } else {
                    setMapOverlay(.hidden)
                    largeArea = LargeArea(rect: area, trips: trips)
                }
            } catch {
                setMapOverlay(.hidden)
                show(.refreshFailed(error))
            }
        }
    }

    private func multiPolyline(_ paths: [[CLLocationCoordinate2D]]) -> MKMultiPolyline {
        MKMultiPolyline(paths.map { MKPolyline(coordinates: $0, count: $0.count) })
    }

    private func setMapOverlay(_ overlay: MapOverlay) {
        withAnimation(Motion.fast) {
            mapOverlay = overlay
        }
    }

    private func uploadFiles() {
        Task {
            if let sampleCount = await HealthSyncManager.shared.syncNow() {
                show(.healthSynced(sampleCount))
            }
        }
        guard fileManager.queuedFiles > 0 else {
            show(.noQueuedFiles)
            return
        }
        Task {
            do {
                try await fileManager.uploadAllFiles()
                uploadSuccessCount += 1
            } catch {
                show(.uploadFailed(error))
            }
        }
    }

    private func snooze(minutes: Int) {
        let wakeTime = Date().addingTimeInterval(Double(minutes) * 60).formatted(date: .omitted, time: .shortened)
        Task {
            do {
                try await fileManager.snoozeAlerts(minutes: minutes)
                show(.snoozed(until: wakeTime))
            } catch {
                show(.snoozeFailed(error))
            }
        }
    }

    /// Only the Live map (tab 0) rotates; the data-dense tabs stay portrait.
    private func orientationMask(for tab: Int) -> UIInterfaceOrientationMask {
        tab == 0 ? .allButUpsideDown : .portrait
    }

    private func showMotionStats() {
        motionStatsTask?.cancel()
        withAnimation(Motion.fast) {
            motionStatsLoad = .loading
        }
        motionStatsTask = Task {
            let result: MotionStatsLoad
            do {
                result = .loaded(try await fileManager.fetchMotionStats(for: "today"))
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled else { return }
            withAnimation(Motion.fast) {
                motionStatsLoad = result
            }
        }
    }

    private func dismissMotionStats() {
        motionStatsTask?.cancel()
        withAnimation(Motion.quick) {
            motionStatsLoad = nil
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            // Live View Tab with Daily Path
            ZStack {
                // Map as full background with daily path
                MapView(
                    region: $region,
                    isTrackingEnabled: $isMapTrackingEnabled,
                    viewport: mapViewport,
                    loadedPaths: mapOverlay.paths,
                    todayPath: locationManager.todayPath
                )
                .edgesIgnoringSafeArea(.all)

                VStack {
                    HStack {
                        StatsPanel(toasts: $toasts, isLoadingMap: mapOverlay.isLoading)
                        .background(Color.black.opacity(0.7))
                        .cornerRadius(10)
                        .fixedSize(horizontal: true, vertical: false)
                        Spacer()
                    }
                    .padding(.top, 2)
                    .padding(.horizontal)
                    Spacer()
                }

                // Floating action buttons — independent layer so stats panel resizing doesn't shift them
                VStack(spacing: 0) {
                    Spacer()
                        .frame(height: fabColumnTopOffset)
                    HStack {
                        Spacer()
                        VStack(spacing: isLandscape ? 6 : 12) {
                            Button(action: focusOnCurrentLocation) {
                                MapFloatingButton(isBusy: false) {
                                    Image(systemName: "location.fill")
                                        .foregroundColor(isMapTrackingEnabled ? .blue : .white)
                                }
                            }

                            UploadButton(
                                isUploading: fileManager.isUploading,
                                remaining: fileManager.queuedFiles,
                                action: uploadFiles
                            )

                            Button(action: toggleMapPaths) {
                                MapFloatingButton(isBusy: mapOverlay.isLoading) {
                                    Image(systemName: mapOverlay.isShown ? "xmark" : drawMode.icon)
                                        .foregroundColor(.white)
                                        .contentTransition(.symbolEffect(.replace))
                                }
                            }
                            .contentShape(.contextMenuPreview, Circle())
                            .contextMenu {
                                Picker("Draw", selection: $drawMode) {
                                    ForEach(MapDrawMode.allCases, id: \.self) { mode in
                                        Label(mode.label, systemImage: mode.icon)
                                    }
                                }
                                .pickerStyle(.inline)
                            }
                            .allowsHitTesting(!mapOverlay.isLoading)

                            Button(action: showMotionStats) {
                                MapFloatingButton(isBusy: motionStatsLoad?.isLoading ?? false) {
                                    Image(systemName: "figure.walk.motion")
                                        .foregroundColor(.white)
                                }
                            }
                            .allowsHitTesting(!(motionStatsLoad?.isLoading ?? false))

                            Button(action: { snoozeSheet = SnoozeSheetRequest(wakeTime: Date().addingTimeInterval(3600)) }) {
                                MapFloatingButton(isBusy: false) {
                                    Image(systemName: "moon.zzz.fill")
                                        .foregroundColor(.white)
                                }
                            }
                        }
                        .padding(.trailing)
                    }
                    if !isLandscape {
                        Spacer()
                    }
                }
                .padding(.bottom, isLandscape ? 8 : 0)

                if let motionStatsLoad {
                    MotionStatsOverlay(load: motionStatsLoad, onDismiss: dismissMotionStats)
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            .sensoryFeedback(.success, trigger: uploadSuccessCount)
            .sensoryFeedback(.error, trigger: errorToastCount)
            .alert(largeArea?.title ?? "", item: $largeArea) { area in
                Button("Load") { loadArea(area.rect, allowLarge: true) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: $snoozeSheet) { request in
                SnoozeSheet(wakeTime: request.wakeTime) { minutes in
                    snoozeSheet = nil
                    snooze(minutes: minutes)
                }
            }
            .tabItem {
                Label("Live", systemImage: "location.fill")
            }
            .tag(0)

            ReplayView()
                .tabItem {
                    Label("Replay", systemImage: "clock.arrow.circlepath")
                }
                .tag(1)

            StatsView()
                .tabItem {
                    Label("Stats", systemImage: "chart.bar.fill")
                }
                .tag(2)

            // Settings Tab
            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gear")
                }
                .tag(3)
        }
        .onAppear {
            locationManager.requestPermissions()
            autoFocusOnStartupIfNeeded()
            OrientationLock.apply(orientationMask(for: selectedTab))
            Task { await HealthManager.shared.requestPermissionsAndLoad() }
            Task { await PushManager.shared.requestPermission() }
            Task { await locationManager.loadTodayPath() }
        }
        .onChange(of: pushManager.requestedWakeTime, initial: true) { _, wakeTime in
            guard let wakeTime else { return }
            pushManager.requestedWakeTime = nil
            selectedTab = 0
            snoozeSheet = SnoozeSheetRequest(wakeTime: wakeTime)
        }
        .onChange(of: selectedTab) { _, tab in
            OrientationLock.apply(orientationMask(for: tab))
        }
        .onChange(of: locationManager.currentLocation) { _, _ in
            autoFocusOnStartupIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // Re-apply: at launch onAppear runs before the scene is active, so its geometry
            // request is dropped and the map tab would stay stuck in portrait.
            OrientationLock.apply(orientationMask(for: selectedTab))
            PushManager.shared.clearDeliveredAlerts()
            LiveActivityManager.shared.restart()
            Task {
                async let health: Void = HealthManager.shared.refresh()
                async let trail: Void = locationManager.loadTodayPath()
                async let sync = HealthSyncManager.shared.syncNow()
                _ = await (health, trail, sync)
            }
        }
    }
    
}

private struct SnoozeSheetRequest: Identifiable {
    let id = UUID()
    let wakeTime: Date
}

private struct SnoozeSheet: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let onConfirm: (_ minutes: Int) -> Void

    @State private var wakeTime: Date

    init(wakeTime: Date, onConfirm: @escaping (_ minutes: Int) -> Void) {
        _wakeTime = State(initialValue: wakeTime)
        self.onConfirm = onConfirm
    }

    private var isLandscape: Bool { verticalSizeClass == .compact }

    private var wakeTimeLabel: String { wakeTime.formatted(date: .omitted, time: .shortened) }

    private func minutesUntilWakeTime() -> Int {
        let now = Date()
        let calendar = Calendar.current
        let components = calendar.dateComponents([.hour, .minute], from: wakeTime)
        var target = calendar.date(
            bySettingHour: components.hour ?? 0, minute: components.minute ?? 0, second: 0, of: now
        ) ?? now
        if target <= now {
            target = calendar.date(byAdding: .day, value: 1, to: target) ?? target
        }
        let minutes = Int((target.timeIntervalSince(now) / 60).rounded(.up))
        return min(max(minutes, 1), 24 * 60)
    }

    private var durationLabel: String {
        let minutes = minutesUntilWakeTime()
        let hours = minutes / 60
        let hourPart = hours == 1 ? "1 hour" : "\(hours) hours"
        switch (hours, minutes % 60) {
        case (0, let mins): return "\(mins) min"
        case (_, 0): return hourPart
        case (_, let mins): return "\(hourPart) \(mins) min"
        }
    }

    private var presets: some View {
        HStack(spacing: 10) {
            presetButton("1 hour") { 60 }
            presetButton("2.5 hours") { 150 }
            presetButton("Until \(HomeMonitor.nextWakeTime.formatted(date: .omitted, time: .shortened))") {
                Int((HomeMonitor.nextWakeTime.timeIntervalSinceNow / 60).rounded(.up))
            }
        }
    }

    private func presetButton(_ title: String, minutes: @escaping () -> Int) -> some View {
        Button(action: { onConfirm(minutes()) }) { pillLabel(title) }
            .buttonStyle(.glass)
            .accessibilityLabel("Snooze \(title)")
    }

    private func pillLabel(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
    }

    private var wheel: some View {
        DatePicker("Wake time", selection: $wakeTime, displayedComponents: .hourAndMinute)
            .datePickerStyle(.wheel)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .frame(height: 216)
            .clipped()
    }

    private var confirmButton: some View {
        Button(action: { onConfirm(minutesUntilWakeTime()) }) {
            pillLabel("Snooze until \(wakeTimeLabel) (\(durationLabel))")
        }
        .buttonStyle(.glassProminent)
    }

    var body: some View {
        VStack(spacing: 12) {
            Text("Snooze alerts?")
                .font(.title2.bold())

            if isLandscape {
                HStack(spacing: 16) {
                    VStack(spacing: 12) {
                        presets
                        confirmButton
                    }
                    wheel
                }
            } else {
                presets
                wheel
                confirmButton
            }
        }
        .padding(.horizontal)
        .padding(.top, 24)
        .padding(.bottom, 20)
        .presentationDetents([.height(isLandscape ? 320 : 450)])
    }
}

private struct MotionStatsOverlay: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasAppeared = false
    let load: MotionStatsLoad
    let onDismiss: () -> Void

    private var stats: MotionStats? {
        guard case .loaded(let stats) = load else { return nil }
        return stats
    }

    private var isLandscape: Bool { verticalSizeClass == .compact }

    private func formatDurationHMS(_ seconds: Double) -> String {
        StatsFormatting.durationHMS(seconds)
    }

    private func formatSpeedKmh(_ metersPerSecond: Double) -> String {
        StatsFormatting.speedKmh(metersPerSecond)
    }

    private var sortedMotionTypes: [(type: String, breakdown: MotionStats.MotionTypeBreakdown)] {
        guard let stats else { return [] }
        return MotionTypeDisplay.activeBreakdowns(stats.motionType)
    }

    /// Six labelled metrics. Portrait fits two per row; landscape has the width for three, which
    /// also keeps the card short enough to clear a 390pt-tall screen.
    private var metricRows: [[(title: String, value: String)]] {
        guard let stats else { return [] }
        let metrics: [(title: String, value: String)] = [
            ("Distance", String(format: "%.2f km", stats.totalKm)),
            ("Active time", formatDurationHMS(stats.timeSpentSeconds)),
            ("Max speed", "\(formatSpeedKmh(stats.maxSpeedMS)) km/h"),
            ("Avg speed", "\(formatSpeedKmh(stats.avgSpeedMS)) km/h"),
            ("Ascended", String(format: "%.0f m", stats.altitudeAscendedM)),
            ("Descended", String(format: "%.0f m", stats.altitudeDescendedM)),
        ]
        let perRow = isLandscape ? 3 : 2
        return stride(from: 0, to: metrics.count, by: perRow).map {
            Array(metrics[$0..<min($0 + perRow, metrics.count)])
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()

                // minHeight centres a short card and lets a tall one scroll instead of running
                // off a landscape screen.
                ScrollView {
                    card
                        .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.96)
                        .frame(maxWidth: isLandscape ? 560 : 360)
                        .padding(24)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .center)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onDismiss)
        }
        .onAppear {
            withAnimation(Motion.fast) {
                hasAppeared = true
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Today's motion")
                    .font(.headline)
                Spacer()
                if let stats {
                    Text(stats.date)
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.7))
                }
            }

            switch load {
            case .loading:
                HStack {
                    Spacer()
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    Spacer()
                }
                .padding(.vertical, 24)
            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundColor(.orange)
            case .loaded:
                ForEach(Array(metricRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 16) {
                        ForEach(row, id: \.title) { metric in
                            overlayMetric(title: metric.title, value: metric.value)
                        }
                    }
                }

                if !sortedMotionTypes.isEmpty {
                    Divider()
                        .background(Color.white.opacity(0.4))

                    Text("By activity")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))

                    ForEach(sortedMotionTypes, id: \.0) { type, breakdown in
                        HStack(spacing: 8) {
                            Text(MotionTypeDisplay.emoji(for: type))
                            Text(MotionTypeDisplay.label(for: type))
                                .font(.callout)
                            Spacer()
                            Text(String(format: "%.2f km", breakdown.distanceKm))
                                .font(.callout)
                            Text(formatDurationHMS(breakdown.timeSeconds))
                                .font(.callout.monospacedDigit())
                                .foregroundColor(.white.opacity(0.85))
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color.black.opacity(0.7))
        .foregroundColor(.white)
        .cornerRadius(10)
        // Swallow taps so only the backdrop dismisses.
        .onTapGesture { }
    }

    private func overlayMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.white.opacity(0.65))
            Text(value)
                .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private let mapButtonDiameter: CGFloat = 44
private let mapButtonGlass = Glass.regular.tint(.black.opacity(0.45)).interactive()

private struct MapFloatingButton<Content: View>: View {
    let isBusy: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .transition(.blurReplace)
            } else {
                content()
                    .transition(.blurReplace)
            }
        }
        .frame(width: mapButtonDiameter, height: mapButtonDiameter)
        .glassEffect(mapButtonGlass, in: .circle)
        .animation(Motion.fast, value: isBusy)
    }
}

private struct UploadButton: View {
    let isUploading: Bool
    let remaining: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "icloud.and.arrow.up")
                    .symbolEffect(.bounce.up.byLayer, options: .repeat(.periodic(delay: 0.2)), isActive: isUploading)
                if isUploading {
                    Text("\(remaining)")
                        .font(.headline.weight(.bold))
                        .fontDesign(.rounded)
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                        .transition(.blurReplace)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, isUploading ? 14 : 0)
            .frame(minWidth: mapButtonDiameter, minHeight: mapButtonDiameter)
            .glassEffect(mapButtonGlass, in: .capsule)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isUploading)
        .animation(Motion.fast, value: isUploading)
        .animation(Motion.fast, value: remaining)
        .fixedSize()
        .frame(width: mapButtonDiameter, height: mapButtonDiameter, alignment: .trailing)
    }
}

struct StatsPanel: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var locationManager = LocationManager.shared
    @State private var fileManager = ServerAPIManager.shared
    @State private var healthManager = HealthManager.shared
    @State private var healthSync = HealthSyncManager.shared
    @State private var currentTime = Date()
    @Binding var toasts: [Toast]
    let isLoadingMap: Bool
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func fmtSteps(_ count: Int) -> String {
        count >= 1000 ? String(format: "%.1fk", Double(count) / 1000) : "\(count)"
    }

    private func formatCoordinates(_ location: CLLocation) -> String {
        let coords = String(format: "%.5f, %.5f", location.coordinate.latitude, location.coordinate.longitude)
        let accuracy = String(format: " ± %.0f", location.horizontalAccuracy)
        return coords + accuracy
    }
    
    /// Landscape iPhone: the panel floats over the map in a 390pt-tall window, so the portrait
    /// stack of four labelled rows would eat half the screen. Landscape spends the extra width
    /// instead — the same fields, folded into two rows.
    private var isLandscape: Bool { verticalSizeClass == .compact }

    private var hasHealthData: Bool {
        healthManager.isAvailable || fileManager.healthSummary != nil
    }

    /// The status stack is empty most of the time; skipping it keeps the panel from carrying a
    /// strip of dead space under the last row.
    private var hasStatusMessages: Bool {
        isLoadingMap || !toasts.isEmpty
    }

    private var divider: some View {
        Divider()
            .background(Color.white.opacity(0.5))
    }

    // MARK: - Fields

    @ViewBuilder private var coordinatesField: some View {
        if let location = locationManager.currentLocation {
            StatsRow(
                title: "Coordinates (m)",
                value: formatCoordinates(location),
                showTrackingStatus: true,
                isTracking: locationManager.isTracking,
                rollsDigits: false
            )
        }
    }

    @ViewBuilder private var speedField: some View {
        if let location = locationManager.currentLocation {
            StatsRow(title: "Speed (km/h)", value: String(format: "%.1f", location.speed * 3.6))
        }
    }

    @ViewBuilder private var altitudeField: some View {
        if let location = locationManager.currentLocation {
            StatsRow(title: "Altitude (m)",
                     value: String(format: "%.0f ± %.0f", location.altitude, location.verticalAccuracy))
        }
    }

    private var motionField: some View {
        StatsRow(title: "Motion", value: MotionTypeDisplay.emoji(for: locationManager.currentMotionType.rawValue))
    }

    @ViewBuilder private var queueFields: some View {
        StatsRow(title: "Buffer", value: "\(fileManager.bufferSize)")
        StatsRow(title: "Queue", value: "\(fileManager.queuedFiles)")
    }

    @ViewBuilder private var ageField: some View {
        if let lastTime = fileManager.lastPointTime {
            StatsRow(title: "Age", value: formatTimeInterval(currentTime.timeIntervalSince(lastTime)))
        }
    }

    /// Server summary when available, HealthKit totals as the fallback.
    @ViewBuilder private var healthFields: some View {
        let summary = fileManager.healthSummary
        StatsRow(title: "Steps",   value: fmtSteps(summary?.steps ?? healthManager.steps))
        StatsRow(title: "Kcal",    value: "\(summary?.kcals.map { Int($0) } ?? healthManager.kcal)")
        StatsRow(title: "Km",      value: String(format: "%.1f", summary?.km ?? healthManager.km))
        StatsRow(title: "Flights", value: "\(summary?.flightsClimbed ?? healthManager.flights)")
    }

    // MARK: - Layouts

    private var portraitFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            coordinatesField
            divider
            HStack(spacing: 12) {
                speedField
                altitudeField
                motionField
            }
            divider
            HStack(spacing: 12) {
                queueFields
                ageField
            }
            if hasHealthData {
                divider
                HStack(spacing: 12) {
                    healthFields
                }
            }
        }
    }

    private var landscapeFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                coordinatesField
                speedField
                altitudeField
                motionField
                ageField
            }
            divider
            HStack(spacing: 12) {
                queueFields
                if hasHealthData {
                    healthFields
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isLandscape {
                landscapeFields
            } else {
                portraitFields
            }

            if hasStatusMessages {
                statusMessages
            }
        }
        .padding(10)
        .foregroundColor(.white)
        .onReceive(timer) { now in
            currentTime = now
        }
        .onChange(of: healthSync.lastSyncAt) { _, _ in
            Task { await fileManager.fetchHealthSummary() }
        }
    }

    private var statusMessages: some View {
        VStack(spacing: 4) {
            if isLoadingMap {
                StatusMessage(
                    icon: "loading",
                    message: "Loading coordinates...",
                    color: .blue
                )
            }

            ForEach(toasts) { toast in
                ToastRow(toast: toast)
                    .task(id: toast.id) {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        withAnimation(Motion.medium) {
                            toasts.removeAll { $0.id == toast.id }
                        }
                    }
            }
        }
    }

    private func formatTimeInterval(_ interval: TimeInterval) -> String {
        guard interval > 0 else { return "0s" }
        let total   = Int(interval)
        let days    = total / 86400
        let hours   = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        let secs    = total % 60
        if days > 0    { return String(format: "%dd %02dh %02dm", days, hours, minutes) }
        if hours > 0   { return String(format: "%02dh %02dm", hours, minutes) }
        if minutes > 0 { return String(format: "%dm %02ds", minutes, secs) }
        return "\(secs)s"
    }
}

private enum MotionStatsLoad {
    case loading
    case loaded(MotionStats)
    case failed(String)

    var isLoading: Bool {
        guard case .loading = self else { return false }
        return true
    }
}

private enum MapOverlay {
    case hidden
    case loading
    case shown(MKMultiPolyline)

    var paths: MKMultiPolyline? {
        guard case .shown(let paths) = self else { return nil }
        return paths
    }

    var isLoading: Bool {
        guard case .loading = self else { return false }
        return true
    }

    var isShown: Bool { paths != nil }
}

private struct LargeArea {
    let rect: MKMapRect
    let trips: AreaTrips

    var title: String {
        "\(trips.tripCount.formatted()) trips · \(trips.pointCount.formatted(.number.notation(.compactName))) points"
    }
}

struct Toast: Identifiable {
    enum Kind {
        case noQueuedFiles, healthSynced, snoozed, snoozeFailed, uploadFailed, refreshFailed
    }

    let id = UUID()
    let kind: Kind
    let message: String

    static var noQueuedFiles: Toast { Toast(kind: .noQueuedFiles, message: "No files queued for upload.") }
    static func healthSynced(_ sampleCount: Int) -> Toast {
        Toast(kind: .healthSynced, message: "\(sampleCount) health samples synced")
    }
    static func snoozed(until wakeTime: String) -> Toast {
        Toast(kind: .snoozed, message: "Alerts snoozed until \(wakeTime)")
    }
    static func snoozeFailed(_ error: Error) -> Toast {
        Toast(kind: .snoozeFailed, message: "Snooze failed: \(error.localizedDescription)")
    }
    static func uploadFailed(_ error: Error) -> Toast { Toast(kind: .uploadFailed, message: error.localizedDescription) }
    static func refreshFailed(_ error: Error) -> Toast {
        let unreachable: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .timedOut]
        if let urlError = error as? URLError, unreachable.contains(urlError.code) {
            return Toast(kind: .refreshFailed, message: "Can't reach server")
        }
        return Toast(kind: .refreshFailed, message: error.localizedDescription)
    }

    var icon: String {
        switch kind {
        case .noQueuedFiles: "tray"
        case .healthSynced: "heart.fill"
        case .snoozed, .snoozeFailed: "moon.zzz.fill"
        case .uploadFailed: "arrow.up.circle"
        case .refreshFailed: "arrow.clockwise.circle"
        }
    }

    var isError: Bool {
        switch kind {
        case .uploadFailed, .snoozeFailed, .refreshFailed: true
        case .noQueuedFiles, .healthSynced, .snoozed: false
        }
    }

    var color: Color {
        switch kind {
        case .noQueuedFiles: .gray
        case .healthSynced, .snoozed: .green
        case .uploadFailed, .snoozeFailed: .red
        case .refreshFailed: .orange
        }
    }
}

private struct ToastRow: View {
    let toast: Toast

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            Image(systemName: toast.icon)
                .foregroundColor(toast.color)
            Text(toast.message)
                .font(.caption)
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(toast.color.opacity(0.3))
        .cornerRadius(6)
        .transition(.opacity)
    }
}

struct StatusMessage: View {
    let icon: String
    let message: String
    let color: Color
    
    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            if icon == "loading" {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: color))
                    .scaleEffect(0.8)
            } else {
                Image(systemName: icon)
                    .foregroundColor(color)
            }
            Text(message)
                .font(.caption)
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(color.opacity(0.3))
        .cornerRadius(6)
        .transition(.opacity)
    }
}

struct StatsRow: View {
    let title: String
    let value: String
    var showTrackingStatus: Bool = false
    var isTracking: Bool = false
    var rollsDigits: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(.white.opacity(0.7))
            HStack(spacing: 4) {
                Text(value)
                    .font(.callout)
                    .monospacedDigit()
                    .lineLimit(1)
                    .contentTransition(rollsDigits ? .numericText() : .identity)
                    .animation(rollsDigits ? Motion.fast : nil, value: value)
                if showTrackingStatus {
                    Image(systemName: isTracking ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(isTracking ? .green : .red)
                        .font(.caption)
                }
            }
        }
    }
}

// Remove commented out Preview
//#Preview {
//    ContentView()
//}
