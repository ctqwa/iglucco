// iGlucco - iOS/Mac CGM Monitor
// ViewModels/DashboardViewModel.swift
// Main dashboard state management — mirrors Android DashboardViewModel

import Foundation
import Combine
import SwiftUI

extension Notification.Name {
    static let dashboardPrimaryDisplayModeChanged = Notification.Name("dashboardPrimaryDisplayModeChanged")
}

enum DashboardPrimaryDisplayMode: String, CaseIterable {
    case auto
    case raw
    case sensor

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .raw: return "Raw"
        case .sensor: return "Sensor"
        }
    }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .raw: return "Raw"
        case .sensor: return "Sensor"
        }
    }
}

/// Central ViewModel for the Dashboard screen.
/// Manages current glucose display, chart data, trend info, sensor status, and alert state.
/// Equivalent to Android DashboardViewModel.kt
@MainActor
final class DashboardViewModel: ObservableObject {
    // MARK: - Published State: Current Reading

    @Published var currentGlucose: String = "--"
    @Published var secondaryGlucose: String = ""     // Secondary value (for combo modes: auto+raw, raw+auto)
    @Published var secondaryLabel: String = ""        // "Raw" or "Auto" label for the secondary value
    @Published var primaryDisplayMode: DashboardPrimaryDisplayMode = .auto
    @Published var currentUnit: String = "mg/dL"
    @Published var currentTrend: GlucoseTrend = .notDetermined
    @Published var currentRate: Float = 0
    @Published var currentRateString: String = ""
    @Published var glucoseRange: GlucoseRange = .inRange
    @Published var lastReadingTime: Date?
    @Published var timeSinceLastReading: String = ""
    @Published var isStale: Bool = false  // No reading in >5 min

    // MARK: - Published State: Chart

    @Published var chartData: [GlucosePoint] = []
    @Published var selectedTimeRange: TimeRange = .h3
    @Published var isLoadingChart: Bool = false

    // MARK: - Published State: Sensor Info

    @Published var sensorName: String = "No Sensor"
    @Published var sensorStatus: SensorStatus = .unknown
    @Published var sensorType: SensorType?
    @Published var sensorDaysRemaining: Int = 0
    @Published var sensorProgress: Float = 0
    @Published var sensorDaysDisplay: String = ""
    @Published var activeSensorCount: Int = 0
    @Published var recentReadings: [GlucosePoint] = []
    @Published var fullHistoryReadings: [GlucosePoint] = []

    // MARK: - Published State: Settings

    @Published var unit: GlucoseUnit = .mgdL
    @Published var targetLow: Float = 70
    @Published var targetHigh: Float = 180
    @Published var chartShowAuto: Bool = true
    @Published var chartShowRaw: Bool = false
    @Published var chartShowDelta: Bool = false
    @Published var themeMode: ThemeMode = .system

    // MARK: - Published State: Alerts

    @Published var activeAlerts: [ActiveAlert] = []
    @Published var hasActiveAlert: Bool = false

    // MARK: - Published State: Connection

    @Published var connectionState: BLEConnectionState = .disconnected
    @Published var isBluetoothAvailable: Bool = false

    // MARK: - Loading

    @Published var isLoading: Bool = true

    // MARK: - Dependencies

    private let repository: GlucoseRepository
    private let bleManager: BLEManager
    private var cancellables = Set<AnyCancellable>()
    private var refreshTimer: Timer?
    private var stalenessTimer: Timer?
    private let defaults = UserDefaults.standard

    // MARK: - Init

    init(repository: GlucoseRepository, bleManager: BLEManager) {
        self.repository = repository
        self.bleManager = bleManager

        loadSettings()
        bindRepository()
        bindBLEManager()
        startTimers()
        refreshData()
    }

    deinit {
        refreshTimer?.invalidate()
        stalenessTimer?.invalidate()
    }

    // MARK: - Data Binding

    private func bindRepository() {
        // Current reading
        repository.$currentReading
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reading in
                self?.updateCurrentReading(reading)
                self?.refreshRecentReadings()
            }
            .store(in: &cancellables)

        // History for chart
        repository.$glucoseHistory
            .receive(on: DispatchQueue.main)
            .sink { [weak self] history in
                self?.updateChartData(history)
            }
            .store(in: &cancellables)

        // Active sensors
        repository.$activeSensors
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sensors in
                self?.updateSensorInfo(sensors)
                self?.refreshRecentReadings()
            }
            .store(in: &cancellables)

        // Unit changes
        repository.$unit
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newUnit in
                self?.unit = newUnit
                self?.currentUnit = newUnit.label
                // Re-derive display values
                if let reading = self?.repository.currentReading {
                    self?.updateCurrentReading(reading)
                }
                self?.refreshRecentReadings()
            }
            .store(in: &cancellables)

        // Target range
        repository.$targetLow
            .receive(on: DispatchQueue.main)
            .assign(to: &$targetLow)

        repository.$targetHigh
            .receive(on: DispatchQueue.main)
            .assign(to: &$targetHigh)

        // Chart line toggles
        repository.$chartShowAuto
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowAuto)

        repository.$chartShowRaw
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowRaw)

        repository.$chartShowDelta
            .receive(on: DispatchQueue.main)
            .assign(to: &$chartShowDelta)

        NotificationCenter.default.publisher(for: .dashboardPrimaryDisplayModeChanged)
            .compactMap { $0.object as? String }
            .compactMap(DashboardPrimaryDisplayMode.init(rawValue:))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                self?.primaryDisplayMode = mode
                if let reading = self?.repository.currentReading {
                    self?.updateCurrentReading(reading)
                }
                self?.refreshRecentReadings()
            }
            .store(in: &cancellables)

    }

    private func bindBLEManager() {
        bleManager.$connectionState
            .receive(on: DispatchQueue.main)
            .assign(to: &$connectionState)

        bleManager.$isBluetoothAvailable
            .receive(on: DispatchQueue.main)
            .assign(to: &$isBluetoothAvailable)

        // NOTE: BLE → repository wiring is done in iGluccoApp.wireServices()
        // to avoid duplicate storage and to also trigger alerts/Nightscout/HealthKit.
    }

    // MARK: - Timers

    private func startTimers() {
        // Refresh chart data periodically (every 30s, matching Android 3s polling
        // but we don't need to poll as frequently since we get BLE push notifications)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshChartData()
                self?.updateStaleness()
            }
        }

        // Update "time since" display every 10s
        stalenessTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateStaleness()
            }
        }
    }

    // MARK: - Update Methods

    private func updateCurrentReading(_ reading: GlucosePoint?) {
        guard let reading = reading else {
            currentGlucose = "--"
            secondaryGlucose = ""
            secondaryLabel = ""
            currentTrend = .notDetermined
            currentRate = 0
            currentRateString = ""
            glucoseRange = .inRange
            lastReadingTime = nil
            isStale = true
            isLoading = false
            return
        }

        let displayValue = primaryDisplayValue(for: reading)

        currentGlucose = unit.format(displayValue)
        currentUnit = unit.label
        lastReadingTime = reading.timestamp

        let secondary = secondaryDisplay(for: reading)
        secondaryGlucose = secondary?.value ?? ""
        secondaryLabel = secondary?.label ?? ""

        // Trend
        if let rate = reading.rate {
            currentRate = rate
            currentTrend = GlucoseTrend.from(rate: unit == .mmolL ? rate * GlucoseUnit.conversionFactor : rate)
            let rateSign = rate >= 0 ? "+" : ""
            currentRateString = "\(rateSign)\(unit.format(abs(rate)))/min"
        } else {
            currentRate = 0
            currentTrend = .notDetermined
            currentRateString = ""
        }

        // Range classification (always in display unit)
        let lowThreshold = unit.convert(targetLow)
        let highThreshold = unit.convert(targetHigh)
        glucoseRange = GlucoseRange.classify(value: displayValue, low: lowThreshold, high: highThreshold)

        updateStaleness()
        evaluateAlerts(value: displayValue, rate: reading.rate)

        isLoading = false
    }

    private func updateChartData(_ history: [GlucosePoint]) {
        let cutoff = Date().addingTimeInterval(-selectedTimeRange.timeInterval)
        chartData = history.filter { $0.timestamp >= cutoff }
        isLoadingChart = false
    }

    private func updateSensorInfo(_ sensors: [SensorInfo]) {
        activeSensorCount = sensors.count

        if let active = sensors.first(where: { $0.isActive }) {
            sensorName = "\(active.type.displayName) (\(active.serial.suffix(4)))"
            sensorStatus = active.status
            sensorType = active.type
            sensorDaysRemaining = active.daysRemaining
            sensorProgress = active.progress
            sensorDaysDisplay = active.daysDisplay
        } else if let first = sensors.first {
            sensorName = first.type.displayName
            sensorStatus = first.status
            sensorType = first.type
            sensorDaysRemaining = 0
            sensorProgress = 1.0
            sensorDaysDisplay = first.daysDisplay
        } else {
            sensorName = "No Sensor"
            sensorStatus = .unknown
            sensorType = nil
            sensorDaysRemaining = 0
            sensorProgress = 0
            sensorDaysDisplay = ""
        }
    }

    private func updateStaleness() {
        guard let lastTime = lastReadingTime else {
            timeSinceLastReading = "No data"
            isStale = true
            return
        }

        let elapsed = Date().timeIntervalSince(lastTime)

        if elapsed < 60 {
            timeSinceLastReading = "Just now"
        } else if elapsed < 3600 {
            let minutes = Int(elapsed / 60)
            timeSinceLastReading = "\(minutes)m ago"
        } else {
            let hours = Int(elapsed / 3600)
            let minutes = Int((elapsed.truncatingRemainder(dividingBy: 3600)) / 60)
            timeSinceLastReading = "\(hours)h \(minutes)m ago"
        }

        // Stale if >5 minutes without data
        isStale = elapsed > 300
    }

    // MARK: - Alert Evaluation

    private func evaluateAlerts(value: Float, rate: Float?) {
        var alerts: [ActiveAlert] = []

        let valueMgdl = unit == .mmolL ? value * GlucoseUnit.conversionFactor : value

        if valueMgdl < 55 {
            alerts.append(ActiveAlert(alertType: .urgentLow, glucoseValue: value,
                                      message: "Urgent Low: \(unit.format(value)) \(unit.label)"))
        } else if valueMgdl < targetLow {
            alerts.append(ActiveAlert(alertType: .low, glucoseValue: value,
                                      message: "Low: \(unit.format(value)) \(unit.label)"))
        }

        if valueMgdl > 250 {
            alerts.append(ActiveAlert(alertType: .urgentHigh, glucoseValue: value,
                                      message: "Urgent High: \(unit.format(value)) \(unit.label)"))
        } else if valueMgdl > targetHigh {
            alerts.append(ActiveAlert(alertType: .high, glucoseValue: value,
                                      message: "High: \(unit.format(value)) \(unit.label)"))
        }

        if let r = rate {
            let rateMgdl = unit == .mmolL ? r * GlucoseUnit.conversionFactor : r
            if rateMgdl > 3.0 {
                alerts.append(ActiveAlert(alertType: .risingFast, glucoseValue: value,
                                          message: "Rising Fast: \(currentRateString)"))
            } else if rateMgdl < -3.0 {
                alerts.append(ActiveAlert(alertType: .fallingFast, glucoseValue: value,
                                          message: "Falling Fast: \(currentRateString)"))
            }
        }

        if isStale && lastReadingTime != nil {
            alerts.append(ActiveAlert(alertType: .noRecentData,
                                      message: "No data for \(timeSinceLastReading)"))
        }

        activeAlerts = alerts.sorted { $0.alertType.priority > $1.alertType.priority }
        hasActiveAlert = !activeAlerts.isEmpty
    }

    // MARK: - Public Actions

    func refreshData() {
        isLoading = true
        repository.loadSensors()
        refreshChartData()
        refreshRecentReadings()
    }

    func refreshChartData() {
        isLoadingChart = true
        let since = Date().addingTimeInterval(-selectedTimeRange.timeInterval)
        repository.loadHistory(since: since)
    }

    func setTimeRange(_ range: TimeRange) {
        selectedTimeRange = range
        refreshChartData()
    }

    func setUnit(_ newUnit: GlucoseUnit) {
        repository.setUnit(newUnit)
    }

    func setTargetRange(low: Float, high: Float) {
        repository.setTargetRange(low: low, high: high)
    }

    func setChartLine(auto: Bool? = nil, raw: Bool? = nil, delta: Bool? = nil) {
        repository.setChartLine(auto: auto, raw: raw, delta: delta)
    }

    func setTheme(_ theme: ThemeMode) {
        themeMode = theme
        defaults.set(theme.rawValue, forKey: "theme_mode")
    }

    func switchSensor(to serial: String) {
        repository.switchSensor(to: serial)
        refreshData()
    }

    func setPrimaryDisplayMode(_ mode: DashboardPrimaryDisplayMode) {
        primaryDisplayMode = mode
        defaults.set(mode.rawValue, forKey: "dashboard_primary_display_mode")
        NotificationCenter.default.post(name: .dashboardPrimaryDisplayModeChanged, object: mode.rawValue)
        if let reading = repository.currentReading {
            updateCurrentReading(reading)
        }
        refreshRecentReadings()
    }

    func loadFullHistory() {
        fullHistoryReadings = repository.getHistory(since: .distantPast)
    }

    func readingValueText(_ reading: GlucosePoint) -> String {
        let primaryValue = primaryDisplayValue(for: reading)
        if chartShowAuto && chartShowRaw && reading.value > 0 && reading.rawValue > 0 {
            let first = unit.format(primaryValue)
            let secondValue = abs(primaryValue - reading.value) < 0.001 ? reading.rawValue : reading.value
            let second = unit.format(secondValue)
            return "\(first) / \(second)"
        }
        return unit.format(primaryValue)
    }

    func readingPrimaryValue(_ reading: GlucosePoint) -> Float {
        primaryDisplayValue(for: reading)
    }

    func readingSubtitle(_ reading: GlucosePoint) -> String {
        let pieces = [
            reading.timestamp.formatted(date: .omitted, time: .shortened),
            reading.rate.map { "\(($0 >= 0 ? "+" : "") + currentRateUnitText(abs($0)))/min" }
        ].compactMap { $0 }
        return pieces.joined(separator: "  •  ")
    }

    private func refreshRecentReadings() {
        recentReadings = repository.getRecentHistory(limit: 10)
    }

    // MARK: - Settings Persistence

    private func loadSettings() {
        if let themeRaw = defaults.string(forKey: "theme_mode"),
           let theme = ThemeMode(rawValue: themeRaw) {
            themeMode = theme
        }

        if let modeRaw = defaults.string(forKey: "dashboard_primary_display_mode"),
           let mode = DashboardPrimaryDisplayMode(rawValue: modeRaw) {
            primaryDisplayMode = mode
        }
    }

    private func resolvedPrimaryMode(for reading: GlucosePoint) -> DashboardPrimaryDisplayMode {
        switch primaryDisplayMode {
        case .auto:
            return .auto
        case .raw:
            return reading.rawValue > 0 ? .raw : .auto
        case .sensor:
            return reading.sensorGlucose > 0 ? .sensor : .auto
        }
    }

    private func primaryDisplayValue(for reading: GlucosePoint) -> Float {
        switch resolvedPrimaryMode(for: reading) {
        case .auto: return reading.value
        case .raw: return reading.rawValue
        case .sensor: return reading.sensorGlucose
        }
    }

    private func secondaryDisplay(for reading: GlucosePoint) -> (label: String, value: String)? {
        let primaryMode = resolvedPrimaryMode(for: reading)

        if chartShowAuto && chartShowRaw && reading.value > 0 && reading.rawValue > 0 {
            let secondaryValue = primaryMode == .raw ? reading.value : reading.rawValue
            let label = primaryMode == .raw ? "Auto" : "Raw"
            return (label, unit.format(secondaryValue))
        }

        if primaryMode != .raw && chartShowRaw && reading.rawValue > 0 {
            return ("Raw", unit.format(reading.rawValue))
        }

        if primaryMode != .sensor && chartShowDelta && reading.sensorGlucose > 0 {
            return ("Sensor", unit.format(reading.sensorGlucose))
        }

        if primaryMode != .auto && chartShowAuto && reading.value > 0 {
            return ("Auto", unit.format(reading.value))
        }

        return nil
    }

    private func currentRateUnitText(_ value: Float) -> String {
        unit.format(value)
    }

    // MARK: - Glucose Color

    /// Returns the appropriate color for the current glucose range.
    var glucoseColor: Color {
        switch glucoseRange {
        case .low: return .red
        case .inRange: return .green
        case .high: return .orange
        }
    }

    /// Returns color for a given glucose value (in display unit)
    func color(for value: Float) -> Color {
        let lowThreshold = unit.convert(targetLow)
        let highThreshold = unit.convert(targetHigh)
        switch GlucoseRange.classify(value: value, low: lowThreshold, high: highThreshold) {
        case .low: return .red
        case .inRange: return .green
        case .high: return .orange
        }
    }
}
