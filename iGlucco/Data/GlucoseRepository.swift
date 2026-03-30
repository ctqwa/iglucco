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
    func storeReadings(
        _ readings: [(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String, rawI1: Float, rawI2: Float, sensorGlucose: Float)],
        reloadHistory: Bool = true
    ) {
        // Save in batches of 2000 to bound memory usage for large history fetches
        var inserted = 0
        for r in readings {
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
            inserted += 1

            if inserted % 2000 == 0 {
                try? modelContext.save()
            }
        }
        try? modelContext.save()

        if reloadHistory {
            loadHistory()
        } else {
            appendToLoadedHistory(readings)
        }

        // Update currentReading with the most recent valid reading from the batch.
        // During history replay, storeReading() (live path) isn't called, so
        // currentReading stays nil → dashboard shows "No data". Fix by setting
        // it here from the batch data.
        if let latest = readings.filter({ $0.value > 0 || $0.rawValue > 0 })
            .max(by: { $0.timestamp < $1.timestamp }) {
            let point = GlucosePoint(
                value: unit.convert(latest.value),
                rawValue: unit.convert(latest.rawValue),
                timestamp: latest.timestamp,
                rate: latest.rate.map { unit == .mmolL ? $0 / GlucoseUnit.conversionFactor : $0 },
                sensorSerial: latest.sensorSerial,
                rawI1: latest.rawI1,
                rawI2: latest.rawI2,
                sensorGlucose: unit.convert(latest.sensorGlucose)
            )
            currentReading = point
        }
    }

    private func appendToLoadedHistory(
        _ readings: [(timestamp: Date, value: Float, rawValue: Float, rate: Float?, sensorSerial: String, rawI1: Float, rawI2: Float, sensorGlucose: Float)]
    ) {
        guard let serial = readings.first?.sensorSerial,
              !serial.isEmpty,
              serial == currentSensorSerial else {
            return
        }

        let sorted = readings.sorted(by: { $0.timestamp < $1.timestamp })
        var lastTimestamp = glucoseHistory.last?.timestamp
        var inserted = false
        for reading in sorted {
            if let lastTimestamp, reading.timestamp <= lastTimestamp {
                continue
            }

            glucoseHistory.append(
                GlucosePoint(
                    value: unit.convert(reading.value),
                    rawValue: unit.convert(reading.rawValue),
                    timestamp: reading.timestamp,
                    rate: reading.rate.map { unit == .mmolL ? $0 / GlucoseUnit.conversionFactor : $0 },
                    sensorSerial: reading.sensorSerial,
                    rawI1: reading.rawI1,
                    rawI2: reading.rawI2,
                    sensorGlucose: unit.convert(reading.sensorGlucose)
                )
            )
            inserted = true
            lastTimestamp = reading.timestamp
        }

        if inserted == false && glucoseHistory.isEmpty {
            glucoseHistory = sorted.map {
                GlucosePoint(
                    value: unit.convert($0.value),
                    rawValue: unit.convert($0.rawValue),
                    timestamp: $0.timestamp,
                    rate: $0.rate.map { unit == .mmolL ? $0 / GlucoseUnit.conversionFactor : $0 },
                    sensorSerial: $0.sensorSerial,
                    rawI1: $0.rawI1,
                    rawI2: $0.rawI2,
                    sensorGlucose: unit.convert($0.sensorGlucose)
                )
            }
        }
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

    func getRecentHistory(limit: Int, for serial: String? = nil) -> [GlucosePoint] {
        let targetSerial = serial ?? currentSensorSerial
        guard !targetSerial.isEmpty else { return [] }

        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == targetSerial
        }
        var descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = limit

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

    /// Get the earliest and latest timestamps for a specific sensor serial.
    func getReadingDateRange(for serial: String) -> (earliest: Date, latest: Date)? {
        guard !serial.isEmpty else { return nil }
        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        var earliestDesc = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )
        earliestDesc.fetchLimit = 1
        var latestDesc = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        latestDesc.fetchLimit = 1
        guard let earliest = try? modelContext.fetch(earliestDesc).first,
              let latest = try? modelContext.fetch(latestDesc).first else { return nil }
        return (earliest.timestamp, latest.timestamp)
    }

    /// Recent persisted display-minus-raw deltas in mmol/L, newest first.
    /// Used to seed the SiBionics live pollinterval after reconnect/reset without
    /// forcing a full history refetch.
    func getRecentDisplayDeltas(for serial: String, limit: Int = 24) -> [Float] {
        guard !serial.isEmpty else { return [] }

        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        var descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = limit

        let readings = (try? modelContext.fetch(descriptor)) ?? []
        return readings.compactMap { reading in
            guard reading.value > 0, reading.rawValue > 0 else { return nil }
            let delta = (reading.value - reading.rawValue) / GlucoseUnit.conversionFactor
            guard delta.isFinite, abs(delta) > 0.1, abs(delta) < 10 else { return nil }
            return delta
        }
    }

    @discardableResult
    func recalculateAllSiBionicsDisplayHistory(for serial: String, deltaMmol: Float) -> Int {
        guard !serial.isEmpty, deltaMmol.isFinite else { return 0 }

        let deltaMgdl = deltaMmol * GlucoseUnit.conversionFactor
        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )

        let readings = (try? modelContext.fetch(descriptor)) ?? []
        guard !readings.isEmpty else { return 0 }

        var updated = 0
        for reading in readings {
            let repairedValue: Float
            if reading.rawValue > 0 {
                repairedValue = round(reading.rawValue + deltaMgdl)
            } else {
                repairedValue = reading.value
            }

            if abs(reading.value - repairedValue) >= 0.5 || abs(reading.sensorGlucose - repairedValue) >= 0.5 {
                reading.value = repairedValue
                reading.sensorGlucose = repairedValue
                updated += 1
            }
        }

        if updated > 0 {
            try? modelContext.save()
            if currentSensorSerial == serial {
                loadHistory()
            }
            dlog("[GlucoseRepository] recalculated \(updated) SiBionics readings for \(serial) using delta=\(String(format: "%.2f", deltaMmol)) mmol/L")
        }

        return updated
    }

    @discardableResult
    func replayAllSiBionicsDisplayHistory(
        for serial: String,
        startIndex: Int,
        algorithmContext: SiBionicsAlgorithmContext,
        seedDeltaMmol: Float? = nil,
        fallbackTemperatureC: Float = 36.0
    ) -> Int {
        guard !serial.isEmpty else { return 0 }

        // Count total readings first to set up batching
        let countPredicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        var countDescriptor = FetchDescriptor<PersistedGlucoseReading>(predicate: countPredicate)
        countDescriptor.propertiesToFetch = []
        let totalCount = (try? modelContext.fetchCount(countDescriptor)) ?? 0
        guard totalCount > 0 else { return 0 }

        algorithmContext.reset()
        algorithmContext.beginReplaySession()
        if let seedDeltaMmol {
            algorithmContext.seedReplayPollDeltaMmol(seedDeltaMmol)
        }

        // Process in batches of 2000 to keep memory bounded
        let batchSize = 2000
        var updated = 0
        var globalOffset = 0

        while globalOffset < totalCount {
            autoreleasepool {
                let predicate = #Predicate<PersistedGlucoseReading> { reading in
                    reading.sensorSerial == serial
                }
                var descriptor = FetchDescriptor<PersistedGlucoseReading>(
                    predicate: predicate,
                    sortBy: [SortDescriptor(\.timestamp, order: .forward)]
                )
                descriptor.fetchOffset = globalOffset
                descriptor.fetchLimit = batchSize

                let batch = (try? modelContext.fetch(descriptor)) ?? []
                guard !batch.isEmpty else {
                    globalOffset = totalCount // break
                    return
                }

                for (localOffset, reading) in batch.enumerated() {
                    guard reading.rawValue > 0 else { continue }

                    let rawMmol = reading.rawValue / GlucoseUnit.conversionFactor
                    let temperatureC = reading.rawI1 > 0 ? (reading.rawI1 / 10.0) : fallbackTemperatureC
                    let replayIndex = startIndex + globalOffset + localOffset

                    let displayMmol = algorithmContext.process(
                        rawMmol: rawMmol,
                        temperatureC: temperatureC,
                        index: replayIndex,
                        mode: .replay
                    )
                    let repairedValue = displayMmol * GlucoseUnit.conversionFactor

                    if abs(reading.value - repairedValue) >= 0.5 || abs(reading.sensorGlucose - repairedValue) >= 0.5 {
                        reading.value = repairedValue
                        reading.sensorGlucose = repairedValue
                        updated += 1
                    }
                }

                // Save after each batch to flush dirty objects
                if updated > 0 {
                    try? modelContext.save()
                }

                globalOffset += batch.count
            }
        }

        algorithmContext.completeReplaySession()
        algorithmContext.persist()

        // Final save for any remaining changes
        try? modelContext.save()
        if currentSensorSerial == serial {
            loadHistory()
        }
        if updated > 0 {
            dlog("[GlucoseRepository] replayed \(totalCount) SiBionics readings through algorithm for \(serial) starting at index \(startIndex) (updated=\(updated))")
        }

        return updated
    }

    // MARK: - Sensor Management

    func loadSensors() {
        cleanupAidexAliasSensors()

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

        }

        cleanupAidexAliasSensors()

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

    private func cleanupAidexAliasSensors() {
        let allDescriptor = FetchDescriptor<PersistedSensor>()
        guard let allSensors = try? modelContext.fetch(allDescriptor), !allSensors.isEmpty else {
            return
        }

        let bareAidexSerials = Set(
            allSensors
                .filter { $0.sensorType == .aidex }
                .map { AiDexSerialCrypto.stripPrefix($0.serial) }
        )

        var deletedAny = false
        for sensor in allSensors where sensor.sensorType == .aidex {
            let bareSerial = AiDexSerialCrypto.stripPrefix(sensor.serial)
            if sensor.serial != bareSerial && bareAidexSerials.contains(bareSerial) {
                dlog("[GlucoseRepository] Removing stale AiDex alias sensor entry: \(sensor.serial) -> \(bareSerial)")
                modelContext.delete(sensor)
                deletedAny = true
            }
        }

        if deletedAny {
            try? modelContext.save()
        }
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

    /// Migration v2 (SiBionics): purge mixed raw-only + display rows.
    /// Some installs already marked v1 complete before the corrected display lane landed,
    /// leaving a mixed dataset where newer rows use display/raw split but older rows still
    /// have `value == rawValue`. That produces the visible sawtooth dips in the chart and
    /// prevents historical backfill from rendering consistently.
    func migrateSiBionicsDisplayValueFormatV2IfNeeded() {
        let migrationKey = "sibionics_history_format_v2_force_refetch"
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

        let suspectReadings = readings.filter {
            sibionicsSerials.contains($0.sensorSerial) && abs($0.value - $0.rawValue) < 0.01 && $0.rawValue > 0
        }

        guard !suspectReadings.isEmpty else {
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

            print("[iGlucco] SiBionics migration v2: deleted \(deletedCount) mixed raw/display readings after finding \(suspectReadings.count) raw-only rows. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v3 (SiBionics): reset readings after introducing the stateful
    /// algorithm context and buffered replay path.
    /// Earlier builds persisted under-calibrated display values; re-fetch everything
    /// so historical and live output are rebuilt from the new context version.
    func migrateSiBionicsAlgorithmContextV2IfNeeded() {
        let migrationKey = "sibionics_history_format_v3_algorithm_context_v2"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v2_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v3: deleted \(deletedCount) readings after algorithm-context update. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v4 (SiBionics): reset readings after the batch-sensitivity and
    /// unit-corrected algorithm update.
    func migrateSiBionicsAlgorithmContextV3IfNeeded() {
        let migrationKey = "sibionics_history_format_v4_algorithm_context_v3"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v2_") || key.hasPrefix("sibionics_algorithm_context_v3_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v4: deleted \(deletedCount) readings after batch-sensitivity algorithm update. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v5 (SiBionics): reset readings after switching to the unified
    /// formula-driven context path (`raw + correction`, then deconvolution/intercept).
    func migrateSiBionicsAlgorithmContextV4IfNeeded() {
        let migrationKey = "sibionics_history_format_v5_algorithm_context_v4"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v3_") || key.hasPrefix("sibionics_algorithm_context_v4_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v5: deleted \(deletedCount) readings after formula-path update. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v6 (SiBionics): purge the bad formula-path experiment that produced
    /// impossible display values on early history and restore the conservative context path.
    func migrateSiBionicsAlgorithmContextV5IfNeeded() {
        let migrationKey = "sibionics_history_format_v6_algorithm_context_v5"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v4_") || key.hasPrefix("sibionics_algorithm_context_v5_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v6: deleted \(deletedCount) readings after rolling back the formula experiment. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v7 (SiBionics): reset readings after switching to exact native
    /// temperature-compensation constants and 29-tap deconvolution coefficients.
    func migrateSiBionicsAlgorithmContextV6IfNeeded() {
        let migrationKey = "sibionics_history_format_v7_algorithm_context_v6"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v5_") || key.hasPrefix("sibionics_algorithm_context_v6_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v7: deleted \(deletedCount) readings after exact temp/deconvolution update. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v8 (SiBionics): purge rows and cached state after the live/replay
    /// wrapper split and context reset. Earlier v7 state can pin Chinese sensors to
    /// obviously bad low outputs (~20 mg/dL) after reconnect.
    func migrateSiBionicsAlgorithmContextV7IfNeeded() {
        let migrationKey = "sibionics_history_format_v8_algorithm_context_v7"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v7_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v8: deleted \(deletedCount) readings after wrapper/context reset. History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v9 (SiBionics): purge rows and cached state after adjustment tree
    /// slope fix (0.01 → 0.25). All prior readings were computed with a nearly-zero
    /// calibration boost, producing values stuck near raw (~20-40 mg/dL) instead of
    /// physiological glucose (~70-120 mg/dL).
    func migrateSiBionicsAdjustmentTreeV16IfNeeded() {
        let migrationKey = "sibionics_history_format_v9_adjustment_tree_v16"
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
            for key in allKeys where key.hasPrefix("sibionics_last_index_") || key.hasPrefix("sibionics_algorithm_context_v15_") {
                defaults.removeObject(forKey: key)
            }

            glucoseHistory = []
            currentReading = nil

            print("[iGlucco] SiBionics migration v9: deleted \(deletedCount) readings after adjustment tree slope fix (0.01→0.25). History will re-fetch on next connection.")
        }

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration v10 (SiBionics): purge rows and cached state after v17 algorithm
    /// rewrite (real deconvolution, corrected clipping filter, Δ_temp=0.5 formula).
    /// All prior readings were computed with the old pipeline.
    func migrateSiBionicsAlgorithmV17IfNeeded() {
        let migrationKey = "sibionics_history_format_v10_algorithm_v17"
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

        try? modelContext.save()

        // Always clear stale index keys and old algorithm state, even if no
        // readings were deleted (could have been purged by a prior migration
        // that didn't clean up the keys).
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix("sibionics_last_index_")
            || key.hasPrefix("sibionics_algorithm_context_v16_")
            || key.hasPrefix("sibionics_algorithm_context_v17_")
        {
            defaults.removeObject(forKey: key)
        }

        glucoseHistory = []
        currentReading = nil

        print("[iGlucco] SiBionics migration v10: deleted \(deletedCount) readings after v17 algorithm rewrite (deconvolution, clipping filter, Δ_temp). History will re-fetch on next connection.")

        defaults.set(true, forKey: migrationKey)
    }

    func migrateSiBionicsCalibrationV18IfNeeded() {
        let migrationKey = "sibionics_history_format_v12_baseline_compensation"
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

        try? modelContext.save()

        // Clean up old algorithm context keys (v17, v18, v19)
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix("sibionics_last_index_")
            || key.hasPrefix("sibionics_algorithm_context_v17_")
            || key.hasPrefix("sibionics_algorithm_context_v18_")
            || key.hasPrefix("sibionics_algorithm_context_v19_")
        {
            defaults.removeObject(forKey: key)
        }

        glucoseHistory = []
        currentReading = nil

        print("[iGlucco] SiBionics migration v12: deleted \(deletedCount) readings. Cumulative f3-gap degradation tracker (validated against 27K-row CSV, MAE 0.52). History will re-fetch on next connection.")

        defaults.set(true, forKey: migrationKey)
    }

    /// v19 migration: cumulative f3-gap degradation tracker.
    ///
    /// The v18 migration key was already set from the previous build, so the v18→v19
    /// algorithm change never triggered a re-migration. This migration uses a NEW key
    /// to force a clean re-fetch with the v19 algorithm (cumulative f3-gap tracker,
    /// validated against 27K-row CSV, MAE 0.52 mmol/L).
    func migrateSiBionicsCumulativeF3GapV19IfNeeded() {
        let migrationKey = "sibionics_history_format_v13_cumulative_f3_gap"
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

        try? modelContext.save()

        // Clean up ALL algorithm context versions and index keys
        let allKeys = defaults.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix("sibionics_last_index_")
            || key.hasPrefix("sibionics_algorithm_context_")
        {
            defaults.removeObject(forKey: key)
        }

        glucoseHistory = []
        currentReading = nil

        print("[iGlucco] SiBionics migration v13: deleted \(deletedCount) readings. Cumulative f3-gap degradation tracker (validated against 27K-row CSV, MAE 0.52). History will re-fetch on next connection.")

        defaults.set(true, forKey: migrationKey)
    }

    /// Migration: Remove duplicate SiBionics readings.
    /// The Chinese protocol stores both a live entry and a history entry for the same minute,
    /// creating pairs of readings ~8 seconds apart with different raw values. This causes
    /// a zigzag pattern on the chart. Remove the second reading of each pair (the live duplicate).
    func migrateSiBionicsDuplicateReadingsIfNeeded() {
        let defaults = UserDefaults.standard
        let migrationKey = "sibionics_dedup_live_history_v1"
        guard !defaults.bool(forKey: migrationKey) else { return }

        guard let serial = defaults.string(forKey: "last_sensor_serial"),
              !serial.isEmpty,
              defaults.string(forKey: "last_sensor_type") == SensorType.sibionics.rawValue
        else {
            defaults.set(true, forKey: migrationKey)
            return
        }

        let predicate = #Predicate<PersistedGlucoseReading> { reading in
            reading.sensorSerial == serial
        }
        let descriptor = FetchDescriptor<PersistedGlucoseReading>(
            predicate: predicate,
            sortBy: [SortDescriptor(\.timestamp, order: .forward)]
        )

        guard let readings = try? modelContext.fetch(descriptor), readings.count > 1 else {
            defaults.set(true, forKey: migrationKey)
            return
        }

        var deletedCount = 0
        var lastKeptTimestamp = readings[0].timestamp
        for i in 1..<readings.count {
            let gap = readings[i].timestamp.timeIntervalSince(lastKeptTimestamp)
            // Pairs are ~8-10 seconds apart. Real readings are ~50-60 seconds apart.
            // Remove a reading if it's within 30 seconds of the last KEPT reading.
            if gap > 0 && gap < 30 {
                modelContext.delete(readings[i])
                deletedCount += 1
            } else {
                lastKeptTimestamp = readings[i].timestamp
            }
        }

        if deletedCount > 0 {
            try? modelContext.save()
        }

        glucoseHistory = []
        print("[iGlucco] SiBionics dedup migration: removed \(deletedCount) duplicate live/history entries (of \(readings.count) total) for \(serial)")
        defaults.set(true, forKey: migrationKey)
    }
}
