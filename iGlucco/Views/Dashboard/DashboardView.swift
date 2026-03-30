// iGlucco - iOS/Mac CGM Monitor
// Views/Dashboard/DashboardView.swift
// Main dashboard screen with current glucose, chart, sensor info, and alerts

import SwiftUI

/// Primary dashboard screen — the first tab the user sees.
/// Shows current glucose value, trend, chart, sensor info, and active alerts.
struct DashboardView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var showHistory = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    heroHeader

                    // Secondary value (raw or auto) when in combo mode
                    if !viewModel.secondaryGlucose.isEmpty {
                        HStack(spacing: 4) {
                            Text(viewModel.secondaryLabel)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(viewModel.secondaryGlucose)
                                .font(.title3.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(viewModel.currentUnit)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    // Rate info
                    infoRow

                    // Range indicator bar
                    RangeIndicatorBar(
                        targetLow: viewModel.targetLow,
                        targetHigh: viewModel.targetHigh,
                        unit: viewModel.unit,
                        currentValue: Float(viewModel.currentGlucose) ?? nil
                    )
                    .padding(.horizontal)

                    // Glucose chart
                    GlucoseChartView(
                        data: viewModel.chartData,
                        targetLow: viewModel.targetLow,
                        targetHigh: viewModel.targetHigh,
                        unit: viewModel.unit,
                        showAuto: viewModel.chartShowAuto,
                        showRaw: viewModel.chartShowRaw,
                        showDelta: viewModel.chartShowDelta,
                        selectedTimeRange: $viewModel.selectedTimeRange,
                        colorForValue: { viewModel.color(for: $0) }
                    )
                    .padding(.horizontal)

                    // Active alerts
                    if viewModel.hasActiveAlert {
                        alertBanner
                    }

                    if viewModel.sensorType != nil {
                        recentReadingsCard
                    }

                    Spacer(minLength: 20)
                }
            }
            .navigationTitle("Dashboard")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    connectionIndicator
                }
                #else
                ToolbarItem(placement: .automatic) {
                    connectionIndicator
                }
                #endif
            }
            .refreshable {
                viewModel.refreshData()
            }
            .overlay {
                if viewModel.isLoading && viewModel.chartData.isEmpty {
                    ProgressView("Loading...")
                }
            }
            .navigationDestination(isPresented: $showHistory) {
                DashboardHistoryView(viewModel: viewModel)
            }
        }
    }

    // MARK: - Subviews

    private var glucoseHero: some View {
        GlucoseValueView(
            value: viewModel.currentGlucose,
            unit: viewModel.currentUnit,
            trend: viewModel.currentTrend,
            range: viewModel.glucoseRange,
            timeSince: viewModel.timeSinceLastReading,
            isStale: viewModel.isStale
        )
        .padding(.top, 8)
    }

    private var heroHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            glucoseHero
                .frame(maxWidth: .infinity)

            if viewModel.sensorType != nil {
                compactSensorCard
                    .frame(width: 280)
            }
        }
        .padding(.horizontal)
    }

    private var infoRow: some View {
        HStack {
            // Rate of change
            if !viewModel.currentRateString.isEmpty {
                Label {
                    Text(viewModel.currentRateString)
                        .font(.caption.monospacedDigit())
                } icon: {
                    Image(systemName: viewModel.currentTrend.sfSymbol)
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal)
    }

    private var alertBanner: some View {
        VStack(spacing: 8) {
            ForEach(viewModel.activeAlerts.prefix(3)) { alert in
                HStack(spacing: 8) {
                    Image(systemName: alert.alertType.sfSymbol)
                        .foregroundStyle(alertColor(for: alert.alertType))
                    Text(alert.message)
                        .font(.subheadline)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(alertColor(for: alert.alertType).opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal)
    }

    private var sensorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: viewModel.sensorType?.sfSymbol ?? "sensor.tag.radiowaves.forward")
                    .foregroundStyle(.tint)
                Text(viewModel.sensorName)
                    .font(.subheadline.weight(.medium))
                Spacer()
                SensorStatusBadge(status: viewModel.sensorStatus)
            }

            if viewModel.sensorStatus.isUsable {
                HStack {
                    Text("Day \(viewModel.sensorDaysDisplay)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(viewModel.sensorDaysRemaining)d remaining")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ProgressView(value: Double(viewModel.sensorProgress))
                    .tint(viewModel.sensorProgress > 0.9 ? .red : (viewModel.sensorProgress > 0.7 ? .orange : .green))
            }
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private var compactSensorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: viewModel.sensorType?.sfSymbol ?? "sensor.tag.radiowaves.forward")
                    .foregroundStyle(.tint)
                Text(viewModel.sensorName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                SensorStatusBadge(status: viewModel.sensorStatus)
            }

            HStack {
                Text("Day \(viewModel.sensorDaysDisplay)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(viewModel.sensorDaysRemaining)d remaining")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: Double(viewModel.sensorProgress))
                .tint(viewModel.sensorProgress > 0.9 ? .red : (viewModel.sensorProgress > 0.7 ? .orange : .green))
        }
        .padding(14)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var recentReadingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recent Readings")
                    .font(.headline)
                Spacer()
                Button("Full History") {
                    viewModel.loadFullHistory()
                    showHistory = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if viewModel.recentReadings.isEmpty {
                Text("No recent readings")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.recentReadings.enumerated()), id: \.offset) { index, reading in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(viewModel.readingValueText(reading))
                                .font(.body.monospacedDigit().weight(.medium))
                                .foregroundStyle(viewModel.color(for: viewModel.readingPrimaryValue(reading)))
                            Text(viewModel.currentUnit)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(viewModel.readingSubtitle(reading))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)

                        if index < viewModel.recentReadings.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private var connectionIndicator: some View {
        Group {
            switch viewModel.connectionState {
            case .connected:
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.green)
            case .connecting:
                ProgressView()
                    .controlSize(.small)
            case .scanning:
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(.blue)
                    .symbolEffect(.pulse)
            case .disconnected:
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(.secondary)
            case .error:
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
    }

    private func alertColor(for type: AlertType) -> Color {
        switch type {
        case .urgentLow, .urgentHigh: return .red
        case .low, .fallingFast: return .red
        case .high, .risingFast: return .orange
        default: return .yellow
        }
    }
}

private struct DashboardHistoryView: View {
    @ObservedObject var viewModel: DashboardViewModel

    var body: some View {
        List {
            ForEach(Array(viewModel.fullHistoryReadings.enumerated()), id: \.offset) { _, reading in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(viewModel.readingValueText(reading))
                            .font(.body.monospacedDigit().weight(.medium))
                        Text(viewModel.currentUnit)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(reading.timestamp.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let secondary = historySecondary(reading) {
                        Text(secondary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle("History")
        .onAppear {
            viewModel.loadFullHistory()
        }
    }

    private func historySecondary(_ reading: GlucosePoint) -> String? {
        if viewModel.primaryDisplayMode == .raw && reading.value > 0 {
            return "Auto \(viewModel.unit.format(reading.value)) \(viewModel.currentUnit)"
        }

        if viewModel.primaryDisplayMode != .raw && reading.rawValue > 0 && viewModel.chartShowRaw {
            return "Raw \(viewModel.unit.format(reading.rawValue)) \(viewModel.currentUnit)"
        }

        return nil
    }
}

#Preview {
    let repo = GlucoseRepository()
    let ble = BLEManager()
    let vm = DashboardViewModel(repository: repo, bleManager: ble)

    DashboardView(viewModel: vm)
}
