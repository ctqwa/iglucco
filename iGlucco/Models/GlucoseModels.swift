// iGlucco - iOS/Mac CGM Monitor
// Models/GlucoseModels.swift
// Core glucose data types mirroring Android JugglucoNG

import Foundation

// MARK: - Glucose Point (Display Model)

/// A single glucose data point for display, equivalent to Android GlucosePoint.
/// Values are stored in the user's display unit (mg/dL or mmol/L).
struct GlucosePoint: Identifiable, Equatable, Hashable {
    let id: UUID
    let value: Float          // Calibrated/auto glucose value in display unit
    let rawValue: Float       // Raw sensor value in display unit (i1 * 10, matching Android selectVendorRawLane)
    let rawI1: Float          // Raw ADC channel 1 (engineering units, /100 from protocol)
    let rawI2: Float          // Raw ADC channel 2 (engineering units, /100 from protocol)
    let sensorGlucose: Float  // Pre-calibration glucose in display unit (brief history value). 0 = not available.
    let timestamp: Date       // When the reading was taken
    let rate: Float?          // Rate of change (mg/dL per minute or mmol/L per minute)
    let sensorSerial: String  // Which sensor produced this reading

    var timeString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: timestamp)
    }

    init(value: Float, rawValue: Float, timestamp: Date, rate: Float? = nil,
         sensorSerial: String = "", rawI1: Float = 0, rawI2: Float = 0,
         sensorGlucose: Float = 0) {
        self.id = UUID()
        self.value = value
        self.rawValue = rawValue
        self.rawI1 = rawI1
        self.rawI2 = rawI2
        self.sensorGlucose = sensorGlucose
        self.timestamp = timestamp
        self.rate = rate
        self.sensorSerial = sensorSerial
    }
}

// MARK: - Glucose Unit

enum GlucoseUnit: Int, CaseIterable, Codable {
    case mgdL = 0
    case mmolL = 1

    var label: String {
        switch self {
        case .mgdL: return "mg/dL"
        case .mmolL: return "mmol/L"
        }
    }

    /// Conversion factor: mg/dL to mmol/L
    static let conversionFactor: Float = 18.0182

    func convert(_ mgdl: Float) -> Float {
        switch self {
        case .mgdL: return mgdl
        case .mmolL: return mgdl / Self.conversionFactor
        }
    }

    func format(_ value: Float) -> String {
        switch self {
        case .mgdL:
            if value < 30 { return String(format: "%.1f", value) }
            return "\(Int(value))"
        case .mmolL:
            return String(format: "%.1f", value)
        }
    }
}

// MARK: - Trend Arrow

enum GlucoseTrend: Int, CaseIterable, Codable {
    case notDetermined = 0
    case fallingQuickly = 1
    case falling = 2
    case stable = 3
    case rising = 4
    case risingQuickly = 5

    var symbol: String {
        switch self {
        case .notDetermined: return "→"
        case .fallingQuickly: return "↓↓"
        case .falling: return "↓"
        case .stable: return "→"
        case .rising: return "↑"
        case .risingQuickly: return "↑↑"
        }
    }

    var sfSymbol: String {
        switch self {
        case .notDetermined: return "arrow.right"
        case .fallingQuickly: return "arrow.down"
        case .falling: return "arrow.down.right"
        case .stable: return "arrow.right"
        case .rising: return "arrow.up.right"
        case .risingQuickly: return "arrow.up"
        }
    }

    var description: String {
        switch self {
        case .notDetermined: return "Not Determined"
        case .fallingQuickly: return "Falling Quickly"
        case .falling: return "Falling"
        case .stable: return "Stable"
        case .rising: return "Rising"
        case .risingQuickly: return "Rising Quickly"
        }
    }

    /// Derive trend from rate of change (mg/dL per minute)
    static func from(rate: Float) -> GlucoseTrend {
        switch rate {
        case _ where rate > 2.0: return .risingQuickly
        case _ where rate > 0.5: return .rising
        case _ where rate > -0.5: return .stable
        case _ where rate > -2.0: return .falling
        default: return .fallingQuickly
        }
    }
}

// MARK: - Glucose Range

enum GlucoseRange {
    case low
    case inRange
    case high

    static func classify(value: Float, low: Float, high: Float) -> GlucoseRange {
        if value < low { return .low }
        if value > high { return .high }
        return .inRange
    }
}

// MARK: - Display Values

/// Computed display values based on view mode and calibration state.
/// Mirrors Android DisplayValues.
struct DisplayValues {
    let primaryValue: Float
    let secondaryValue: Float?
    let tertiaryValue: Float?
    let primaryStr: String
    let secondaryStr: String?
    let tertiaryStr: String?
    let fullFormatted: String
}

// MARK: - Chart Line Toggles

/// Which lines to show on the glucose chart. Each is an independent boolean toggle.
/// Replaces the old ViewMode enum (Auto/Raw/Auto+Raw/Raw+Auto).
///
/// - Auto (green): Calibrated/factory-adjusted glucose (`point.value`)
/// - Raw (orange): Raw electrode reading (`point.rawValue` = i1*10), live F003 data only (no history i1)
/// - Sensor (blue): Pre-calibration sensor glucose (`point.sensorGlucose`), from brief history / estimated for live

// MARK: - Time Range

enum TimeRange: String, CaseIterable, Codable {
    case h1 = "1H"
    case h3 = "3H"
    case h6 = "6H"
    case h12 = "12H"
    case h24 = "24H"
    case d3 = "3D"
    case w1 = "1W"
    case w2 = "2W"
    case all = "ALL"

    var hours: Int {
        switch self {
        case .h1: return 1
        case .h3: return 3
        case .h6: return 6
        case .h12: return 12
        case .h24: return 24
        case .d3: return 72
        case .w1: return 168
        case .w2: return 336
        case .all: return 720  // 30 days — covers any CGM sensor lifetime
        }
    }

    var timeInterval: TimeInterval {
        TimeInterval(hours * 3600)
    }

    /// How wide the visible window should be when scrolling (in seconds).
    /// For short ranges the whole range is visible; for long ranges we show a
    /// comfortable window and let the user scroll.
    var visibleWindowSeconds: Int {
        switch self {
        case .h1: return 3600
        case .h3: return 3 * 3600
        case .h6: return 6 * 3600
        case .h12: return 12 * 3600
        case .h24: return 24 * 3600
        case .d3: return 72 * 3600
        case .w1: return 24 * 3600      // scroll through 1 day at a time
        case .w2: return 2 * 24 * 3600  // scroll through 2 days at a time
        case .all: return 3 * 24 * 3600 // scroll through 3 days at a time
        }
    }

    /// Whether this range should enable horizontal scrolling.
    var isScrollable: Bool {
        switch self {
        case .h1, .h3, .h6, .h12, .h24, .d3: return false
        case .w1, .w2, .all: return true
        }
    }
}

// MARK: - Theme Mode

enum ThemeMode: String, CaseIterable, Codable {
    case system = "SYSTEM"
    case light = "LIGHT"
    case dark = "DARK"
}
