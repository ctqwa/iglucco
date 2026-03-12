// iGlucco - iOS/Mac CGM Monitor
// Models/SensorModels.swift
// Sensor type definitions and sensor info models

import Foundation

// MARK: - Sensor Type

/// Supported CGM sensor types, mirroring Android JugglucoNG sensor support.
enum SensorType: String, CaseIterable, Codable, Identifiable {
    case libre2 = "libre2"
    case libre3 = "libre3"
    case dexcomG7 = "dexcom_g7"
    case sibionics = "sibionics"
    case aidex = "aidex"
    case accuChek = "accu_chek"
    case careSensAir = "caresens_air"
    case eversense = "eversense"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .libre2: return "FreeStyle Libre 2"
        case .libre3: return "FreeStyle Libre 3"
        case .dexcomG7: return "Dexcom G7"
        case .sibionics: return "SiBionics"
        case .aidex: return "AiDex"
        case .accuChek: return "Accu-Chek"
        case .careSensAir: return "CareSens Air"
        case .eversense: return "Eversense"
        }
    }

    var manufacturer: String {
        switch self {
        case .libre2, .libre3: return "Abbott"
        case .dexcomG7: return "Dexcom"
        case .sibionics: return "SiBionics"
        case .aidex: return "AiDex"
        case .accuChek: return "Roche"
        case .careSensAir: return "i-SENS"
        case .eversense: return "Senseonics"
        }
    }

    var maxLifetimeDays: Int {
        switch self {
        case .libre2: return 14
        case .libre3: return 14
        case .dexcomG7: return 10
        case .sibionics: return 14
        case .aidex: return 15
        case .accuChek: return 14
        case .careSensAir: return 14
        case .eversense: return 180
        }
    }

    var warmupMinutes: Int {
        switch self {
        case .libre2: return 60
        case .libre3: return 60
        case .dexcomG7: return 30
        case .sibionics: return 120
        case .aidex: return 7
        case .accuChek: return 60
        case .careSensAir: return 60
        case .eversense: return 1440  // 24 hours
        }
    }

    /// Whether this sensor uses NFC for activation
    var usesNFC: Bool {
        switch self {
        case .libre2, .libre3: return true
        default: return false
        }
    }

    /// Whether this sensor uses BLE for continuous data
    var usesBLE: Bool {
        return true // All supported sensors use BLE for streaming
    }

    /// Whether this sensor requires QR code scanning for setup
    var requiresQR: Bool {
        switch self {
        case .dexcomG7, .accuChek, .careSensAir: return true
        default: return false
        }
    }

    var sfSymbol: String {
        switch self {
        case .libre2, .libre3: return "sensor.tag.radiowaves.forward"
        case .dexcomG7: return "waveform.path.ecg"
        case .sibionics: return "antenna.radiowaves.left.and.right"
        case .aidex: return "dot.radiowaves.right"
        case .accuChek: return "cross.circle"
        case .careSensAir: return "aqi.medium"
        case .eversense: return "staroflife"
        }
    }
}

// MARK: - Sensor Status

enum SensorStatus: String, Codable {
    case notStarted = "not_started"
    case warmingUp = "warming_up"
    case active = "active"
    case expiringSoon = "expiring_soon"
    case expired = "expired"
    case error = "error"
    case unknown = "unknown"

    var displayName: String {
        switch self {
        case .notStarted: return "Not Started"
        case .warmingUp: return "Warming Up"
        case .active: return "Active"
        case .expiringSoon: return "Expiring Soon"
        case .expired: return "Expired"
        case .error: return "Error"
        case .unknown: return "Unknown"
        }
    }

    var isUsable: Bool {
        switch self {
        case .active, .expiringSoon: return true
        default: return false
        }
    }
}

// MARK: - Sensor Info

/// Information about a connected/active sensor.
struct SensorInfo: Identifiable, Equatable {
    let id: UUID
    let serial: String
    let type: SensorType
    var status: SensorStatus
    let startDate: Date
    let expectedEndDate: Date
    var lastReading: Date?
    var batteryLevel: Int?
    /// Whether the startDate is verified (from protocol or persisted data).
    /// When false, startDate was set to Date() as a fallback and day display
    /// should show "Unknown" rather than a misleading day count.
    let startDateVerified: Bool

    var isActive: Bool { status.isUsable }

    var daysRemaining: Int {
        let remaining = Calendar.current.dateComponents([.day], from: Date(), to: expectedEndDate).day ?? 0
        return max(0, remaining)
    }

    var hoursRemaining: Int {
        let remaining = Calendar.current.dateComponents([.hour], from: Date(), to: expectedEndDate).hour ?? 0
        return max(0, remaining)
    }

    var progress: Float {
        let total = expectedEndDate.timeIntervalSince(startDate)
        guard total > 0 else { return 0 }
        let elapsed = Date().timeIntervalSince(startDate)
        return Float(min(max(elapsed / total, 0), 1))
    }

    var currentDay: Int {
        let days = Calendar.current.dateComponents([.day], from: startDate, to: Date()).day ?? 0
        return days + 1
    }

    var totalDays: Int {
        let days = Calendar.current.dateComponents([.day], from: startDate, to: expectedEndDate).day ?? 0
        return max(1, days)
    }

    var daysDisplay: String {
        "\(currentDay) / \(totalDays)"
    }

    init(serial: String, type: SensorType, status: SensorStatus = .active,
         startDate: Date = Date(), expectedEndDate: Date? = nil,
         lastReading: Date? = nil, batteryLevel: Int? = nil,
         startDateVerified: Bool = true) {
        self.id = UUID()
        self.serial = serial
        self.type = type
        self.status = status
        self.startDate = startDate
        self.expectedEndDate = expectedEndDate ?? Calendar.current.date(
            byAdding: .day, value: type.maxLifetimeDays, to: startDate
        )!
        self.lastReading = lastReading
        self.batteryLevel = batteryLevel
        self.startDateVerified = startDateVerified
    }
}

// MARK: - BLE Device

/// Discovered BLE device before it's identified as a specific sensor type.
struct BLEDevice: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let advertisedServiceUUIDs: [String]
    var sensorType: SensorType?

    init(id: UUID = UUID(), name: String, rssi: Int, advertisedServiceUUIDs: [String] = [], sensorType: SensorType? = nil) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.advertisedServiceUUIDs = advertisedServiceUUIDs
        self.sensorType = sensorType
    }
}
