// iGlucco - iOS/Mac CGM Monitor
// Views/Settings/SettingsView.swift
// Settings screen with sub-screens: units, alerts, Nightscout, HealthKit, export, about

import SwiftUI

/// Main settings screen matching Android ExpressiveSettingsScreen navigation.
struct SettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        NavigationStack {
            List {
                // Display section
                Section("Display") {
                    // Unit picker
                    Picker("Glucose Unit", selection: Binding(
                        get: { viewModel.unit },
                        set: { viewModel.setUnit($0) }
                    )) {
                        ForEach(GlucoseUnit.allCases, id: \.self) { unit in
                            Text(unit.label).tag(unit)
                        }
                    }

                    // Theme
                    Picker("Theme", selection: Binding(
                        get: { viewModel.themeMode },
                        set: { viewModel.setTheme($0) }
                    )) {
                        ForEach(ThemeMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue.capitalized).tag(mode)
                        }
                    }
                }

                // Chart lines
                Section("Chart Lines") {
                    Toggle("Auto (Calibrated)", isOn: Binding(
                        get: { viewModel.chartShowAuto },
                        set: { viewModel.setChartShowAuto($0) }
                    ))

                    Toggle("Raw (Sensor)", isOn: Binding(
                        get: { viewModel.chartShowRaw },
                        set: { viewModel.setChartShowRaw($0) }
                    ))

                    Toggle("Calibration Delta", isOn: Binding(
                        get: { viewModel.chartShowDelta },
                        set: { viewModel.setChartShowDelta($0) }
                    ))
                }

                // Target range
                Section("Target Range") {
                    HStack {
                        Text("Low")
                        Spacer()
                        Text(viewModel.unit.format(viewModel.targetLowDisplay))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(viewModel.unit.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: Binding(
                            get: { viewModel.targetLowDisplay },
                            set: { viewModel.setTargetLow($0) }
                        ),
                        in: viewModel.targetLowRange,
                        step: viewModel.unit == .mmolL ? 0.1 : 1
                    )
                    .tint(.red)

                    HStack {
                        Text("High")
                        Spacer()
                        Text(viewModel.unit.format(viewModel.targetHighDisplay))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(viewModel.unit.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: Binding(
                            get: { viewModel.targetHighDisplay },
                            set: { viewModel.setTargetHigh($0) }
                        ),
                        in: viewModel.targetHighRange,
                        step: viewModel.unit == .mmolL ? 0.1 : 1
                    )
                    .tint(.orange)
                }

                // Alerts
                Section("Alerts") {
                    NavigationLink {
                        AlertSettingsView(viewModel: viewModel)
                    } label: {
                        Label("Alert Settings", systemImage: "bell.badge")
                    }

                    Toggle("Enable Alerts", isOn: Binding(
                        get: { viewModel.globalAlertsEnabled },
                        set: { viewModel.toggleGlobalAlerts($0) }
                    ))
                }

                // Integrations
                Section("Integrations") {
                    NavigationLink {
                        NightscoutSettingsView(viewModel: viewModel)
                    } label: {
                        Label("Nightscout", systemImage: "cloud")
                    }

                    NavigationLink {
                        HealthKitSettingsView(viewModel: viewModel)
                    } label: {
                        Label("HealthKit", systemImage: "heart.text.square")
                    }
                }

                // Data
                Section("Data") {
                    HStack {
                        Text("Readings")
                        Spacer()
                        Text("\(viewModel.readingCount)")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("Sensors")
                        Spacer()
                        Text("\(viewModel.sensorCount)")
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        viewModel.exportData()
                    } label: {
                        Label("Export Data (CSV)", systemImage: "square.and.arrow.up")
                    }
                    .disabled(viewModel.isExporting)

                    Button(role: .destructive) {
                        viewModel.showingDeleteConfirm = true
                    } label: {
                        Label("Delete All Data", systemImage: "trash")
                    }
                }

                // About
                Section("About") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("\(viewModel.appVersion) (\(viewModel.buildNumber))")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("App")
                        Spacer()
                        Text("iGlucco")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .alert("Delete All Data?", isPresented: $viewModel.showingDeleteConfirm) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) {
                    viewModel.deleteAllData()
                }
            } message: {
                Text("This will permanently delete all glucose readings, sensor data, and calibrations. This cannot be undone.")
            }
            .sheet(isPresented: $viewModel.showingExportSheet) {
                if let url = viewModel.exportedFileURL {
                    ShareSheet(items: [url])
                }
            }
            .onAppear {
                viewModel.loadDataCounts()
            }
        }
    }
}

// MARK: - Alert Settings Sub-Screen

struct AlertSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        List {
            ForEach(viewModel.alertConfigs) { config in
                Section {
                    Toggle(config.alertType.displayName, isOn: Binding(
                        get: { config.enabled },
                        set: { viewModel.toggleAlert(config.alertType, enabled: $0) }
                    ))

                    if config.alertType.isGlucoseAlert, let threshold = config.threshold {
                        HStack {
                            Text("Threshold")
                            Spacer()
                            Text(viewModel.unit.format(viewModel.unit.convert(threshold)))
                                .monospacedDigit()
                            Text(viewModel.unit.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Picker("Sound", selection: Binding(
                        get: { config.soundMode },
                        set: { viewModel.setAlertSoundMode(config.alertType, mode: $0) }
                    )) {
                        ForEach(AlertSoundMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    HStack {
                        Text("Snooze Duration")
                        Spacer()
                        Text("\(config.snoozeDurationMinutes) min")
                            .foregroundStyle(.secondary)
                    }

                    if viewModel.isAlertSnoozed(config.alertType) {
                        Button("Unsnooze") {
                            viewModel.unsnoozeAlert(config.alertType)
                        }
                        .foregroundStyle(.orange)
                    }
                } header: {
                    Label(config.alertType.displayName, systemImage: config.alertType.sfSymbol)
                }
            }
        }
        .navigationTitle("Alert Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Nightscout Settings Sub-Screen

struct NightscoutSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        List {
            Section("Connection") {
                Toggle("Enable Nightscout Sync", isOn: Binding(
                    get: { viewModel.nightscoutEnabled },
                    set: { viewModel.toggleNightscout($0) }
                ))

                TextField("Nightscout URL", text: Binding(
                    get: { viewModel.nightscoutURL },
                    set: { viewModel.setNightscoutURL($0) }
                ))
                .textContentType(.URL)
                #if os(iOS)
                .autocapitalization(.none)
                #endif
                .disableAutocorrection(true)

                SecureField("API Token / Secret", text: Binding(
                    get: { viewModel.nightscoutToken },
                    set: { viewModel.setNightscoutToken($0) }
                ))
            }

            Section {
                Text("Enter your Nightscout site URL (e.g., https://mysite.herokuapp.com) and your API secret or token. Glucose readings will be uploaded automatically when sync is enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Nightscout")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - HealthKit Settings Sub-Screen

struct HealthKitSettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        List {
            Section {
                Toggle("Read from HealthKit", isOn: Binding(
                    get: { viewModel.healthKitEnabled },
                    set: { viewModel.toggleHealthKit($0) }
                ))

                Toggle("Write to HealthKit", isOn: Binding(
                    get: { viewModel.healthKitWriteEnabled },
                    set: { viewModel.toggleHealthKitWrite($0) }
                ))
            }

            Section {
                Text("When enabled, iGlucco can read and write blood glucose data from/to Apple Health. You will be asked to authorize access when you first enable these options.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("HealthKit")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - Share Sheet (UIKit bridge)

#if os(iOS)
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#else
struct ShareSheet: View {
    let items: [Any]

    var body: some View {
        Text("Export complete. File saved to temporary directory.")
            .padding()
    }
}
#endif

#Preview {
    let repo = GlucoseRepository()
    let vm = SettingsViewModel(repository: repo)
    SettingsView(viewModel: vm)
}
