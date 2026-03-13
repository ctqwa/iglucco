// iGlucco - iOS/Mac CGM Monitor
// Data/GlucoseStore.swift
// SwiftData persistence for glucose readings

import Foundation
import SwiftData

// MARK: - Persisted Glucose Reading (SwiftData Model)

/// SwiftData model equivalent to Android Room HistoryReading entity.
/// Values are always stored in mg/dL and converted on display.
@Model
final class PersistedGlucoseReading {
    @Attribute(.unique) var compositeKey: String  // "timestamp_sensorSerial" for uniqueness
    var timestamp: Date
    var sensorSerial: String
    var value: Float          // Calibrated/auto glucose (mg/dL)
    var rawValue: Float       // Raw sensor value (mg/dL) — i1 * 10 for AiDex, matching Android selectVendorRawLane
    var rawI1: Float          // Raw ADC channel 1 (engineering units, from protocol /100)
    var rawI2: Float          // Raw ADC channel 2 (engineering units, from protocol /100)
    var sensorGlucose: Float  // Pre-calibration glucose (mg/dL) from brief history. i1 × 18.0182 for history, autoValue + delta for live. 0 = not available.
    var rate: Float?          // Rate of change

    init(timestamp: Date, sensorSerial: String, value: Float, rawValue: Float,
         rate: Float? = nil, rawI1: Float = 0, rawI2: Float = 0, sensorGlucose: Float = 0) {
        self.compositeKey = "\(Int(timestamp.timeIntervalSince1970 * 1000))_\(sensorSerial)"
        self.timestamp = timestamp
        self.sensorSerial = sensorSerial
        self.value = value
        self.rawValue = rawValue
        self.rawI1 = rawI1
        self.rawI2 = rawI2
        self.sensorGlucose = sensorGlucose
        self.rate = rate
    }

    /// Convert to display model with unit conversion
    func toGlucosePoint(unit: GlucoseUnit = .mgdL) -> GlucosePoint {
        GlucosePoint(
            value: unit.convert(value),
            rawValue: unit.convert(rawValue),
            timestamp: timestamp,
            rate: rate.map { unit == .mmolL ? $0 / GlucoseUnit.conversionFactor : $0 },
            sensorSerial: sensorSerial,
            rawI1: rawI1,
            rawI2: rawI2,
            sensorGlucose: unit.convert(sensorGlucose)
        )
    }
}

// MARK: - Persisted Sensor Info

@Model
final class PersistedSensor {
    @Attribute(.unique) var serial: String
    var typeRaw: String
    var statusRaw: String
    var startDate: Date
    var expectedEndDate: Date
    var lastReading: Date?
    var batteryLevel: Int?
    /// Whether startDate was obtained from a reliable source (protocol data or user input)
    /// rather than defaulting to Date() at first connection.
    var startDateVerified: Bool = true

    var sensorType: SensorType {
        get { SensorType(rawValue: typeRaw) ?? .libre2 }
        set { typeRaw = newValue.rawValue }
    }

    var sensorStatus: SensorStatus {
        get { SensorStatus(rawValue: statusRaw) ?? .unknown }
        set { statusRaw = newValue.rawValue }
    }

    init(serial: String, type: SensorType, status: SensorStatus = .active,
         startDate: Date = Date(), expectedEndDate: Date? = nil,
         startDateVerified: Bool = true) {
        self.serial = serial
        self.typeRaw = type.rawValue
        self.statusRaw = status.rawValue
        self.startDate = startDate
        self.expectedEndDate = expectedEndDate ?? Calendar.current.date(
            byAdding: .day, value: type.maxLifetimeDays, to: startDate
        )!
        self.startDateVerified = startDateVerified
    }

    func toSensorInfo() -> SensorInfo {
        SensorInfo(
            serial: serial,
            type: sensorType,
            status: sensorStatus,
            startDate: startDate,
            expectedEndDate: expectedEndDate,
            lastReading: lastReading,
            batteryLevel: batteryLevel,
            startDateVerified: startDateVerified
        )
    }
}

// MARK: - Persisted Calibration Entry

@Model
final class PersistedCalibration {
    var timestamp: Date
    var sensorSerial: String
    var sensorValueAuto: Float   // Auto/calibrated sensor value at time of calibration (mg/dL)
    var sensorValueRaw: Float    // Raw sensor value at time of calibration (mg/dL)
    var referenceValue: Float    // User-entered blood glucose reference (mg/dL)
    var notes: String?

    // Sensor-side calibration fields (from GET_CALIBRATION / AUTO_UPDATE_CALIBRATION)
    var calibrationIndex: Int    // Sequential index from sensor (0 = local-only calibration)
    var timeOffsetMinutes: Int   // Minutes since sensor start when calibration was entered
    var cf: Float                // Calibration factor from sensor (u16/100)
    var calibrationOffset: Float // Calibration offset from sensor (s16/100, signed)
    var isFromSensor: Bool       // true = received from sensor hardware, false = local-only

    init(timestamp: Date, sensorSerial: String, sensorValueAuto: Float,
         sensorValueRaw: Float, referenceValue: Float, notes: String? = nil,
         calibrationIndex: Int = 0, timeOffsetMinutes: Int = 0,
         cf: Float = 0, calibrationOffset: Float = 0, isFromSensor: Bool = false) {
        self.timestamp = timestamp
        self.sensorSerial = sensorSerial
        self.sensorValueAuto = sensorValueAuto
        self.sensorValueRaw = sensorValueRaw
        self.referenceValue = referenceValue
        self.notes = notes
        self.calibrationIndex = calibrationIndex
        self.timeOffsetMinutes = timeOffsetMinutes
        self.cf = cf
        self.calibrationOffset = calibrationOffset
        self.isFromSensor = isFromSensor
    }
}

// MARK: - Database Container

/// Creates and configures the SwiftData model container.
@MainActor
enum GlucoseDatabase {
    static let shared: ModelContainer = {
        let schema = Schema([
            PersistedGlucoseReading.self,
            PersistedSensor.self,
            PersistedCalibration.self,
        ])
        let config = ModelConfiguration(
            "iGlucco",
            schema: schema,
            isStoredInMemoryOnly: false,
            allowsSave: true
        )
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }()
}
