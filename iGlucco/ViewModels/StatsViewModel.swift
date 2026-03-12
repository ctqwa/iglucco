// iGlucco - iOS/Mac CGM Monitor
// ViewModels/StatsViewModel.swift
// Statistics calculations: time-in-range, averages, GMI, standard deviation, CV

import Foundation
import Combine

/// Statistics period for calculations
enum StatsPeriod: String, CaseIterable, Identifiable {
    case today = "Today"
    case days7 = "7 Days"
    case days14 = "14 Days"
    case days30 = "30 Days"
    case days90 = "90 Days"

    var id: String { rawValue }

    var days: Int {
        switch self {
        case .today: return 1
        case .days7: return 7
        case .days14: return 14
        case .days30: return 30
        case .days90: return 90
        }
    }

    var startDate: Date {
        if self == .today {
            return Calendar.current.startOfDay(for: Date())
        }
        return Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
    }
}

/// Time-in-range breakdown percentages
struct TimeInRange: Equatable {
    let veryLow: Float    // <54 mg/dL
    let low: Float        // 54-69 mg/dL
    let inRange: Float    // 70-180 mg/dL (configurable)
    let high: Float       // 181-250 mg/dL
    let veryHigh: Float   // >250 mg/dL

    static let empty = TimeInRange(veryLow: 0, low: 0, inRange: 0, high: 0, veryHigh: 0)
}

/// Glucose statistics summary
struct GlucoseStats: Equatable {
    let average: Float
    let median: Float
    let standardDeviation: Float
    let coefficientOfVariation: Float  // CV% = (SD / Mean) * 100
    let gmi: Float                     // Glucose Management Indicator (estimated A1C)
    let min: Float
    let max: Float
    let readingCount: Int
    let timeInRange: TimeInRange
    let sensorUsagePercent: Float      // % of expected readings actually received

    static let empty = GlucoseStats(
        average: 0, median: 0, standardDeviation: 0, coefficientOfVariation: 0,
        gmi: 0, min: 0, max: 0, readingCount: 0, timeInRange: .empty, sensorUsagePercent: 0
    )
}

/// ViewModel for the Stats screen.
/// Calculates and presents glucose statistics for configurable time periods.
@MainActor
final class StatsViewModel: ObservableObject {
    // MARK: - Published State

    @Published var selectedPeriod: StatsPeriod = .days7
    @Published var stats: GlucoseStats = .empty
    @Published var isLoading: Bool = false
    @Published var unit: GlucoseUnit = .mgdL
    @Published var targetLow: Float = 70
    @Published var targetHigh: Float = 180

    // Daily averages for the chart (one point per day)
    @Published var dailyAverages: [(date: Date, average: Float)] = []

    // MARK: - Dependencies

    private let repository: GlucoseRepository
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(repository: GlucoseRepository) {
        self.repository = repository
        bindRepository()
        recalculate()
    }

    private func bindRepository() {
        repository.$unit
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newUnit in
                self?.unit = newUnit
                self?.recalculate()
            }
            .store(in: &cancellables)

        repository.$targetLow
            .receive(on: DispatchQueue.main)
            .sink { [weak self] low in
                self?.targetLow = low
                self?.recalculate()
            }
            .store(in: &cancellables)

        repository.$targetHigh
            .receive(on: DispatchQueue.main)
            .sink { [weak self] high in
                self?.targetHigh = high
                self?.recalculate()
            }
            .store(in: &cancellables)
    }

    // MARK: - Public Actions

    func setPeriod(_ period: StatsPeriod) {
        selectedPeriod = period
        recalculate()
    }

    func recalculate() {
        isLoading = true

        let readings = repository.getHistory(since: selectedPeriod.startDate)

        guard !readings.isEmpty else {
            stats = .empty
            dailyAverages = []
            isLoading = false
            return
        }

        // All calculations done in mg/dL internally, then we convert final display values
        let values = readings.map { reading -> Float in
            // Convert back to mg/dL if needed for calculations
            if unit == .mmolL {
                return reading.value * GlucoseUnit.conversionFactor
            }
            return reading.value
        }

        let sorted = values.sorted()
        let count = Float(values.count)

        // Basic statistics
        let sum = values.reduce(0, +)
        let average = sum / count
        let median = sorted.count % 2 == 0
            ? (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2.0
            : sorted[sorted.count / 2]
        let minVal = sorted.first ?? 0
        let maxVal = sorted.last ?? 0

        // Standard deviation
        let variance = values.reduce(0) { $0 + ($1 - average) * ($1 - average) } / count
        let sd = sqrt(variance)

        // Coefficient of variation (%)
        let cv = average > 0 ? (sd / average) * 100 : 0

        // GMI (Glucose Management Indicator) — estimated A1C
        // Formula: GMI(%) = 3.31 + 0.02392 * mean glucose (mg/dL)
        let gmi = 3.31 + 0.02392 * average

        // Time in range calculations (all in mg/dL)
        let veryLowCount = values.filter { $0 < 54 }.count
        let lowCount = values.filter { $0 >= 54 && $0 < targetLow }.count
        let inRangeCount = values.filter { $0 >= targetLow && $0 <= targetHigh }.count
        let highCount = values.filter { $0 > targetHigh && $0 <= 250 }.count
        let veryHighCount = values.filter { $0 > 250 }.count

        let total = Float(values.count)
        let tir = TimeInRange(
            veryLow: Float(veryLowCount) / total * 100,
            low: Float(lowCount) / total * 100,
            inRange: Float(inRangeCount) / total * 100,
            high: Float(highCount) / total * 100,
            veryHigh: Float(veryHighCount) / total * 100
        )

        // Sensor usage: expected 1 reading per minute (or per 5 min for some sensors)
        // Use 5-minute intervals as baseline (288 per day)
        let expectedReadings = Float(selectedPeriod.days) * 288.0
        let sensorUsage = min(Float(values.count) / expectedReadings * 100, 100)

        // Convert stats to display unit
        let displayAvg = unit.convert(average)
        let displayMedian = unit.convert(median)
        let displaySD = unit.convert(sd)
        let displayMin = unit.convert(minVal)
        let displayMax = unit.convert(maxVal)

        stats = GlucoseStats(
            average: displayAvg,
            median: displayMedian,
            standardDeviation: displaySD,
            coefficientOfVariation: cv,
            gmi: gmi,
            min: displayMin,
            max: displayMax,
            readingCount: values.count,
            timeInRange: tir,
            sensorUsagePercent: sensorUsage
        )

        // Calculate daily averages
        calculateDailyAverages(readings: readings)

        isLoading = false
    }

    private func calculateDailyAverages(readings: [GlucosePoint]) {
        let calendar = Calendar.current

        // Group readings by day
        var dayGroups: [Date: [Float]] = [:]
        for reading in readings {
            let dayStart = calendar.startOfDay(for: reading.timestamp)
            dayGroups[dayStart, default: []].append(reading.value)
        }

        // Calculate average per day
        dailyAverages = dayGroups.map { (date, values) in
            let avg = values.reduce(0, +) / Float(values.count)
            return (date: date, average: avg)
        }.sorted { $0.date < $1.date }
    }

    // MARK: - Formatted Display Values

    var averageFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return unit.format(stats.average)
    }

    var medianFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return unit.format(stats.median)
    }

    var sdFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return unit.format(stats.standardDeviation)
    }

    var cvFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return String(format: "%.1f%%", stats.coefficientOfVariation)
    }

    var gmiFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return String(format: "%.1f%%", stats.gmi)
    }

    var rangeFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return "\(unit.format(stats.min)) - \(unit.format(stats.max))"
    }

    var readingCountFormatted: String {
        "\(stats.readingCount)"
    }

    var sensorUsageFormatted: String {
        guard stats.readingCount > 0 else { return "--" }
        return String(format: "%.0f%%", stats.sensorUsagePercent)
    }
}
