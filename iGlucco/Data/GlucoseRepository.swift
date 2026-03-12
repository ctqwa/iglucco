// iGlucco - iOS/Mac CGM Monitor
// Data/GlucoseRepository.swift
// Central data repository bridging BLE/NFC data, persistence, and UI

import Foundation
import SwiftData
import Combine

/// Central repository for glucose data management.
/// Equivalent to Android's GlucoseRepository + HistoryRepository.
@MainActor
final class GlucoseRepository: ObservableObject {
    // MARK: - Published State

    @Published var currentReading: GlucosePoint?
    @Published var glucoseHistory: [GlucosePoint] = []
    @Published var activeSensors: [SensorInfo] = []
    @Published var currentSensorSerial: String = ""
    @Published var unit: GlucoseUnit = .mgdL
    @Published var targetLow: Float = 70
    @Published var targetHigh: Float = 180
    @Published var chartShowAuto: Bool = true
    @Published var chartShowRaw: Bool = false
    @Published var chartShowDelta: Bool = false

    // MARK: - Private

    private let modelContext: ModelContext
    private var pollingTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    // Settings persistence
    private let defaults = UserDefaults.standard

    // MARK: - Init

    init(modelContainer: ModelContainer = GlucoseDatabase.shared) {
        self.modelContext = ModelContext(modelContainer)
        loadSettings()
        loadSensors()
        loadHistory()
    }

    deinit {
        pollingTimer?.invalidate()
    }

    // MARK: - Settings

    private func loadSettings() {
        if let unitRaw = defaults.object(forKey: "glucose_unit") as? Int,
           let u = GlucoseUnit(rawValue: unitRaw) {
            unit = u
        }
        targetLow = defaults.float(forKey: "target_low") > 0 ? defaults.float(forKey: "target_low") : 70
        targetHigh = defaults.float(forKey: "target_high") > 0 ? defaults.float(forKey: "target_high") : 180
        chartShowAuto = defaults.object(forKey: "chart_show_auto") as? Bool ?? true
        chartShowRaw = defaults.bool(forKey: "chart_show_raw")
        chartShowDelta = defaults.bool(forKey: "chart_show_delta")
    }

    func setUnit(_ newUnit: GlucoseUnit) {
        unit = newUnit
        defaults.set(newUnit.rawValue, forKey: "glucose_unit")
        // Re-convert all displayed values
        loadHistory()
    }

    func setTargetRange(low: Float, high: Float) {
        targetLow = low
        targetHigh = high
        defaults.set(low, forKey: "target_low")
        defaults.set(high, forKey: "target_high")
    }

    func setChartLine(auto: Bool? = nil, raw: Bool? = nil, delta: Bool? = nil) {
        if let auto = auto {
            chartShowAuto = auto
            defaults.set(auto, forKey: "chart_show_auto")
        }
        if let raw = raw {
            chartShowRaw = raw
            defaults.set(raw, forKey: "chart_show_raw")
        }
        if let delta = delta {
            chartShowDelta = delta
            defaults.set(delta, forKey: "chart_show_delta")
        }
    }

    // MARK: - Store Reading

    /// Store a new glucose reading from a sensor. Values must be in mg/dL.
    func storeReading(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String) {
        // Skip invalid readings
        guard value > 0 || rawValue > 0 else { return }

        let reading = PersistedGlucoseReading(
            timestamp: timestamp,
            sensorSerial: sensorSerial,
            value: value,
            rawValue: rawValue,
            rate: rate
        )

        modelContext.insert(reading)
        try? modelContext.save()

        // Update current reading
        let point = reading.toGlucosePoint(unit: unit)
        currentReading = point

        // Append to history if it's for the current sensor
        if sensorSerial == currentSensorSerial {
            glucoseHistory.append(point)
            // Keep sorted
            glucoseHistory.sort { $0.timestamp < $1.timestamp }
        }

        // Update sensor's last reading time
        updateSensorLastReading(serial: sensorSerial, date: timestamp)
    }

    /// Batch store readings (for backfill or import)
    func storeReadings(_ readings: [(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String)]) {
        for r in readings {
            // Skip invalid readings (same guard as storeReading single path)
            guard r.value > 0 || r.rawValue > 0 else { continue }

            let persisted = PersistedGlucoseReading(
                timestamp: r.timestamp,
                sensorSerial: r.sensorSerial,
                value: r.value,
                rawValue: r.rawValue,
                rate: r.rate
            )
            modelContext.insert(persisted)
        }
        try? modelContext.save()
        loadHistory()
    }

    // MARK: - Load History

    func loadHistory(since: Date? = nil) {
        let serial = currentSensorSerial
        guard !serial.isEmpty else {
            glucoseHistory = []
            return
        }

        let startDate = since ?? Date.distantPast
        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial && reading.timestamp >= startDate
        }
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )

        do {
            let readings = try modelContext.fetch(descriptor)
            glucoseHistory = readings.map { $0.toGlucosePoint(unit: unit) }
        } catch {
            print("Failed to load history: \(error)")
            glucoseHistory = []
        }
    }

    func getHistory(since: Date, for serial: String? = nil) -> [GlucosePoint] {
        let targetSerial = serial ?? currentSensorSerial
        guard !targetSerial.isEmpty else { return [] }

        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == targetSerial && reading.timestamp >= since
        }
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )

        do {
            let readings = try modelContext.fetch(descriptor)
            return readings.map { $0.toGlucosePoint(unit: unit) }
        } catch {
            return []
        }
    }

    /// Get all history across all sensors (for export)
    func getAllHistory() -> [GlucosePoint] {
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )
        do {
            let readings = try modelContext.fetch(descriptor)
            return readings.map { $0.toGlucosePoint(unit: unit) }
        } catch {
            return []
        }
    }

    func getReadingCount() -> Int {
        let descriptor = FetchDescriptor<PersistedGlucoseReading>()
        return (try? modelContext.fetchCount(descriptor)) ?? 0
    }

    /// Count readings for a specific sensor serial.
    func getReadingCount(for serial: String) -> Int {
        guard !serial.isEmpty else { return 0 }
        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(predicate: predicate)
        return (try? modelContext.fetchCount(descriptor)) ?? 0
    }

    // MARK: - Sensor Management

    func loadSensors() {
        let descriptor = FetchDescriptor<PersistedSensor>(
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        do {
            let sensors = try modelContext.fetch(descriptor)
            activeSensors = sensors.map { $0.toSensorInfo() }
            // Set current sensor to most recent active
            if let active = sensors.first(where: { $0.sensorStatus.isUsable }) {
                currentSensorSerial = active.serial
            }
        } catch {
            activeSensors = []
        }
    }

    func addSensor(_ info: SensorInfo) {
        // Upsert: check for existing sensor with the same serial
        let serial = info.serial
        let predicate = #Predicate<PersistedSensor> { $0.serial == serial }
        let descriptor = FetchDescriptor<PersistedSensor>(predicate: predicate)

        if let existing = try? modelContext.fetch(descriptor).first {
            // Update mutable fields
            existing.sensorStatus = info.status
            existing.batteryLevel = info.batteryLevel
            // Update start date if the new info has a verified date and the existing one doesn't,
            // or if the existing date is unverified (was set from Date() at connect time).
            if info.startDateVerified && !existing.startDateVerified {
                dlog("[GlucoseRepository] addSensor UPSERT: serial=\(serial), UPDATING startDate from \(existing.startDate) (unverified) to \(info.startDate) (verified)")
                existing.startDate = info.startDate
                existing.startDateVerified = true
                // Recalculate expected end date based on the verified start
                existing.expectedEndDate = info.expectedEndDate
            } else {
                dlog("[GlucoseRepository] addSensor UPSERT: serial=\(serial), preserved startDate=\(existing.startDate), status=\(info.status)")
            }
        } else {
            // New sensor — insert with the provided dates
            let persisted = PersistedSensor(
                serial: info.serial,
                type: info.type,
                status: info.status,
                startDate: info.startDate,
                expectedEndDate: info.expectedEndDate,
                startDateVerified: info.startDateVerified
            )
            modelContext.insert(persisted)
            dlog("[GlucoseRepository] addSensor INSERT: serial=\(serial), startDate=\(info.startDate), type=\(info.type), verified=\(info.startDateVerified)")

            // Clean up stale entries that used the full BLE device name as serial
            // (e.g., "AiDEX X-22222689WH" instead of bare "22222689WH").
            // These were created by a bug in the broadcast scanning path.
            let allDescriptor = FetchDescriptor<PersistedSensor>()
            if let allSensors = try? modelContext.fetch(allDescriptor) {
                for sensor in allSensors where sensor.serial != serial && sensor.serial.hasSuffix("-\(serial)") {
                    dlog("[GlucoseRepository] Removing stale prefixed sensor entry: \(sensor.serial)")
                    modelContext.delete(sensor)
                }
            }
        }

        try? modelContext.save()
        currentSensorSerial = info.serial
        loadSensors()
        loadHistory()  // Reload history for the (possibly new) current sensor
    }

    func removeSensor(serial: String) {
        let predicate = #Predicate<PersistedSensor> { $0.serial == serial }
        let descriptor = FetchDescriptor<PersistedSensor>(predicate: predicate)
        if let sensor = try? modelContext.fetch(descriptor).first {
            modelContext.delete(sensor)
            try? modelContext.save()
        }
        loadSensors()
    }

    func switchSensor(to serial: String) {
        currentSensorSerial = serial
        defaults.set(serial, forKey: "current_sensor_serial")
        loadHistory()
    }

    /// Deactivate a sensor by setting its status to `.expired`.
    /// Called when the user forgets/unbonds a sensor, so it no longer appears as "Active".
    func deactivateSensor(serial: String) {
        guard !serial.isEmpty else { return }
        let predicate = #Predicate<PersistedSensor> { $0.serial == serial }
        let descriptor = FetchDescriptor<PersistedSensor>(predicate: predicate)
        if let sensor = try? modelContext.fetch(descriptor).first {
            sensor.sensorStatus = .expired
            try? modelContext.save()
            dlog("[GlucoseRepository] Deactivated sensor \(serial) → status=expired")
            loadSensors()
        }
    }

    /// Look up a persisted sensor by serial. Returns its SensorInfo if found.
    func lookupSensor(serial: String) -> SensorInfo? {
        let predicate = #Predicate<PersistedSensor> { $0.serial == serial }
        let descriptor = FetchDescriptor<PersistedSensor>(predicate: predicate)
        return (try? modelContext.fetch(descriptor).first)?.toSensorInfo()
    }

    private func updateSensorLastReading(serial: String, date: Date) {
        let predicate = #Predicate<PersistedSensor> { $0.serial == serial }
        let descriptor = FetchDescriptor<PersistedSensor>(predicate: predicate)
        if let sensor = try? modelContext.fetch(descriptor).first {
            sensor.lastReading = date
            try? modelContext.save()
        }
    }

    // MARK: - Calibration

    func storeCalibration(timestamp: Date, sensorSerial: String, sensorValueAuto: Float,
                          sensorValueRaw: Float, referenceValue: Float, notes: String? = nil) {
        let cal = PersistedCalibration(
            timestamp: timestamp,
            sensorSerial: sensorSerial,
            sensorValueAuto: sensorValueAuto,
            sensorValueRaw: sensorValueRaw,
            referenceValue: referenceValue,
            notes: notes
        )
        modelContext.insert(cal)
        try? modelContext.save()
    }

    func getCalibrations(for serial: String? = nil) -> [PersistedCalibration] {
        let targetSerial = serial ?? currentSensorSerial
        guard !targetSerial.isEmpty else { return [] }

        let predicate = #Predicate<PersistedCalibration> { $0.sensorSerial == targetSerial }
        let descriptor = FetchDescriptor<PersistedCalibration>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    func deleteCalibration(_ calibration: PersistedCalibration) {
        modelContext.delete(calibration)
        try? modelContext.save()
    }

    // MARK: - Export

    func exportToCSV() -> String {
        let history = getAllHistory()
        var csv = "timestamp,value_mgdl,raw_mgdl,rate,sensor_serial\n"
        let formatter = ISO8601DateFormatter()
        for point in history {
            let ts = formatter.string(from: point.timestamp)
            let val = String(format: "%.1f", point.value)
            let raw = String(format: "%.1f", point.rawValue)
            let rate = point.rate.map { String(format: "%.2f", $0) } ?? ""
            csv += "\(ts),\(val),\(raw),\(rate),\(point.sensorSerial)\n"
        }
        return csv
    }

    // MARK: - Cleanup

    func deleteAllData() {
        try? modelContext.delete(model: PersistedGlucoseReading.self)
        try? modelContext.delete(model: PersistedSensor.self)
        try? modelContext.delete(model: PersistedCalibration.self)
        try? modelContext.save()

        // Clear BLE-related UserDefaults keys so auto-reconnect doesn't fire
        defaults.removeObject(forKey: "last_sensor_serial")
        defaults.removeObject(forKey: "last_peripheral_uuid")
        defaults.removeObject(forKey: "last_sensor_type")
        defaults.removeObject(forKey: "current_sensor_serial")

        // Clear any persisted AiDex IV candidates
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix("aidex_iv_candidates_") {
            defaults.removeObject(forKey: key)
        }

        currentReading = nil
        glucoseHistory = []
        activeSensors = []
        currentSensorSerial = ""
    }

    /// One-time migration: purge all glucose readings that have corrupt rawValues
    /// from the old u16 brief history parser. Resets incremental fetch offsets so
    /// history gets re-fetched with the corrected u8 parser on next connection.
    ///
    /// Only runs once — sets `aidex_brief_u8_migration_done` flag in UserDefaults.
    func migrateCorruptBriefHistoryIfNeeded() {
        let migrationKey = "aidex_brief_u8_migration_done"
        guard !defaults.bool(forKey: migrationKey) else { return }

        // Delete all readings — we can't tell which rawValues are corrupt vs valid
        // because the old u16 parser produced values that overlap with the valid range
        // (e.g., byte[1]=0x01 → ~62 mg/dL which looks plausible but is wrong).
        // The sensor will re-fetch all history with correct parsing on next connection.
        let readingCount: Int
        do {
            let descriptor = FetchDescriptor<PersistedGlucoseReading>()
            readingCount = try modelContext.fetchCount(descriptor)
        } catch {
            readingCount = -1
        }

        if readingCount > 0 {
            try? modelContext.delete(model: PersistedGlucoseReading.self)
            try? modelContext.save()

            // Reset incremental fetch offsets so history re-fetches from the beginning
            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration: deleted \(readingCount) readings with corrupt rawValues from old u16 parser. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }
}
