// iGlucco - iOS/Mac CGM Monitor
// Models/AlertModels.swift
// Alert and notification models

import Foundation

// MARK: - Alert Type

enum AlertType: String, CaseIterable, Codable, Identifiable {
    case urgentLow = "urgent_low"
    case low = "low"
    case high = "high"
    case urgentHigh = "urgent_high"
    case risingFast = "rising_fast"
    case fallingFast = "falling_fast"
    case signalLoss = "signal_loss"
    case sensorExpiring = "sensor_expiring"
    case sensorExpired = "sensor_expired"
    case calibrationNeeded = "calibration_needed"
    case sensorError = "sensor_error"
    case noRecentData = "no_recent_data"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .urgentLow: return "Urgent Low"
        case .low: return "Low"
        case .high: return "High"
        case .urgentHigh: return "Urgent High"
        case .risingFast: return "Rising Fast"
        case .fallingFast: return "Falling Fast"
        case .signalLoss: return "Signal Loss"
        case .sensorExpiring: return "Sensor Expiring"
        case .sensorExpired: return "Sensor Expired"
        case .calibrationNeeded: return "Calibration Needed"
        case .sensorError: return "Sensor Error"
        case .noRecentData: return "No Recent Data"
        }
    }

    var sfSymbol: String {
        switch self {
        case .urgentLow: return "exclamationmark.triangle.fill"
        case .low: return "arrow.down.circle.fill"
        case .high: return "arrow.up.circle.fill"
        case .urgentHigh: return "exclamationmark.triangle.fill"
        case .risingFast: return "arrow.up.forward"
        case .fallingFast: return "arrow.down.forward"
        case .signalLoss: return "antenna.radiowaves.left.and.right.slash"
        case .sensorExpiring: return "clock.badge.exclamationmark"
        case .sensorExpired: return "xmark.circle"
        case .calibrationNeeded: return "tuningfork"
        case .sensorError: return "exclamationmark.octagon"
        case .noRecentData: return "questionmark.circle"
        }
    }

    var isGlucoseAlert: Bool {
        switch self {
        case .urgentLow, .low, .high, .urgentHigh, .risingFast, .fallingFast:
            return true
        default:
            return false
        }
    }

    var priority: Int {
        switch self {
        case .urgentLow: return 10
        case .urgentHigh: return 9
        case .low: return 8
        case .high: return 7
        case .fallingFast: return 6
        case .risingFast: return 5
        case .signalLoss: return 4
        case .sensorError: return 3
        case .sensorExpired: return 2
        case .sensorExpiring: return 1
        case .calibrationNeeded: return 1
        case .noRecentData: return 1
        }
    }
}

// MARK: - Alert Sound Mode

enum AlertSoundMode: Int, CaseIterable, Codable {
    case vibrationOnly = 0
    case sound = 1
    case soundAndVibration = 2

    var label: String {
        switch self {
        case .vibrationOnly: return "Vibration Only"
        case .sound: return "Sound"
        case .soundAndVibration: return "Sound & Vibration"
        }
    }
}

// MARK: - Alert Configuration

struct AlertConfig: Identifiable, Codable, Equatable {
    let id: UUID
    var alertType: AlertType
    var enabled: Bool
    var threshold: Float?       // Glucose threshold (in mg/dL) for glucose alerts
    var soundMode: AlertSoundMode
    var snoozeDurationMinutes: Int
    var repeatIntervalMinutes: Int
    var customSoundName: String?
    var overrideDND: Bool       // Override Do Not Disturb

    init(alertType: AlertType, enabled: Bool = true, threshold: Float? = nil,
         soundMode: AlertSoundMode = .soundAndVibration, snoozeDurationMinutes: Int = 30,
         repeatIntervalMinutes: Int = 5, customSoundName: String? = nil, overrideDND: Bool = false) {
        self.id = UUID()
        self.alertType = alertType
        self.enabled = enabled
        self.threshold = threshold
        self.soundMode = soundMode
        self.snoozeDurationMinutes = snoozeDurationMinutes
        self.repeatIntervalMinutes = repeatIntervalMinutes
        self.customSoundName = customSoundName
        self.overrideDND = overrideDND
    }

    static var defaults: [AlertConfig] {
        [
            AlertConfig(alertType: .urgentLow, threshold: 55, overrideDND: true),
            AlertConfig(alertType: .low, threshold: 70),
            AlertConfig(alertType: .high, threshold: 180),
            AlertConfig(alertType: .urgentHigh, threshold: 250, overrideDND: true),
            AlertConfig(alertType: .risingFast, threshold: 3.0),
            AlertConfig(alertType: .fallingFast, threshold: -3.0),
            AlertConfig(alertType: .signalLoss, snoozeDurationMinutes: 20),
            AlertConfig(alertType: .sensorExpiring, snoozeDurationMinutes: 60),
            AlertConfig(alertType: .sensorExpired, enabled: true),
            AlertConfig(alertType: .noRecentData, enabled: false, snoozeDurationMinutes: 15),
        ]
    }
}

// MARK: - Snooze State

struct SnoozeState: Codable {
    let alertType: AlertType
    let snoozedUntil: Date

    var isActive: Bool { Date() < snoozedUntil }

    var remainingMinutes: Int {
        let remaining = snoozedUntil.timeIntervalSince(Date())
        return max(0, Int(remaining / 60))
    }
}

// MARK: - Active Alert

struct ActiveAlert: Identifiable {
    let id: UUID
    let alertType: AlertType
    let triggeredAt: Date
    let glucoseValue: Float?
    let message: String

    init(alertType: AlertType, glucoseValue: Float? = nil, message: String = "") {
        self.id = UUID()
        self.alertType = alertType
        self.triggeredAt = Date()
        self.glucoseValue = glucoseValue
        self.message = message.isEmpty ? alertType.displayName : message
    }
}
