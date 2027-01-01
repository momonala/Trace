import MapKit
import SwiftUI

struct SettingsView: View {
    @Bindable private var serverManager = ServerAPIManager.shared
    @Bindable private var locationManager = LocationManager.shared
    @State private var healthSync = HealthSyncManager.shared

    private let accuracyOptions = [5.0, 10.0, 20.0, 50.0, 80.0, 100.0, 150.0, 200.0, 250.0, 350.0, 500.0, 1000.0]
    private let lookbackOptions = [0.0, 1.0, 2.0, 3.0, 7.0, 14.0, 30.0, 60.0, 90.0, 180.0, 365.0]
    private let motionDurationOptions = [0.0, 1.0, 2.0, 3.0, 5.0, 10.0, 20.0, 30.0, 45.0, 60.0]

    private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String

    var body: some View {
        NavigationStack {
            Form {
                Section("Location") {
                    Picker("Required Motion Duration", selection: $locationManager.requiredMotionSeconds) {
                        ForEach(motionDurationOptions, id: \.self) { seconds in
                            Text(seconds == 0 ? "Immediate" : "\(Int(seconds))s").tag(seconds)
                        }
                    }
                }

                Section {
                    HomeRow()
                }

                Section("Map") {
                    Picker("Accuracy Limit", selection: $locationManager.minimumAccuracy) {
                        ForEach(accuracyOptions, id: \.self) { meters in
                            Text("\(Int(meters))m").tag(meters)
                        }
                    }

                    Picker("History Lookback", selection: $locationManager.lookbackDays) {
                        ForEach(lookbackOptions, id: \.self) { days in
                            Text(lookbackLabel(days)).tag(days)
                        }
                    }
                }

                Section("Server") {
                    LabeledContent("Host", value: URL(string: serverManager.serverBaseURL)?.host() ?? "")
                    APITokenRow()
                    Toggle("Auto-Upload Files", isOn: $serverManager.isAutoUploadEnabled)
                    syncRow("Last Upload", serverManager.lastUploadAttempt)
                    syncRow("Last Health Sync", healthSync.lastSyncAt)
                }

                Section {
                    LabeledContent("Version", value: appVersion)
                }
            }
            .navigationTitle("Settings")
        }
        .environment(\.colorScheme, .dark)
    }

    private func lookbackLabel(_ days: Double) -> String {
        guard days > 0 else { return "Today" }
        let date = Calendar.current.date(byAdding: .day, value: -Int(days), to: Date())!
        let unit = days == 1 ? "day" : "days"
        return "\(Int(days)) \(unit) (\(date.formatted(.dateTime.day().month(.abbreviated))))"
    }

    private func syncRow(_ title: String, _ date: Date?) -> some View {
        LabeledContent(title) {
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(date.map { "\(clockTime($0)) · \(age(of: $0))" } ?? "Never")
            }
        }
    }

    private func clockTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    private func age(of date: Date) -> String {
        guard Date().timeIntervalSince(date) >= 60 else { return "Now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

private struct APITokenRow: View {
    private enum Status {
        case notSet, checking, connected, rejected, unreachable, notSaved

        var title: String {
            switch self {
            case .notSet: "Not set"
            case .checking: "Checking"
            case .connected: "Connected"
            case .rejected: "Rejected"
            case .unreachable: "Unreachable"
            case .notSaved: "Not saved"
            }
        }

        var icon: String? {
            switch self {
            case .notSet, .checking: nil
            case .connected: "checkmark.circle"
            case .rejected, .notSaved: "exclamationmark.triangle"
            case .unreachable: "wifi.slash"
            }
        }

        var color: Color {
            switch self {
            case .notSet, .checking: .secondary
            case .connected: .green
            case .rejected, .notSaved: .red
            case .unreachable: .orange
            }
        }
    }

    @State private var status = Status.notSet

    var body: some View {
        HStack {
            Button {
                Task { await checkSavedToken() }
            } label: {
                HStack {
                    Text("Token")
                        .foregroundStyle(.primary)
                    Spacer()
                    statusLabel
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in
                    await use(strings.first ?? "")
                }
            }
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        }
        .disabled(status == .checking)
        .task { await checkSavedToken() }
    }

    private var statusLabel: some View {
        HStack(spacing: 4) {
            if status == .checking {
                ProgressView()
            } else if let icon = status.icon {
                Image(systemName: icon)
            }
            Text(status.title)
        }
        .font(.subheadline)
        .foregroundStyle(status.color)
    }

    private func checkSavedToken() async {
        guard let token = APITokenStore.token else {
            status = .notSet
            return
        }
        await check(token)
    }

    private func use(_ pasted: String) async {
        let token = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, await check(token) == .accepted else { return }
        guard APITokenStore.save(token) else {
            status = .notSaved
            return
        }
        PushManager.shared.register()
    }

    @discardableResult
    private func check(_ token: String) async -> APITokenCheck {
        status = .checking
        let result = await ServerAPIManager.shared.checkAPIToken(token)
        status = switch result {
        case .accepted: .connected
        case .rejected: .rejected
        case .unreachable: .unreachable
        }
        return result
    }
}

private struct HomeRow: View {
    @State private var homeMonitor = HomeMonitor.shared
    @State private var isLocating = false
    @State private var hasNoFix = false

    var body: some View {
        if let home = homeMonitor.homeCoordinate {
            map(home)
        } else {
            LabeledContent("Home") {
                if isLocating {
                    ProgressView()
                } else {
                    HStack {
                        if hasNoFix {
                            Text("No fix")
                        }
                        Button("Set here", systemImage: "mappin.and.ellipse", action: setHome)
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private func map(_ home: CLLocationCoordinate2D) -> some View {
        let region = MKCoordinateRegion(center: home, latitudinalMeters: 500, longitudinalMeters: 500)
        return Map(position: .constant(.region(region)), interactionModes: []) {
            MapCircle(center: home, radius: HomeMonitor.radius)
                .foregroundStyle(.blue.opacity(0.2))
                .stroke(.blue, lineWidth: 1)
            Marker("Home", systemImage: "house.fill", coordinate: home)
        }
        .frame(height: 180)
        .overlay(alignment: .topTrailing) { menu }
        .overlay(alignment: .bottomLeading) {
            if hasNoFix {
                Text("No fix")
                    .font(.subheadline)
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
            }
        }
        .listRowInsets(EdgeInsets())
    }

    private var menu: some View {
        Menu {
            Button("Move to current location", systemImage: "location", action: setHome)
            Button("Remove", systemImage: "trash", role: .destructive) {
                Task { await homeMonitor.unsetHome() }
            }
        } label: {
            Group {
                if isLocating {
                    ProgressView()
                } else {
                    Image(systemName: "ellipsis")
                }
            }
            .frame(width: 36, height: 36)
            .background(.regularMaterial, in: Circle())
            .padding(8)
        }
        .buttonStyle(.borderless)
        .disabled(isLocating)
        .accessibilityLabel("Home options")
    }

    private func setHome() {
        isLocating = true
        hasNoFix = false

        Task {
            hasNoFix = !(await homeMonitor.setHomeToCurrentLocation())
            isLocating = false
        }
    }
}

#Preview {
    SettingsView()
}
