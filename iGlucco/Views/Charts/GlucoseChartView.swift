// iGlucco - iOS/Mac CGM Monitor
// Views/Charts/GlucoseChartView.swift
// Scrollable Swift Charts glucose chart with time range selector, target range overlay,
// statistics summary, and multi-line support (Auto/Raw/Sensor).

import SwiftUI
import Charts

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
    @State private var scrollPosition: Date = Date()

    private var lineWidth: CGFloat { 1.8 }

    var body: some View {
        VStack(spacing: 12) {
            timeRangePicker

            if data.isEmpty {
                emptyState
            } else {
                // Stats bar
                statsBar
                    .padding(.horizontal, 4)

                // Chart
                chartContent
                    .frame(height: 260)
                    .clipped()

                // Scrub detail
                if let point = selectedPoint {
                    selectedPointDetail(point)
                }
            }
        }
    }

    // MARK: - Filtered Data

    private var visibleData: [GlucosePoint] {
        let cutoff = Date().addingTimeInterval(-selectedTimeRange.timeInterval)
        return data.filter { $0.timestamp >= cutoff }
    }

    private var autoData: [GlucosePoint] {
        visibleData.filter { $0.value > 0 }
    }

    private var rawFilteredData: [GlucosePoint] {
        visibleData.filter { $0.rawValue > 0 }
    }

    private var sensorFilteredData: [GlucosePoint] {
        visibleData.filter { $0.sensorGlucose > 0 }
    }

    // MARK: - Stats

    private var statsBar: some View {
        let values = autoData.map(\.value)
        let avg = values.isEmpty ? 0 : values.reduce(0, +) / Float(values.count)
        let inRange = values.isEmpty ? 0 : Float(values.filter {
            $0 >= unit.convert(targetLow) && $0 <= unit.convert(targetHigh)
        }.count) / Float(values.count) * 100
        let lo = values.min() ?? 0
        let hi = values.max() ?? 0

        return HStack(spacing: 16) {
            statPill(label: "AVG", value: unit.format(avg), color: colorForValue(avg))
            statPill(label: "TIR", value: String(format: "%.0f%%", inRange),
                     color: inRange >= 70 ? .green : .orange)
            statPill(label: "LOW", value: unit.format(lo), color: .red.opacity(0.8))
            statPill(label: "HIGH", value: unit.format(hi), color: .orange)
            Spacer()
            Text("\(autoData.count) pts")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .font(.caption2)
    }

    private func statPill(label: String, value: String, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }

    // MARK: - Chart

    @ViewBuilder
    private var chartContent: some View {
        let chartStart = Date().addingTimeInterval(-selectedTimeRange.timeInterval)
        let chartEnd = Date()

        if selectedTimeRange.isScrollable {
            scrollableChart(start: chartStart, end: chartEnd)
        } else {
            staticChart(start: chartStart, end: chartEnd)
        }
    }

    @ViewBuilder
    private func staticChart(start: Date, end: Date) -> some View {
        chartBody
            .chartXScale(domain: start...end)
            .chartYScale(domain: yAxisRange)
            .chartXAxis { xAxisContent }
            .chartYAxis { yAxisContent }
            .chartOverlay { proxy in
                scrubOverlay(proxy: proxy)
            }
    }

    @ViewBuilder
    private func scrollableChart(start: Date, end: Date) -> some View {
        chartBody
            .chartXScale(domain: start...end)
            .chartYScale(domain: yAxisRange)
            .chartScrollableAxes(.horizontal)
            .chartXVisibleDomain(length: selectedTimeRange.visibleWindowSeconds)
            .chartScrollPosition(x: $scrollPosition)
            .chartXAxis { xAxisContent }
            .chartYAxis { yAxisContent }
            .chartOverlay { proxy in
                scrubOverlay(proxy: proxy)
            }
            .onAppear {
                // Scroll to the most recent data
                scrollPosition = Date().addingTimeInterval(TimeInterval(-selectedTimeRange.visibleWindowSeconds))
            }
            .onChange(of: selectedTimeRange) { _, _ in
                scrollPosition = Date().addingTimeInterval(TimeInterval(-selectedTimeRange.visibleWindowSeconds))
            }
    }

    private var chartBody: some View {
        Chart {
            // Target range band
            RectangleMark(
                xStart: .value("Start", Date().addingTimeInterval(-selectedTimeRange.timeInterval)),
                xEnd: .value("End", Date()),
                yStart: .value("Low", unit.convert(targetLow)),
                yEnd: .value("High", unit.convert(targetHigh))
            )
            .foregroundStyle(.green.opacity(0.08))

            // Threshold lines
            RuleMark(y: .value("Target Low", unit.convert(targetLow)))
                .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [5, 4]))
                .foregroundStyle(.red.opacity(0.4))

            RuleMark(y: .value("Target High", unit.convert(targetHigh)))
                .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [5, 4]))
                .foregroundStyle(.orange.opacity(0.4))

            // Auto line
            if showAuto {
                ForEach(autoData) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Glucose", point.value),
                        series: .value("Series", "Auto")
                    )
                    .foregroundStyle(.green)
                    .lineStyle(StrokeStyle(lineWidth: lineWidth))
                    .interpolationMethod(.catmullRom)
                }

                // Point dots for short ranges
                if autoData.count <= 150 {
                    ForEach(autoData) { point in
                        PointMark(
                            x: .value("Time", point.timestamp),
                            y: .value("Glucose", point.value)
                        )
                        .foregroundStyle(colorForValue(point.value))
                        .symbolSize(autoData.count <= 50 ? 16 : 8)
                    }
                }
            }

            // Raw line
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

            // Sensor line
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

            // Selection indicator
            if let selected = selectedPoint {
                RuleMark(x: .value("Selected", selected.timestamp))
                    .foregroundStyle(.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                if showAuto && selected.value > 0 {
                    PointMark(
                        x: .value("Time", selected.timestamp),
                        y: .value("Glucose", selected.value)
                    )
                    .foregroundStyle(.green)
                    .symbolSize(60)
                }
                if showRaw && selected.rawValue > 0 {
                    PointMark(
                        x: .value("Time", selected.timestamp),
                        y: .value("Glucose", selected.rawValue)
                    )
                    .foregroundStyle(.orange)
                    .symbolSize(60)
                }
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
    }

    // MARK: - Axes

    @AxisContentBuilder
    private var xAxisContent: some AxisContent {
        AxisMarks(values: .stride(by: xAxisStride, count: xAxisStrideCount)) { value in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.3))
                .foregroundStyle(.secondary.opacity(0.3))
            AxisValueLabel(format: xAxisFormat)
                .font(.caption2)
        }
    }

    @AxisContentBuilder
    private var yAxisContent: some AxisContent {
        AxisMarks(position: .leading) { value in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.3))
                .foregroundStyle(.secondary.opacity(0.3))
            AxisValueLabel()
                .font(.caption2)
        }
    }

    // MARK: - Time Range Picker

    private var timeRangePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(TimeRange.allCases, id: \.self) { range in
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedTimeRange = range
                        }
                    } label: {
                        Text(range.rawValue)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                selectedTimeRange == range
                                    ? Color.accentColor
                                    : Color.platformSecondaryBackground
                            )
                            .foregroundStyle(selectedTimeRange == range ? .white : .secondary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    // MARK: - Scrub Overlay

    private func scrubOverlay(proxy: ChartProxy) -> some View {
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

    // MARK: - Selected Point Detail

    private func selectedPointDetail(_ point: GlucosePoint) -> some View {
        HStack {
            if showAuto && point.value > 0 {
                HStack(spacing: 2) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text(unit.format(point.value))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(colorForValue(point.value))
                }
            }

            if showRaw && point.rawValue > 0 {
                if showAuto { Text("|").font(.caption2).foregroundStyle(.quaternary) }
                HStack(spacing: 2) {
                    Circle().fill(.orange).frame(width: 6, height: 6)
                    Text(unit.format(point.rawValue))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }

            if showDelta && point.sensorGlucose > 0 {
                if showAuto || showRaw { Text("|").font(.caption2).foregroundStyle(.quaternary) }
                HStack(spacing: 2) {
                    Circle().fill(.blue).frame(width: 6, height: 6)
                    Text(unit.format(point.sensorGlucose))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.blue)
                }
            }

            Text(unit.label)
                .font(.caption2)
                .foregroundStyle(.tertiary)

            Spacer()

            Text(point.timestamp, format: scrubDateFormat)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 4)
    }

    private var scrubDateFormat: Date.FormatStyle {
        switch selectedTimeRange {
        case .h1, .h3, .h6, .h12:
            return .dateTime.hour().minute()
        default:
            return .dateTime.month(.abbreviated).day().hour().minute()
        }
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
        .frame(height: 260)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Helpers

    private var yAxisRange: ClosedRange<Float> {
        var allValues: [Float] = []
        if showAuto { allValues.append(contentsOf: autoData.map(\.value)) }
        if showRaw { allValues.append(contentsOf: rawFilteredData.map(\.rawValue)) }
        if showDelta { allValues.append(contentsOf: sensorFilteredData.map(\.sensorGlucose)) }
        if allValues.isEmpty { allValues = visibleData.map(\.value) }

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
        case .w1, .w2, .all: return .day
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
        case .w1: return 1
        case .w2: return 2
        case .all: return 3
        }
    }

    private var xAxisFormat: Date.FormatStyle {
        switch selectedTimeRange {
        case .h1, .h3, .h6, .h12:
            return .dateTime.hour().minute()
        case .h24, .d3:
            return .dateTime.weekday(.abbreviated).hour()
        case .w1, .w2, .all:
            return .dateTime.month(.abbreviated).day()
        }
    }

    private func updateSelectedPoint(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        guard let plotFrame = proxy.plotFrame else { return }
        let xPosition = location.x - geometry[plotFrame].origin.x
        guard let date: Date = proxy.value(atX: xPosition) else { return }
        rawSelectedDate = date

        let searchData = visibleData
        let closest = searchData.min(by: {
            abs($0.timestamp.timeIntervalSince(date)) < abs($1.timestamp.timeIntervalSince(date))
        })
        selectedPoint = closest
    }
}

// MARK: - Platform Compatibility

#if os(iOS)
private let secondarySystemBackground = UIColor.secondarySystemBackground
#else
private let secondarySystemBackground = NSColor.controlBackgroundColor
#endif

extension Color {
    fileprivate static var platformSecondaryBackground: Color {
        Color(secondarySystemBackground)
    }
}

#Preview {
    let sampleData = (0..<200).map { i -> GlucosePoint in
        let auto = Float.random(in: 80...200)
        return GlucosePoint(
            value: auto,
            rawValue: auto - Float.random(in: 5...15),
            timestamp: Date().addingTimeInterval(TimeInterval(-i * 300)),
            rate: Float.random(in: -2...2),
            sensorSerial: "ABC123",
            rawI1: Float.random(in: 5...20),
            rawI2: Float.random(in: 20...40),
            sensorGlucose: auto + Float.random(in: -10...5)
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
