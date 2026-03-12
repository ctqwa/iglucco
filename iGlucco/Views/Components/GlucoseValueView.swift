// iGlucco - iOS/Mac CGM Monitor
// Views/Components/GlucoseValueView.swift
// Reusable glucose value display with color-coding and trend arrow

import SwiftUI

/// Large glucose value display with color-coded background and trend arrow.
/// Used as the hero element on the Dashboard.
struct GlucoseValueView: View {
    let value: String
    let unit: String
    let trend: GlucoseTrend
    let range: GlucoseRange
    let timeSince: String
    let isStale: Bool

    private var hasValue: Bool {
        value != "--" && !value.isEmpty
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if hasValue {
                    Text(value)
                        .font(.system(size: 72, weight: .bold, design: .rounded))
                        .foregroundStyle(glucoseColor)
                        .opacity(isStale ? 0.5 : 1.0)
                } else {
                    Text("--")
                        .font(.system(size: 56, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if hasValue {
                        TrendArrowView(trend: trend, size: 28, color: glucoseColor)
                    }
                    Text(unit)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(timeSince)
                .font(.caption)
                .foregroundStyle(isStale ? .red : .secondary)
        }
    }

    private var glucoseColor: Color {
        switch range {
        case .low: return .red
        case .inRange: return .green
        case .high: return .orange
        }
    }
}

/// Trend arrow indicator using SF Symbols
struct TrendArrowView: View {
    let trend: GlucoseTrend
    var size: CGFloat = 20
    var color: Color = .primary

    var body: some View {
        Image(systemName: trend.sfSymbol)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(color)
            .accessibilityLabel(trend.description)
    }
}

/// Compact glucose value for lists and secondary displays
struct CompactGlucoseView: View {
    let value: String
    let unit: String
    let range: GlucoseRange
    let timestamp: Date

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(rangeColor)
                .frame(width: 8, height: 8)

            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(rangeColor)

            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)

            Spacer()

            Text(timestamp, style: .time)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var rangeColor: Color {
        switch range {
        case .low: return .red
        case .inRange: return .green
        case .high: return .orange
        }
    }
}

/// Sensor status badge with icon and colored indicator
struct SensorStatusBadge: View {
    let status: SensorStatus
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)

            if !compact {
                Text(status.displayName)
                    .font(.caption)
                    .foregroundStyle(statusColor)
            }
        }
        .padding(.horizontal, compact ? 4 : 8)
        .padding(.vertical, 2)
        .background(statusColor.opacity(0.15))
        .clipShape(Capsule())
    }

    private var statusColor: Color {
        switch status {
        case .active: return .green
        case .warmingUp: return .blue
        case .expiringSoon: return .orange
        case .expired: return .red
        case .error: return .red
        case .notStarted: return .gray
        case .unknown: return .gray
        }
    }
}

/// Sensor info card showing type, days remaining, and progress
struct SensorInfoCard: View {
    let sensor: SensorInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: sensor.type.sfSymbol)
                    .font(.title3)
                    .foregroundStyle(.tint)

                VStack(alignment: .leading, spacing: 2) {
                    Text(sensor.type.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(sensor.serial.suffix(8))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                SensorStatusBadge(status: sensor.status)
            }

            if sensor.status.isUsable {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Day \(sensor.daysDisplay)")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Text("\(sensor.daysRemaining)d remaining")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: Double(sensor.progress))
                        .tint(progressColor)
                }
            }
        }
        .padding()
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var progressColor: Color {
        if sensor.progress > 0.9 { return .red }
        if sensor.progress > 0.7 { return .orange }
        return .green
    }
}

/// Range indicator bar showing low/in-range/high thresholds
struct RangeIndicatorBar: View {
    let targetLow: Float
    let targetHigh: Float
    let unit: GlucoseUnit
    let currentValue: Float?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                // Background bar segments
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.red.opacity(0.3))
                        .frame(width: geo.size.width * lowFraction)
                    Rectangle()
                        .fill(Color.green.opacity(0.3))
                        .frame(width: geo.size.width * inRangeFraction)
                    Rectangle()
                        .fill(Color.orange.opacity(0.3))
                        .frame(width: geo.size.width * highFraction)
                }

                // Current value marker
                if let value = currentValue {
                    let position = markerPosition(value: value, width: geo.size.width)
                    Circle()
                        .fill(.primary)
                        .frame(width: 8, height: 8)
                        .offset(x: position - 4)
                }
            }
        }
        .frame(height: 8)
        .clipShape(Capsule())
    }

    private var maxScale: Float { unit == .mmolL ? 22.2 : 400 }

    private var lowFraction: CGFloat {
        CGFloat(unit.convert(targetLow) / maxScale)
    }

    private var inRangeFraction: CGFloat {
        CGFloat((unit.convert(targetHigh) - unit.convert(targetLow)) / maxScale)
    }

    private var highFraction: CGFloat {
        CGFloat(1.0 - (unit.convert(targetHigh) / maxScale))
    }

    private func markerPosition(value: Float, width: CGFloat) -> CGFloat {
        let fraction = CGFloat(min(max(value / maxScale, 0), 1))
        return width * fraction
    }
}

#Preview("Glucose Value") {
    VStack(spacing: 20) {
        GlucoseValueView(
            value: "120",
            unit: "mg/dL",
            trend: .stable,
            range: .inRange,
            timeSince: "2m ago",
            isStale: false
        )

        GlucoseValueView(
            value: "62",
            unit: "mg/dL",
            trend: .falling,
            range: .low,
            timeSince: "1m ago",
            isStale: false
        )

        GlucoseValueView(
            value: "--",
            unit: "mg/dL",
            trend: .notDetermined,
            range: .inRange,
            timeSince: "15m ago",
            isStale: true
        )
    }
    .padding()
}

#Preview("Components") {
    VStack(spacing: 16) {
        SensorStatusBadge(status: .active)
        SensorStatusBadge(status: .warmingUp)
        SensorStatusBadge(status: .expired)

        CompactGlucoseView(
            value: "145",
            unit: "mg/dL",
            range: .inRange,
            timestamp: Date()
        )
        .padding(.horizontal)
    }
}
