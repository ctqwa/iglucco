// iGlucco - iOS/Mac CGM Monitor
// Views/Charts/GlucoseChartView.swift
// Swift Charts glucose line chart with time range selector and target range overlay.
// Supports 3 independent chart lines: Auto (calibrated), Raw (sensor), Delta (calibration offset).

import SwiftUI
import Charts

/// Main glucose chart with time range selector, target range overlay, and color-coded points.
/// Supports 3 independently toggled chart lines:
/// - Auto (green gradient, solid, 2pt): calibrated glucose (`point.value`)
/// - Raw (red/orange, solid, 1.5pt): raw sensor reading (`point.rawValue`), filtered to exclude fake values
/// - Delta (blue, dashed, 1pt): calibration offset = auto - raw
struct GlucoseChartView: View {
    let data: [GlucosePoint]
    let targetLow: Float
    let targetHigh: Float
    let unit: GlucoseUnit
    var showAuto: Bool = true
    var showRaw: Bool = false
    var showDelta: Bool = false
    @Binding var selectedTimeRange: TimeRange
    var colorForValue: (Float) -> Color = { _ in .green }

    @State private var selectedPoint: GlucosePoint?
    @State private var rawSelectedDate: Date?

    var body: some View {
        VStack(spacing: 8) {
            // Time range picker
            timeRangePicker

            // Chart
            if data.isEmpty {
                emptyState
            } else {
                chart
                    .frame(height: 220)
            }

            // Selected point detail
            if let point = selectedPoint {
                selectedPointDetail(point)
            }
        }
    }

    // MARK: - Filtered Data

    /// Data points where raw and auto values genuinely differ.
    /// Excludes F003 live data (rawValue == value) and zero rawValues.
    private var rawFilteredData: [GlucosePoint] {
        data.filter { point in
            point.rawValue > 0 && abs(point.value - point.rawValue) > 0.1
        }
    }

    // MARK: - Chart

    @ViewBuilder
    private var chart: some View {
        Chart {
            // Target range band
            RectangleMark(
                xStart: .value("Start", chartStartDate),
                xEnd: .value("End", Date()),
                yStart: .value("Low", unit.convert(targetLow)),
                yEnd: .value("High", unit.convert(targetHigh))
            )
            .foregroundStyle(.green.opacity(0.1))

            // Low threshold line
            RuleMark(y: .value("Target Low", unit.convert(targetLow)))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
                .foregroundStyle(.red.opacity(0.5))

            // High threshold line
            RuleMark(y: .value("Target High", unit.convert(targetHigh)))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
                .foregroundStyle(.orange.opacity(0.5))

            // Auto line (calibrated glucose) — green gradient, solid, 2pt
            if showAuto {
                ForEach(data.filter { $0.value > 0 }) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.value),
                        series: .value("Series", "Auto")
                    )
                    .foregroundStyle(.linearGradient(
                        colors: [.red, .green, .green, .orange],
                        startPoint: .bottom,
                        endPoint: .top
                    ))
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                }

                // Auto data points (dots)
                ForEach(data.filter { $0.value > 0 }) { point in
                    PointMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.value)
                    )
                    .foregroundStyle(colorForValue(point.value))
                    .symbolSize(data.count > 100 ? 8 : 20)
                }
            }

            // Raw line (sensor electrode reading) — orange, solid, 1.5pt
            if showRaw && !rawFilteredData.isEmpty {
                ForEach(rawFilteredData) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.rawValue),
                        series: .value("Series", "Raw")
                    )
                    .foregroundStyle(.orange.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                    .interpolationMethod(.catmullRom)
                }
            }

            // Delta line (calibration offset = auto - raw) — blue, dashed, 1pt
            if showDelta && !rawFilteredData.isEmpty {
                ForEach(rawFilteredData) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.value - point.rawValue),
                        series: .value("Series", "Delta")
                    )
                    .foregroundStyle(.blue.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .interpolationMethod(.catmullRom)
                }
            }

            // Selection indicator
            if let selected = selectedPoint {
                RuleMark(x: .value("Selected", selected.timestamp))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                PointMark(
                    x: .value("Time", selected.timestamp),
                    y: .value("Glucose", selected.value)
                )
                .foregroundStyle(.primary)
                .symbolSize(60)
            }
        }
        .chartYScale(domain: yAxisRange)
        .chartXScale(domain: chartStartDate...Date())
        .chartXAxis {
            AxisMarks(values: .stride(by: xAxisStride, count: xAxisStrideCount)) { value in
                AxisGridLine()
                AxisValueLabel(format: xAxisFormat)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                updateSelectedPoint(at: drag.location, proxy: proxy, geometry: geometry)
                            }
                            .onEnded { _ in
                                selectedPoint = nil
                                rawSelectedDate = nil
                            }
                    )
            }
        }
    }

    // MARK: - Time Range Picker

    private var timeRangePicker: some View {
        HStack(spacing: 4) {
            ForEach(TimeRange.allCases, id: \.self) { range in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedTimeRange = range
                    }
                } label: {
                    Text(range.rawValue)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(selectedTimeRange == range ? Color.accentColor : Color.clear)
                        .foregroundStyle(selectedTimeRange == range ? .white : .secondary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal)
    }

    // MARK: - Selected Point Detail

    private func selectedPointDetail(_ point: GlucosePoint) -> some View {
        let hasDistinctRaw = point.rawValue > 0 && abs(point.value - point.rawValue) > 0.1

        return VStack(spacing: 4) {
            HStack {
                // Auto value (always shown)
                Text(unit.format(point.value))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(colorForValue(point.value))

                if showAuto {
                    Text("Auto")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                // Raw value
                if showRaw && hasDistinctRaw {
                    Text("|")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(unit.format(point.rawValue))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.orange)
                    Text("Raw")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                // Delta value
                if showDelta && hasDistinctRaw {
                    Text("|")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    let delta = point.value - point.rawValue
                    let sign = delta >= 0 ? "+" : ""
                    Text("\(sign)\(unit.format(abs(delta)))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.blue)
                    Text("Delta")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(unit.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Text(point.timestamp, format: .dateTime.hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Data")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Glucose readings will appear here once your sensor starts sending data.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    private var chartStartDate: Date {
        Date().addingTimeInterval(-selectedTimeRange.timeInterval)
    }

    private var yAxisRange: ClosedRange<Float> {
        var allValues: [Float] = []

        if showAuto {
            allValues.append(contentsOf: data.filter { $0.value > 0 }.map(\.value))
        }
        if showRaw {
            allValues.append(contentsOf: rawFilteredData.map(\.rawValue))
        }
        if showDelta {
            allValues.append(contentsOf: rawFilteredData.map { $0.value - $0.rawValue })
        }

        // Fallback if no data or no lines enabled
        if allValues.isEmpty {
            allValues = data.map(\.value)
        }

        let minVal = min(allValues.min() ?? 40, unit.convert(40))
        let maxVal = max(allValues.max() ?? 300, unit.convert(300))
        let padding = (maxVal - minVal) * 0.1
        return (minVal - padding)...(maxVal + padding)
    }

    private var xAxisStride: Calendar.Component {
        switch selectedTimeRange {
        case .h1: return .minute
        case .h3, .h6: return .hour
        case .h12, .h24: return .hour
        case .d3: return .day
        }
    }

    private var xAxisStrideCount: Int {
        switch selectedTimeRange {
        case .h1: return 15
        case .h3: return 1
        case .h6: return 2
        case .h12: return 3
        case .h24: return 6
        case .d3: return 1
        }
    }

    private var xAxisFormat: Date.FormatStyle {
        switch selectedTimeRange {
        case .h1, .h3, .h6, .h12:
            return .dateTime.hour().minute()
        case .h24, .d3:
            return .dateTime.weekday(.abbreviated).hour()
        }
    }

    private func updateSelectedPoint(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        let xPosition = location.x - geometry[proxy.plotFrame!].origin.x
        guard let date: Date = proxy.value(atX: xPosition) else { return }
        rawSelectedDate = date

        // Find closest data point
        let closest = data.min(by: {
            abs($0.timestamp.timeIntervalSince(date)) < abs($1.timestamp.timeIntervalSince(date))
        })
        selectedPoint = closest
    }
}

#Preview {
    let sampleData = (0..<50).map { i -> GlucosePoint in
        let auto = Float.random(in: 80...200)
        return GlucosePoint(
            value: auto,
            rawValue: auto - Float.random(in: 5...15),
            timestamp: Date().addingTimeInterval(TimeInterval(-i * 180)),
            rate: Float.random(in: -2...2),
            sensorSerial: "ABC123"
        )
    }

    GlucoseChartView(
        data: sampleData,
        targetLow: 70,
        targetHigh: 180,
        unit: .mgdL,
        showAuto: true,
        showRaw: true,
        showDelta: true,
        selectedTimeRange: .constant(.h3)
    )
    .padding()
}
