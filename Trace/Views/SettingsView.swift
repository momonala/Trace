import MapKit
import SwiftUI

struct SettingsView: View {
    @Bindable private var fileManager = ServerAPIManager.shared
    @Bindable private var locationManager = LocationManager.shared
    @State private var healthSync = HealthSyncManager.shared
    @State private var homeMonitor = HomeMonitor.shared
    @State private var isSettingHome = false
    @State private var alert: SettingsAlert?
    @State private var isTestingAPI = false
    @State private var apiTokenDraft = ""
    @State private var hasAPIToken = APITokenStore.token != nil
    @State private var currentTime = Date()

    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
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
                            if seconds == 0 {
                                Text("Immediate").tag(seconds)
                            } else {
                                Text("\(Int(seconds))s").tag(seconds)
                            }
                        }
                    }
                    .pickerStyle(.menu)

                    LabeledContent("Home") {
                        if isSettingHome {
                            ProgressView()
                        } else {
                            homeMenu
                        }
                    }

                    if let home = homeMonitor.homeCoordinate {
                        homeMap(home)
                    }
                }

                Section("Map") {
                    Picker("Minimum Accuracy", selection: $locationManager.minimumAccuracy) {
                        ForEach(accuracyOptions, id: \.self) { meters in
                            Text("\(Int(meters))m").tag(meters)
                        }
                    }
                    .pickerStyle(.menu)

                    Picker("History Lookback", selection: $locationManager.lookbackDays) {
                        ForEach(lookbackOptions, id: \.self) { days in
                            let date = Calendar.current.date(byAdding: .day, value: -Int(days), to: Date())!
                            let dateStr = date.formatted(.dateTime.day().month(.abbreviated))
                            if days == 0 {
                                Text("Today").tag(days)
                            } else if days == 1 {
                                Text("1 day (\(dateStr))").tag(days)
                            } else {
                                Text("\(Int(days)) days (\(dateStr))").tag(days)
                            }
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("Sync") {
                    Toggle("Auto-Upload Files", isOn: $fileManager.isAutoUploadEnabled)
                        .help("Automatically attempts to upload files every minute when new files are created")

                    if let lastUpload = fileManager.lastUploadAttempt {
                        LabeledContent("Last Sent") { syncTimestamp(lastUpload) }
                    }

                    LabeledContent("Last Health Sync") {
                        if let lastSync = healthSync.lastSyncAt {
                            syncTimestamp(lastSync)
                        } else {
                            Text("Never")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Server") {
                    LabeledContent("URL") {
                        Text(fileManager.serverBaseURL)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    LabeledContent("API Token", value: hasAPIToken ? "Saved" : "Not set")

                    SecureField("Paste new API token", text: $apiTokenDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button("Save Token", action: saveAPIToken)
                        .disabled(apiTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(action: testAPI) {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isTestingAPI {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isTestingAPI)
                }

                Section {
                    LabeledContent("Version", value: appVersion)
                }
            }
            .navigationTitle("Settings")
            .alert(alert?.title ?? "", item: $alert) { _ in
                Button("OK", role: .cancel) { }
            } message: { alert in
                Text(alert.message)
            }
            .onReceive(timer) { _ in
                currentTime = Date()
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func syncTimestamp(_ date: Date) -> some View {
        HStack(spacing: 4) {
            Text(date.formatted(date: .numeric, time: .shortened))
                .foregroundStyle(.primary)
            Text("(\(timeSinceLastUpload(date)))")
        }
        .font(.system(.caption, design: .monospaced))
    }

    private func saveAPIToken() {
        if APITokenStore.save(apiTokenDraft) {
            PushManager.shared.register()
            apiTokenDraft = ""
            hasAPIToken = true
            alert = SettingsAlert(title: "API Token", message: "Token saved to the Keychain.")
        } else {
            hasAPIToken = false
            alert = SettingsAlert(title: "API Token", message: "Couldn't save the token to the Keychain.")
        }
    }

    private var homeMenu: some View {
        Menu {
            Button("Set current location as home", action: setHome)
            if homeMonitor.homeCoordinate != nil {
                Button("Unset", role: .destructive) {
                    Task { await homeMonitor.unsetHome() }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(homeMonitor.homeCoordinate == nil ? "Unset" : "Home set")
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
        }
    }

    private func homeMap(_ home: CLLocationCoordinate2D) -> some View {
        let region = MKCoordinateRegion(center: home, latitudinalMeters: 500, longitudinalMeters: 500)
        return Map(position: .constant(.region(region)), interactionModes: []) {
            MapCircle(center: home, radius: HomeMonitor.radius)
                .foregroundStyle(.blue.opacity(0.2))
                .stroke(.blue, lineWidth: 1)
            Marker("Home", systemImage: "house.fill", coordinate: home)
        }
        .frame(height: 180)
        .listRowInsets(EdgeInsets())
    }

    private func setHome() {
        isSettingHome = true

        Task {
            let isSet = await homeMonitor.setHomeToCurrentLocation()
            isSettingHome = false
            if !isSet {
                alert = SettingsAlert(title: "Home", message: "Couldn't get an accurate location.")
            }
        }
    }

    private func testAPI() {
        isTestingAPI = true

        Task {
            let message: String
            do {
                _ = try await ServerAPIManager.shared.fetchMotionStats()
                message = "Connected, and the server accepted the API token."
            } catch {
                message = "Connection failed: \(error.localizedDescription)"
            }

            isTestingAPI = false
            alert = SettingsAlert(title: "Connection Test", message: message)
        }
    }

    private func timeSinceLastUpload(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.day, .hour, .minute], from: date, to: currentTime)
        let days    = components.day ?? 0
        let hours   = components.hour ?? 0
        let minutes = components.minute ?? 0
        if days > 0 {
            return String(format: "%dd %02dh %02dm", days, hours, minutes)
        }
        return String(format: "%02dh %02dm", hours, minutes)
    }
}

private struct SettingsAlert {
    let title: String
    let message: String
}

#Preview {
    SettingsView()
}
