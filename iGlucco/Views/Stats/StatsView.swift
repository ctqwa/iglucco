// iGlucco - iOS/Mac CGM Monitor
// Views/Stats/StatsView.swift
// Statistics screen: time-in-range donut, averages, GMI, CV, range

import SwiftUI
import Charts

/// Statistics screen showing time-in-range, averages, GMI, and other metrics.
struct StatsView: View {
    @ObservedObject var viewModel: StatsViewModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // Period selector
                    periodPicker

                    if viewModel.isLoading {
                        ProgressView()
                            .frame(height: 200)
                    } else if viewModel.stats.readingCount == 0 {
                        emptyState
                    } else {
                        // Time in range donut
                        timeInRangeSection

                        // Key metrics grid
                        metricsGrid

                        // Daily averages chart
                        if !viewModel.dailyAverages.isEmpty {
                            dailyAveragesChart
                        }

                        // Detailed stats
                        detailedStats
                    }

                    Spacer(minLength: 20)
                }
            }
            .navigationTitle("Statistics")
        }
    }

    // MARK: - Period Picker

    private var periodPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(StatsPeriod.allCases) { period in
                    Button {
                        viewModel.setPeriod(period)
                    } label: {
                        Text(period.rawValue)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(periodBackground(for: period))
                            .foregroundStyle(viewModel.selectedPeriod == period ? .white : .primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private func periodBackground(for period: StatsPeriod) -> Color {
        if viewModel.selectedPeriod == period {
            return Color.accentColor
        }
        #if os(iOS)
        return Color(.systemGray5)
        #else
        return Color.gray.opacity(0.15)
        #endif
    }

    // MARK: - Time in Range

    private var timeInRangeSection: some View {
        VStack(spacing: 12) {
            Text("Time in Range")
                .font(.headline)

            HStack(spacing: 24) {
                // Donut chart
                timeInRangeDonut
                    .frame(width: 140, height: 140)

                // Legend
                VStack(alignment: .leading, spacing: 6) {
                    tirLegendRow(color: .red, label: "Very Low", value: viewModel.stats.timeInRange.veryLow)
                    tirLegendRow(color: .orange, label: "Low", value: viewModel.stats.timeInRange.low)
                    tirLegendRow(color: .green, label: "In Range", value: viewModel.stats.timeInRange.inRange)
                    tirLegendRow(color: .yellow, label: "High", value: viewModel.stats.timeInRange.high)
                    tirLegendRow(color: .red.opacity(0.7), label: "Very High", value: viewModel.stats.timeInRange.veryHigh)
                }
            }
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private var timeInRangeDonut: some View {
        let tir = viewModel.stats.timeInRange
        return Chart {
            SectorMark(angle: .value("Very Low", max(tir.veryLow, 0.1)), innerRadius: .ratio(0.6))
                .foregroundStyle(.red)
            SectorMark(angle: .value("Low", max(tir.low, 0.1)), innerRadius: .ratio(0.6))
                .foregroundStyle(.orange)
            SectorMark(angle: .value("In Range", max(tir.inRange, 0.1)), innerRadius: .ratio(0.6))
                .foregroundStyle(.green)
            SectorMark(angle: .value("High", max(tir.high, 0.1)), innerRadius: .ratio(0.6))
                .foregroundStyle(.yellow)
            SectorMark(angle: .value("Very High", max(tir.veryHigh, 0.1)), innerRadius: .ratio(0.6))
                .foregroundStyle(.red.opacity(0.7))
        }
        .chartLegend(.hidden)
        .overlay {
            VStack(spacing: 0) {
                Text("\(Int(tir.inRange))%")
                    .font(.title2.weight(.bold))
                Text("In Range")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func tirLegendRow(color: Color, label: String, value: Float) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption)
            Spacer()
            Text(String(format: "%.1f%%", value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Metrics Grid

    private var metricsGrid: some View {
        LazyVGrid(columns: [
            GridItem(.flexible()),
            GridItem(.flexible()),
        ], spacing: 12) {
            metricCard(title: "Average", value: viewModel.averageFormatted, unit: viewModel.unit.label)
            metricCard(title: "GMI (est. A1C)", value: viewModel.gmiFormatted, unit: "")
            metricCard(title: "Std Dev", value: viewModel.sdFormatted, unit: viewModel.unit.label)
            metricCard(title: "CV", value: viewModel.cvFormatted, unit: "",
                       note: viewModel.stats.coefficientOfVariation <= 36 ? "Stable" : "Unstable")
        }
        .padding(.horizontal)
    }

    private func metricCard(title: String, value: String, unit: String, note: String? = nil) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.title2.weight(.semibold).monospacedDigit())
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let note = note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(note == "Stable" ? .green : .orange)
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Daily Averages Chart

    private var dailyAveragesChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Daily Averages")
                .font(.headline)
                .padding(.horizontal)

            Chart(viewModel.dailyAverages, id: \.date) { entry in
                BarMark(
                    x: .value("Day", entry.date, unit: .day),
                    y: .value("Average", entry.average)
                )
                .foregroundStyle(barColor(for: entry.average))
                .cornerRadius(4)
            }
            .chartYAxis {
                AxisMarks(position: .leading)
            }
            .frame(height: 160)
            .padding(.horizontal)
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private func barColor(for value: Float) -> Color {
        let low = viewModel.unit.convert(viewModel.targetLow)
        let high = viewModel.unit.convert(viewModel.targetHigh)
        if value < low { return .red }
        if value > high { return .orange }
        return .green
    }

    // MARK: - Detailed Stats

    private var detailedStats: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Details")
                .font(.headline)

            Group {
                detailRow(label: "Median", value: viewModel.medianFormatted, unit: viewModel.unit.label)
                detailRow(label: "Range", value: viewModel.rangeFormatted, unit: "")
                detailRow(label: "Readings", value: viewModel.readingCountFormatted, unit: "")
                detailRow(label: "Sensor Usage", value: viewModel.sensorUsageFormatted, unit: "")
            }
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private func detailRow(label: String, value: String, unit: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            HStack(spacing: 2) {
                Text(value)
                    .font(.subheadline.monospacedDigit())
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.pie")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("No Statistics Yet")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Statistics will appear after your sensor starts sending glucose data.")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
    }
}

#Preview {
    let repo = GlucoseRepository()
    let vm = StatsViewModel(repository: repo)
    StatsView(viewModel: vm)
}
