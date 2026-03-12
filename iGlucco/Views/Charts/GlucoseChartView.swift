// iGlucco - iOS/Mac CGM Monitor
// Views/Charts/GlucoseChartView.swift
// Swift Charts glucose line chart with time range selector and target range overlay.
// Supports 3 independent chart lines: Auto (calibrated), Raw (electrode), Sensor (pre-cal).

import SwiftUI
import Charts

/// Main glucose chart with time range selector, target range overlay, and color-coded points.
/// Supports 3 independently toggled chart lines:
/// - Auto (green): factory-calibrated glucose (`point.value`) — what the official app shows
/// - Raw (orange): raw electrode reading (`point.rawValue` = i1*10) — live F003 data only
/// - Sensor (blue): pre-calibration sensor glucose (`point.sensorGlucose`) — from brief history
///
/// All lines use the same visual style (solid, uniform width). When only one line is
/// enabled it becomes the primary line. Scrubbing shows values for ALL visible lines.
struct GlucoseChartView: View {
    let data: [GlucosePoint]
    let targetLow: Float
    let targetHigh: Float
    let unit: GlucoseUnit
    var showAuto: Bool = true
    var showRaw: Bool = false
    var showDelta: Bool = false  // internally "delta" but now shows sensorGlucose as absolute line
    @Binding var selectedTimeRange: TimeRange
    var colorForValue: (Float) -> Color = { _ in .green }

    @State private var selectedPoint: GlucosePoint?
    @State private var rawSelectedDate: Date?

    /// The number of enabled lines — used to determine if a single line should be primary.
    private var enabledLineCount: Int {
        (showAuto ? 1 : 0) + (showRaw ? 1 : 0) + (showDelta ? 1 : 0)
    }

    /// Uniform line width for all chart lines.
    private var lineWidth: CGFloat { 2 }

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
                    .clipped()
            }

            // Selected point detail (shows ALL visible lines)
            if let point = selectedPoint {
                selectedPointDetail(point)
            }
        }
    }

    // MARK: - Filtered Data

    /// Data points that have raw/pre-cal data for the Raw chart line.
    /// Live: rawValue = i1*10 (electrode ADC). History: rawValue = sensorGlucose (pre-cal from 0x24).
    private var rawFilteredData: [GlucosePoint] {
        data.filter { $0.rawValue > 0 }
    }

    /// Data points that have pre-calibration sensor glucose (sensorGlucose > 0).
    private var sensorFilteredData: [GlucosePoint] {
        data.filter { $0.sensorGlucose > 0 }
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

            // Auto line (calibrated glucose) — green, solid, uniform width
            if showAuto {
                ForEach(data.filter { $0.value > 0 }) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.value),
                        series: .value("Series", "Auto")
                    )
                    .foregroundStyle(.green)
                    .lineStyle(StrokeStyle(lineWidth: lineWidth))
                    .interpolationMethod(.catmullRom)
                }

                // Data point dots (small, only when not too many points)
                if data.count <= 100 {
                    ForEach(data.filter { $0.value > 0 }) { point in
                        PointMark(
                            x: .value("Time", point.timestamp),
                            y: .value("Glucose", point.value)
                        )
                        .foregroundStyle(colorForValue(point.value))
                        .symbolSize(16)
                    }
                }
            }

            // Raw line (sensor electrode reading) — orange, solid, uniform width
            if showRaw && !rawFilteredData.isEmpty {
                ForEach(rawFilteredData) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.rawValue),
                        series: .value("Series", "Raw")
                    )
                    .foregroundStyle(.orange)
                    .lineStyle(StrokeStyle(lineWidth: lineWidth))
                    .interpolationMethod(.catmullRom)
                }
            }

            // Sensor line (pre-calibration glucose = sensorGlucose) — blue, solid, uniform width
            if showDelta && !sensorFilteredData.isEmpty {
                ForEach(sensorFilteredData) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.sensorGlucose),
                        series: .value("Series", "Sensor")
                    )
                    .foregroundStyle(.blue)
                    .lineStyle(StrokeStyle(lineWidth: lineWidth))
                    .interpolationMethod(.catmullRom)
                }
            }

            // Selection indicator — vertical rule + dot for each visible line
            if let selected = selectedPoint {
                RuleMark(x: .value("Selected", selected.timestamp))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                // Auto dot
                if showAuto && selected.value > 0 {
                    PointMark(
                        x: .value("Time", selected.timestamp),
                        y: .value("Glucose", selected.value)
                    )
                    .foregroundStyle(.green)
                    .symbolSize(60)
                }

                // Raw dot
                if showRaw && selected.rawValue > 0 {
                    PointMark(
                        x: .value("Time", selected.timestamp),
                        y: .value("Glucose", selected.rawValue)
                    )
                    .foregroundStyle(.orange)
                    .symbolSize(60)
                }

                // Sensor dot (pre-calibration glucose)
                if showDelta && selected.sensorGlucose > 0 {
                    PointMark(
                        x: .value("Time", selected.timestamp),
                        y: .value("Glucose", selected.sensorGlucose)
                    )
                    .foregroundStyle(.blue)
                    .symbolSize(60)
                }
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

    /// Shows values for ALL visible chart lines at the scrubbed position.
    private func selectedPointDetail(_ point: GlucosePoint) -> some View {
        let hasRaw = point.rawValue > 0
        let hasSensor = point.sensorGlucose > 0

        return HStack {
            // Auto value
            if showAuto && point.value > 0 {
                HStack(spacing: 2) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text(unit.format(point.value))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(colorForValue(point.value))
                }
            }

            // Raw value
            if showRaw && hasRaw {
                if showAuto {
                    Text("|").font(.caption).foregroundStyle(.tertiary)
                }
                HStack(spacing: 2) {
                    Circle().fill(.orange).frame(width: 6, height: 6)
                    Text(unit.format(point.rawValue))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }

            // Sensor value (pre-calibration glucose)
            if showDelta && hasSensor {
                if showAuto || showRaw {
                    Text("|").font(.caption).foregroundStyle(.tertiary)
                }
                HStack(spacing: 2) {
                    Circle().fill(.blue).frame(width: 6, height: 6)
                    Text(unit.format(point.sensorGlucose))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.blue)
                }
            }

            Text(unit.label)
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Text(point.timestamp, format: .dateTime.hour().minute())
                .font(.caption)
                .foregroundStyle(.secondary)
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
            allValues.append(contentsOf: sensorFilteredData.map(\.sensorGlucose))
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
            sensorSerial: "ABC123",
            rawI1: Float.random(in: 5...20),
            rawI2: Float.random(in: 20...40),
            sensorGlucose: auto + Float.random(in: -10...5)  // pre-cal value near auto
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
