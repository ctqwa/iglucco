// iGlucco - iOS/Mac CGM Monitor
// ViewModels/SettingsViewModel.swift
// User preferences and app configuration management

import Foundation
import Combine
import SwiftUI

/// ViewModel for the Settings screen.
/// Manages all user preferences: units, alerts, target ranges, theme, integrations.
@MainActor
final class SettingsViewModel: ObservableObject {
    // MARK: - Published State: Display

    @Published var unit: GlucoseUnit = .mgdL
    @Published var chartShowAuto: Bool = true
    @Published var chartShowRaw: Bool = false
    @Published var chartShowDelta: Bool = false
    @Published var themeMode: ThemeMode = .system
    @Published var targetLow: Float = 70
    @Published var targetHigh: Float = 180

    // MARK: - Published State: Alerts

    @Published var alertConfigs: [AlertConfig] = AlertConfig.defaults
    @Published var snoozeStates: [SnoozeState] = []
    @Published var globalAlertsEnabled: Bool = true

    // MARK: - Published State: Integrations

    @Published var nightscoutURL: String = ""
    @Published var nightscoutToken: String = ""
    @Published var nightscoutEnabled: Bool = false
    @Published var healthKitEnabled: Bool = false
    @Published var healthKitWriteEnabled: Bool = false

    // MARK: - Published State: Data

    @Published var readingCount: Int = 0
    @Published var sensorCount: Int = 0
    @Published var isExporting: Bool = false
    @Published var exportedFileURL: URL?
    @Published var showingExportSheet: Bool = false
    @Published var showingDeleteConfirm: Bool = false

    // MARK: - Published State: About

    let appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    let buildNumber: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"

    // MARK: - Dependencies

    private let repository: GlucoseRepository
    private let defaults = UserDefaults.standard
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(repository: GlucoseRepository) {
        self.repository = repository
        loadSettings()
        bindRepository()
        loadDataCounts()
    }

    private func bindRepository() {
        repository.$unit
            .receive(on: DispatchQueue.main)
            .assign(to: &$unit)

        repository.$chartShowAuto
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowAuto)

        repository.$chartShowRaw
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowRaw)

        repository.$chartShowDelta
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowDelta)

        repository.$targetLow
            .receive(on: DispatchQueue.main)
            .assign(to: &$targetLow)

        repository.$targetHigh
            .receive(on: DispatchQueue.main)
            .assign(to: &$targetHigh)
    }

    // MARK: - Settings Persistence

    private func loadSettings() {
        // Theme
        if let themeRaw = defaults.string(forKey: "theme_mode"),
           let theme = ThemeMode(rawValue: themeRaw) {
            themeMode = theme
        }

        // Alerts
        if let alertData = defaults.data(forKey: "alert_configs"),
           let configs = try? JSONDecoder().decode([AlertConfig].self, from: alertData) {
            alertConfigs = configs
        }
        globalAlertsEnabled = defaults.object(forKey: "global_alerts_enabled") as? Bool ?? true

        // Snooze states
        if let snoozeData = defaults.data(forKey: "snooze_states"),
           let states = try? JSONDecoder().decode([SnoozeState].self, from: snoozeData) {
            snoozeStates = states.filter { $0.isActive }
        }

        // Nightscout
        nightscoutURL = defaults.string(forKey: "nightscout_url") ?? ""
        nightscoutToken = defaults.string(forKey: "nightscout_token") ?? ""
        nightscoutEnabled = defaults.bool(forKey: "nightscout_enabled")

        // HealthKit
        healthKitEnabled = defaults.bool(forKey: "healthkit_enabled")
        healthKitWriteEnabled = defaults.bool(forKey: "healthkit_write_enabled")
    }

    private func saveAlertConfigs() {
        if let data = try? JSONEncoder().encode(alertConfigs) {
            defaults.set(data, forKey: "alert_configs")
        }
    }

    private func saveSnoozeStates() {
        let activeStates = snoozeStates.filter { $0.isActive }
        if let data = try? JSONEncoder().encode(activeStates) {
            defaults.set(data, forKey: "snooze_states")
        }
    }

    // MARK: - Public Actions: Display

    func setUnit(_ newUnit: GlucoseUnit) {
        repository.setUnit(newUnit)

        // Convert target range thresholds when switching units display
        // Note: repository stores in mg/dL internally, so this just updates display
    }

    func setChartShowAuto(_ enabled: Bool) {
        repository.setChartLine(auto: enabled)
    }

    func setChartShowRaw(_ enabled: Bool) {
        repository.setChartLine(raw: enabled)
    }

    func setChartShowDelta(_ enabled: Bool) {
        repository.setChartLine(delta: enabled)
    }

    func setTheme(_ theme: ThemeMode) {
        themeMode = theme
        defaults.set(theme.rawValue, forKey: "theme_mode")
    }

    func setTargetLow(_ value: Float) {
        // Store as mg/dL
        let mgdl = unit == .mmolL ? value * GlucoseUnit.conversionFactor : value
        repository.setTargetRange(low: mgdl, high: targetHigh)
    }

    func setTargetHigh(_ value: Float) {
        // Store as mg/dL
        let mgdl = unit == .mmolL ? value * GlucoseUnit.conversionFactor : value
        repository.setTargetRange(low: targetLow, high: mgdl)
    }

    // MARK: - Public Actions: Alerts

    func updateAlertConfig(_ config: AlertConfig) {
        if let index = alertConfigs.firstIndex(where: { $0.alertType == config.alertType }) {
            alertConfigs[index] = config
        }
        saveAlertConfigs()
    }

    func toggleAlert(_ alertType: AlertType, enabled: Bool) {
        if let index = alertConfigs.firstIndex(where: { $0.alertType == alertType }) {
            alertConfigs[index].enabled = enabled
        }
        saveAlertConfigs()
    }

    func setAlertThreshold(_ alertType: AlertType, threshold: Float) {
        if let index = alertConfigs.firstIndex(where: { $0.alertType == alertType }) {
            alertConfigs[index].threshold = threshold
        }
        saveAlertConfigs()
    }

    func setAlertSoundMode(_ alertType: AlertType, mode: AlertSoundMode) {
        if let index = alertConfigs.firstIndex(where: { $0.alertType == alertType }) {
            alertConfigs[index].soundMode = mode
        }
        saveAlertConfigs()
    }

    func toggleGlobalAlerts(_ enabled: Bool) {
        globalAlertsEnabled = enabled
        defaults.set(enabled, forKey: "global_alerts_enabled")
    }

    func snoozeAlert(_ alertType: AlertType, minutes: Int) {
        let state = SnoozeState(
            alertType: alertType,
            snoozedUntil: Date().addingTimeInterval(TimeInterval(minutes * 60))
        )
        // Replace existing snooze for same type
        snoozeStates.removeAll { $0.alertType == alertType }
        snoozeStates.append(state)
        saveSnoozeStates()
    }

    func unsnoozeAlert(_ alertType: AlertType) {
        snoozeStates.removeAll { $0.alertType == alertType }
        saveSnoozeStates()
    }

    func isAlertSnoozed(_ alertType: AlertType) -> Bool {
        snoozeStates.first { $0.alertType == alertType }?.isActive ?? false
    }

    // MARK: - Public Actions: Nightscout

    func setNightscoutURL(_ url: String) {
        nightscoutURL = url
        defaults.set(url, forKey: "nightscout_url")
    }

    func setNightscoutToken(_ token: String) {
        nightscoutToken = token
        defaults.set(token, forKey: "nightscout_token")
    }

    func toggleNightscout(_ enabled: Bool) {
        nightscoutEnabled = enabled
        defaults.set(enabled, forKey: "nightscout_enabled")
    }

    // MARK: - Public Actions: HealthKit

    func toggleHealthKit(_ enabled: Bool) {
        healthKitEnabled = enabled
        defaults.set(enabled, forKey: "healthkit_enabled")
    }

    func toggleHealthKitWrite(_ enabled: Bool) {
        healthKitWriteEnabled = enabled
        defaults.set(enabled, forKey: "healthkit_write_enabled")
    }

    // MARK: - Public Actions: Data Management

    func loadDataCounts() {
        readingCount = repository.getReadingCount()
        sensorCount = repository.activeSensors.count
    }

    func exportData() {
        isExporting = true

        let csv = repository.exportToCSV()
        let fileName = "iglucco_export_\(ISO8601DateFormatter().string(from: Date())).csv"

        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent(fileName)

        do {
            try csv.write(to: fileURL, atomically: true, encoding: .utf8)
            exportedFileURL = fileURL
            showingExportSheet = true
        } catch {
            print("Export failed: \(error)")
        }

        isExporting = false
    }

    func deleteAllData() {
        repository.deleteAllData()
        loadDataCounts()
    }

    // MARK: - Computed: Display Target Range in User Unit

    var targetLowDisplay: Float {
        unit.convert(targetLow)
    }

    var targetHighDisplay: Float {
        unit.convert(targetHigh)
    }

    var targetLowRange: ClosedRange<Float> {
        switch unit {
        case .mgdL: return 40...100
        case .mmolL: return 2.2...5.6
        }
    }

    var targetHighRange: ClosedRange<Float> {
        switch unit {
        case .mgdL: return 120...300
        case .mmolL: return 6.7...16.7
        }
    }
}
