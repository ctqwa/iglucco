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
        // Chart modes loaded per-sensor; start with defaults until a sensor is set
        chartShowAuto = true
        chartShowRaw = false
        chartShowDelta = false
    }

    /// Reload chart mode preferences for the given sensor serial.
    /// Uses per-sensor UserDefaults keys: `chart_show_auto_<serial>`, etc.
    /// Defaults: auto=true, raw=false, delta=false for sensors without saved prefs.
    private func loadChartModesForSensor(_ serial: String) {
        guard !serial.isEmpty else {
            chartShowAuto = true
            chartShowRaw = false
            chartShowDelta = false
            return
        }
        chartShowAuto = defaults.object(forKey: "chart_show_auto_\(serial)") as? Bool ?? true
        chartShowRaw = defaults.bool(forKey: "chart_show_raw_\(serial)")
        chartShowDelta = defaults.bool(forKey: "chart_show_delta_\(serial)")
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
        let serial = currentSensorSerial
        let suffix = serial.isEmpty ? "" : "_\(serial)"
        if let auto = auto {
            chartShowAuto = auto
            defaults.set(auto, forKey: "chart_show_auto\(suffix)")
        }
        if let raw = raw {
            chartShowRaw = raw
            defaults.set(raw, forKey: "chart_show_raw\(suffix)")
        }
        if let delta = delta {
            chartShowDelta = delta
            defaults.set(delta, forKey: "chart_show_delta\(suffix)")
        }
    }

    // MARK: - Store Reading

    /// Store a new glucose reading from a sensor. Values must be in mg/dL.
    func storeReading(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String, rawI1: Float = 0, rawI2: Float = 0, sensorGlucose: Float = 0) {
        // Skip invalid readings
        guard value > 0 || rawValue > 0 else { return }

        let reading = PersistedGlucoseReading(
            timestamp: timestamp,
            sensorSerial: sensorSerial,
            value: value,
            rawValue: rawValue,
            rate: rate,
            rawI1: rawI1,
            rawI2: rawI2,
            sensorGlucose: sensorGlucose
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
    func storeReadings(_ readings: [(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String, rawI1: Float, rawI2: Float, sensorGlucose: Float)]) {
        for r in readings {
            // Skip invalid readings (same guard as storeReading single path)
            guard r.value > 0 || r.rawValue > 0 else { continue }

            let persisted = PersistedGlucoseReading(
                timestamp: r.timestamp,
                sensorSerial: r.sensorSerial,
                value: r.value,
                rawValue: r.rawValue,
                rate: r.rate,
                rawI1: r.rawI1,
                rawI2: r.rawI2,
                sensorGlucose: r.sensorGlucose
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
                loadChartModesForSensor(active.serial)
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
            let startDelta = abs(existing.startDate.timeIntervalSince(info.startDate))
            let endDelta = abs(existing.expectedEndDate.timeIntervalSince(info.expectedEndDate))
            let shouldUpdateDates = info.startDateVerified && (
                !existing.startDateVerified || startDelta > 60 || endDelta > 60
            )

            if shouldUpdateDates {
                dlog("[GlucoseRepository] addSensor UPSERT: serial=\(serial), UPDATING dates start \(existing.startDate) -> \(info.startDate), end \(existing.expectedEndDate) -> \(info.expectedEndDate), verified=\(existing.startDateVerified) -> true")
                existing.startDate = info.startDate
                existing.startDateVerified = true
                existing.expectedEndDate = info.expectedEndDate
            } else {
                dlog("[GlucoseRepository] addSensor UPSERT: serial=\(serial), preserved startDate=\(existing.startDate), expectedEndDate=\(existing.expectedEndDate), status=\(info.status)")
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
        loadChartModesForSensor(info.serial)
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
        loadChartModesForSensor(serial)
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

    /// Store a calibration record received from the sensor hardware.
    /// Deduplicates by (sensorSerial, calibrationIndex).
    func storeSensorCalibration(sensorSerial: String, calibrationIndex: Int,
                                 timeOffsetMinutes: Int, referenceGlucoseMgDl: Int,
                                 cf: Float, calibrationOffset: Float,
                                 sensorStartDate: Date) {
        // Check for existing record with same sensor + index
        let idx = calibrationIndex
        let serial = sensorSerial
        let predicate = #Predicate<PersistedCalibration> {
            $0.sensorSerial == serial && $0.calibrationIndex == idx && $0.isFromSensor == true
        }
        let descriptor = FetchDescriptor<PersistedCalibration>(predicate: predicate)
        if let existing = try? modelContext.fetch(descriptor), !existing.isEmpty {
            // Update existing record
            for record in existing {
                record.cf = cf
                record.calibrationOffset = calibrationOffset
                record.referenceValue = Float(referenceGlucoseMgDl)
                record.timeOffsetMinutes = timeOffsetMinutes
            }
            try? modelContext.save()
            return
        }

        let timestamp = sensorStartDate.addingTimeInterval(TimeInterval(timeOffsetMinutes) * 60.0)
        let cal = PersistedCalibration(
            timestamp: timestamp,
            sensorSerial: sensorSerial,
            sensorValueAuto: 0,  // Not available from sensor record
            sensorValueRaw: 0,   // Not available from sensor record
            referenceValue: Float(referenceGlucoseMgDl),
            calibrationIndex: calibrationIndex,
            timeOffsetMinutes: timeOffsetMinutes,
            cf: cf,
            calibrationOffset: calibrationOffset,
            isFromSensor: true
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
        loadChartModesForSensor("")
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

    /// One-time migration: purge readings with corrupt rawValues from the old
    /// "rawValue = autoValue" fallback. Previously, history entries without i2 data
    /// had rawValue set to the calibrated auto value, causing the Raw chart line
    /// to appear flat/wrong. Now rawValue = 0 when no i2 data exists.
    ///
    /// Deletes all readings and resets incremental fetch offsets so history
    /// re-fetches with corrected rawValue logic on next connection.
    func migrateCorruptRawFallbackIfNeeded() {
        let migrationKey = "aidex_raw_fallback_migration_done"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            print("[iGlucco] Migration: deleted \(readingCount) readings with corrupt rawValue=autoValue fallback. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// One-time migration: purge readings that lack valid sensorGlucose data.
    /// The `sensorGlucose` field was added after initial data collection, so old
    /// readings have sensorGlucose=0 (SwiftData default). This causes the Sensor
    /// (Pre-Cal) chart line to show nothing for old data. Purging forces a full
    /// history re-fetch which will populate sensorGlucose from brief history entries.
    ///
    /// Only runs once — sets `aidex_sensor_glucose_migration_done` flag in UserDefaults.
    func migrateSensorGlucoseFieldIfNeeded() {
        let migrationKey = "aidex_sensor_glucose_migration_done"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            print("[iGlucco] Migration: deleted \(readingCount) readings without sensorGlucose data. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// One-time migration: purge all readings because the history entry format was
    /// completely wrong — brief entries were parsed as 5 bytes (should be 2) and raw
    /// entries were parsed as 2 bytes (should be 5). This caused:
    ///   1. Brief glucose read as u8 instead of 10-bit packed → Sensor (Pre-Cal) line too low
    ///   2. Raw history had no i1/i2/vc data → Raw chart line empty for history
    ///
    /// After purging, the corrected parsers will re-fetch on next connection:
    ///   - Brief (0x24): 2-byte entries, glucose = byte[0] | ((byte[1] & 0x03) << 8)
    ///   - Raw (0x23): 5-byte entries, i1/i2 u16LE/100, vc u8/100, rawMgDl = i1*10
    ///
    /// Only runs once — sets `aidex_history_format_v2_migration_done` flag.
    func migrateHistoryFormatV2IfNeeded() {
        let migrationKey = "aidex_history_format_v2_migration_done"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            print("[iGlucco] Migration v2: deleted \(readingCount) readings with wrong history entry sizes (brief=5→2, raw=2→5). History will re-fetch with corrected parsers on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v3: Clear history data contaminated by brief-fallback spikes.
    /// Previous code used brief (0x24) values as fallback for Auto when raw (0x23) was missing,
    /// which injected garbage values (e.g. 408, 865 mg/dL) into the Auto line.
    func migrateHistoryFormatV3IfNeeded() {
        let migrationKey = "aidex_history_format_v3_no_fallback"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v3: deleted \(readingCount) readings with brief-fallback spike contamination. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v4: Clear history data with corrupt brief values from wrong entry size.
    /// Previous code parsed GET_HISTORIES (0x24) as 2-byte entries with 10-bit packed glucose,
    /// but the actual wire format is 5-byte entries with u16 LE centi-mmol/L glucose.
    /// Reading 2-byte entries from 5-byte data misaligns everything and produces garbage
    /// sensorGlucose/rawValue.
    func migrateHistoryFormatV4IfNeeded() {
        let migrationKey = "aidex_history_format_v4_brief_5byte"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v4: deleted \(readingCount) readings with corrupt brief (2-byte→5-byte fix). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v5: Clear history data with corrupt brief values from wrong 5-byte entry size.
    /// Previous code parsed GET_HISTORIES (0x24) as 5-byte entries, but the actual wire format
    /// is 2-byte entries with u16 LE centi-mmol/L glucose. The 5-byte stride on 2-byte data
    /// caused misaligned reads after entry 0 of each page, producing sentinel spikes (654 mmol/L)
    /// and wrong offset assignments.
    func migrateHistoryFormatV5IfNeeded() {
        let migrationKey = "aidex_history_format_v5_brief_2byte"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v5: deleted \(readingCount) readings with corrupt brief (5-byte→2-byte fix). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v6: Clear history data with corrupt brief values from wrong encoding.
    /// Previous code parsed GET_HISTORIES (0x24) entries as u16 LE centi-mmol/L, but the actual
    /// wire format is 10-bit packed mg/dL (identical to raw 0x23). The wrong encoding caused
    /// sensorGlucose values ~10x too high (e.g. 380 mg/dL instead of 63 mg/dL), producing
    /// solid blocks at ~20 mmol/L on the Sensor/Raw chart lines and massive data loss from
    /// incorrect sentinel filtering.
    func migrateHistoryFormatV6IfNeeded() {
        let migrationKey = "aidex_history_format_v6_brief_10bit"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v6: deleted \(readingCount) readings with corrupt brief encoding (u16 centi-mmol/L → 10-bit packed mg/dL fix). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v7: Clear history data parsed with wrong brief entry size.
    /// Previous code parsed GET_HISTORIES (0x24) wire data as 2-byte entries, but the actual
    /// wire format uses 5-byte entries (i1_u16LE, i2_u16LE, vc_u8). Parsing with a 2-byte
    /// stride caused the parser to read i2 bytes as glucose, producing wildly oscillating
    /// sensorGlucose values (0-900+ mg/dL) on the Sensor (blue) chart line.
    func migrateHistoryFormatV7IfNeeded() {
        let migrationKey = "aidex_history_format_v7_brief_5byte_wire"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v7: deleted \(readingCount) readings with wrong brief entry size (2-byte → 5-byte wire format fix). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v8: Purge readings where sensorGlucose was stored as i1×10 (same as rawValue).
    /// Now sensorGlucose uses i1×18.0182 (treating i1 as mmol/L → mg/dL) to produce distinct pre-calibration values.
    func migrateHistoryFormatV8IfNeeded() {
        let migrationKey = "aidex_history_format_v8_sensor_glucose_18x"
        guard !defaults.bool(forKey: migrationKey) else { return }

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

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("aidex_last_history_offset_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] Migration v8: deleted \(readingCount) readings with sensorGlucose=i1×10 (now i1×18.0182). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v1 (SiBionics): purge readings stored with raw-only display values.
    /// Early SiBionics support stored `value = rawGlucose / 10`, which is the raw lane,
    /// not the displayed/calibrated lane. Re-fetch history so `value` can be rebuilt while
    /// keeping `rawValue` as the true raw lane.
    func migrateSiBionicsDisplayValueFormatIfNeeded() {
        let migrationKey = "sibionics_history_format_v1_display_lane"
        guard !defaults.bool(forKey: migrationKey) else { return }

        let sensors: [PersistedSensor]
        do {
            sensors = try modelContext.fetch(FetchDescriptor<PersistedSensor>())
        } catch {
            defaults.set(true, forKey: migrationKey)
            return
        }

        let sibionicsSerials = Set(sensors.filter { $0.sensorType == .sibionics }.map { $0.serial })
        guard !sibionicsSerials.isEmpty else {
            defaults.set(true, forKey: migrationKey)
            return
        }

        let readings: [PersistedGlucoseReading]
        do {
            readings = try modelContext.fetch(FetchDescriptor<PersistedGlucoseReading>())
        } catch {
            defaults.set(true, forKey: migrationKey)
            return
        }

        var deletedCount = 0
        for reading in readings where sibionicsSerials.contains(reading.sensorSerial) {
            modelContext.delete(reading)
            deletedCount += 1
        }

        if deletedCount > 0 {
            try? modelContext.save()

            let allKeys = defaults.dictionaryRepresentation().keys
            for key in allKeys where key.hasPrefix("sibionics_last_index_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v1: deleted \(deletedCount) readings with raw-only display values. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }
}
