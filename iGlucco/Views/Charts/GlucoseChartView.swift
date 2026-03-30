// iGlucco - iOS/Mac CGM Monitor
// Views/Charts/GlucoseChartView.swift
// Custom Canvas-based glucose chart: pan, pinch-to-zoom, scrub crosshair,
// three independent lines (Auto/Raw/Sensor), target range overlay, adaptive axes.

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Chart Viewport

/// The visible time window. Central piece of chart state.
private struct ChartViewport: Equatable {
    var startDate: Date
    var endDate: Date
    let dataStartDate: Date
    let dataEndDate: Date

    static let minDuration: TimeInterval = 5 * 60       // 5 min min zoom
    static let maxDuration: TimeInterval = 30 * 86400    // 30 days max zoom

    var duration: TimeInterval { endDate.timeIntervalSince(startDate) }

    var center: Date {
        Date(timeIntervalSince1970: startDate.timeIntervalSince1970 + duration / 2)
    }

    mutating func pan(deltaX: CGFloat, plotWidth: CGFloat) {
        guard plotWidth > 0 else { return }
        let secondsPerPixel = duration / Double(plotWidth)
        let shift = Double(deltaX) * secondsPerPixel
        startDate = startDate.addingTimeInterval(shift)
        endDate = endDate.addingTimeInterval(shift)
        clamp()
    }

    mutating func zoom(scale: CGFloat, anchorFraction: CGFloat, plotWidth: CGFloat) {
        guard plotWidth > 0, scale > 0 else { return }
        let newDuration = max(Self.minDuration, min(Self.maxDuration, duration / Double(scale)))
        let anchorTime = startDate.timeIntervalSince1970 + duration * Double(anchorFraction)
        startDate = Date(timeIntervalSince1970: anchorTime - newDuration * Double(anchorFraction))
        endDate = Date(timeIntervalSince1970: anchorTime + newDuration * Double(1 - anchorFraction))
        clamp()
    }

    mutating func clamp() {
        let dur = duration
        let dataEnd = dataEndDate.addingTimeInterval(60)
        if startDate < dataStartDate {
            startDate = dataStartDate
            endDate = startDate.addingTimeInterval(dur)
        }
        if endDate > dataEnd {
            endDate = dataEnd
            startDate = endDate.addingTimeInterval(-dur)
        }
        if startDate < dataStartDate {
            startDate = dataStartDate
        }
    }
}

// MARK: - Coordinate Mapper

/// Pure mapping between data space (Date, Float glucose) and pixel space (CGPoint).
private struct ChartCoordinateMapper {
    let canvasSize: CGSize
    let viewport: ChartViewport
    let yMin: Float
    let yMax: Float

    static let leftInset: CGFloat = 28
    static let bottomInset: CGFloat = 18
    static let topInset: CGFloat = 2
    static let rightInset: CGFloat = 2

    var plotRect: CGRect {
        CGRect(
            x: Self.leftInset,
            y: Self.topInset,
            width: max(canvasSize.width - Self.leftInset - Self.rightInset, 1),
            height: max(canvasSize.height - Self.topInset - Self.bottomInset, 1)
        )
    }

    func xForDate(_ date: Date) -> CGFloat {
        let t = date.timeIntervalSince(viewport.startDate) / viewport.duration
        return plotRect.minX + CGFloat(t) * plotRect.width
    }

    func dateForX(_ x: CGFloat) -> Date {
        let t = Double((x - plotRect.minX) / plotRect.width)
        return viewport.startDate.addingTimeInterval(t * viewport.duration)
    }

    func yForGlucose(_ value: Float) -> CGFloat {
        guard yMax > yMin else { return plotRect.midY }
        let t = CGFloat((value - yMin) / (yMax - yMin))
        return plotRect.maxY - t * plotRect.height
    }
}

// MARK: - Chart Line Data

/// Pre-computed drawable data for each series.
private struct ChartLineData {
    var autoPoints: [CGPoint] = []
    var autoSource: [GlucosePoint] = []
    var autoGaps: Set<Int> = []

    var rawPoints: [CGPoint] = []
    var rawSource: [GlucosePoint] = []
    var rawGaps: Set<Int> = []

    var sensorPoints: [CGPoint] = []
    var sensorSource: [GlucosePoint] = []
    var sensorGaps: Set<Int> = []
}

// MARK: - macOS Scroll/Zoom/Scrub Overlay

#if os(macOS)
/// Transparent NSView that captures scroll wheel (pan), magnify (zoom),
/// and click/drag (scrub) events, passing them to SwiftUI via callbacks.
/// Sits on top of the Canvas so trackpad scroll pans the chart instead of
/// bubbling to a parent ScrollView.
private struct ChartInteractionOverlay: NSViewRepresentable {
    var onPan: (CGFloat) -> Void
    var onZoom: (CGFloat, CGFloat) -> Void
    var onScrubStart: (CGFloat) -> Void
    var onScrubMove: (CGFloat) -> Void
    var onScrubEnd: () -> Void

    func makeNSView(context: Context) -> ChartNSView {
        let view = ChartNSView()
        view.onPan = onPan
        view.onZoom = onZoom
        view.onScrubStart = onScrubStart
        view.onScrubMove = onScrubMove
        view.onScrubEnd = onScrubEnd
        return view
    }

    func updateNSView(_ nsView: ChartNSView, context: Context) {
        nsView.onPan = onPan
        nsView.onZoom = onZoom
        nsView.onScrubStart = onScrubStart
        nsView.onScrubMove = onScrubMove
        nsView.onScrubEnd = onScrubEnd
    }

    final class ChartNSView: NSView {
        var onPan: ((CGFloat) -> Void)?
        var onZoom: ((CGFloat, CGFloat) -> Void)?
        var onScrubStart: ((CGFloat) -> Void)?
        var onScrubMove: ((CGFloat) -> Void)?
        var onScrubEnd: (() -> Void)?
        private var isDragging = false

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        override func scrollWheel(with event: NSEvent) {
            let dx: CGFloat
            if event.hasPreciseScrollingDeltas {
                dx = event.scrollingDeltaX
            } else {
                dx = event.scrollingDeltaX * 10
            }
            if abs(dx) > 0.1 {
                onPan?(dx)
            }
            // Consume — don't let parent ScrollView scroll
        }

        override func magnify(with event: NSEvent) {
            let scale = 1.0 + event.magnification
            let loc = convert(event.locationInWindow, from: nil)
            let frac = bounds.width > 0 ? loc.x / bounds.width : 0.5
            onZoom?(scale, frac)
        }

        override func mouseDown(with event: NSEvent) {
            isDragging = true
            let loc = convert(event.locationInWindow, from: nil)
            onScrubStart?(loc.x)
        }

        override func mouseDragged(with event: NSEvent) {
            if isDragging {
                let loc = convert(event.locationInWindow, from: nil)
                onScrubMove?(loc.x)
            }
        }

        override func mouseUp(with event: NSEvent) {
            if isDragging {
                isDragging = false
                onScrubEnd?()
            }
        }
    }
}
#endif

// MARK: - GlucoseChartView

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

    // Viewport state
    @State private var viewport: ChartViewport?
    @State private var canvasSize: CGSize = .zero

    // iOS gesture state
    @State private var gestureStartViewport: ChartViewport?
    @State private var isScrubbing: Bool = false

    // Scrub state
    @State private var scrubPoint: GlucosePoint?
    @State private var scrubX: CGFloat?

    // Cached data
    @State private var lineData = ChartLineData()
    @State private var lastCacheKey: String = ""
    @State private var sortedDataCache: [GlucosePoint] = []

    // Gap threshold: >10 min between points → line break
    private static let gapThreshold: TimeInterval = 10 * 60

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                timeRangePicker

                Spacer(minLength: 4)

                if !isAtLatestData {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) { goToNow() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 9))
                            Text("Now")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.accentColor.opacity(0.15))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 0)

            if data.isEmpty {
                emptyState
            } else {
                statsBar
                    .padding(.horizontal, 0)

                canvasChart
                    .frame(height: 420)
                    .clipped()

                if let point = scrubPoint {
                    selectedPointDetail(point)
                }
            }
        }
        .onAppear {
            updateSortedDataCache()
            initViewportIfNeeded()
        }
        .onChange(of: selectedTimeRange) { _, newRange in
            withAnimation(.easeInOut(duration: 0.2)) {
                zoomToRange(newRange)
            }
        }
        .onChange(of: data.count) { _, _ in
            updateSortedDataCache()
            updateDataBounds()
        }
    }

    // MARK: - Sorted Data Cache

    private func updateSortedDataCache() {
        if data.count < 2 {
            sortedDataCache = data
            return
        }
        // Check if already sorted ascending
        if data.first!.timestamp <= data.last!.timestamp {
            sortedDataCache = data
        } else {
            sortedDataCache = data.reversed()
        }
    }

    // MARK: - Viewport Management

    private var isAtLatestData: Bool {
        guard let vp = viewport, !sortedDataCache.isEmpty else { return true }
        return vp.endDate.timeIntervalSince(vp.dataEndDate) > -120
    }

    private func initViewportIfNeeded() {
        guard viewport == nil else { return }
        resetViewport(for: selectedTimeRange)
    }

    /// Reset viewport to show the selected time range anchored at the end of data.
    private func resetViewport(for range: TimeRange) {
        let sorted = sortedDataCache
        let dStart = sorted.first?.timestamp ?? Date().addingTimeInterval(-3600)
        let dEnd = sorted.last?.timestamp ?? Date()

        let windowSeconds = TimeInterval(range.visibleWindowSeconds)
        let vEnd = dEnd.addingTimeInterval(60)
        let vStart = vEnd.addingTimeInterval(-windowSeconds)

        viewport = ChartViewport(
            startDate: max(vStart, dStart),
            endDate: vEnd,
            dataStartDate: dStart,
            dataEndDate: dEnd
        )
    }

    /// Zoom to a new range centered on the current viewport center.
    private func zoomToRange(_ range: TimeRange) {
        guard let vp = viewport, !sortedDataCache.isEmpty else {
            resetViewport(for: range)
            return
        }
        let sorted = sortedDataCache
        guard let first = sorted.first, let last = sorted.last else { return }

        let windowSeconds = TimeInterval(range.visibleWindowSeconds)
        let centerTime = vp.center.timeIntervalSince1970

        let newStart = Date(timeIntervalSince1970: centerTime - windowSeconds / 2)
        let newEnd = Date(timeIntervalSince1970: centerTime + windowSeconds / 2)

        var newVP = ChartViewport(
            startDate: newStart,
            endDate: newEnd,
            dataStartDate: first.timestamp,
            dataEndDate: last.timestamp
        )
        newVP.clamp()
        viewport = newVP
    }

    /// Snap viewport to show the latest data.
    private func goToNow() {
        guard let vp = viewport, !sortedDataCache.isEmpty else { return }
        let sorted = sortedDataCache
        guard let first = sorted.first, let last = sorted.last else { return }

        let dur = vp.duration
        let vEnd = last.timestamp.addingTimeInterval(60)
        let vStart = vEnd.addingTimeInterval(-dur)

        viewport = ChartViewport(
            startDate: max(vStart, first.timestamp),
            endDate: vEnd,
            dataStartDate: first.timestamp,
            dataEndDate: last.timestamp
        )
    }

    private func updateDataBounds() {
        guard let vp = viewport else { return }
        let sorted = sortedDataCache
        guard let first = sorted.first, let last = sorted.last else { return }

        let wasAtEnd = vp.endDate.timeIntervalSince(vp.dataEndDate) > -120
        viewport = ChartViewport(
            startDate: wasAtEnd ? last.timestamp.addingTimeInterval(60 - vp.duration) : vp.startDate,
            endDate: wasAtEnd ? last.timestamp.addingTimeInterval(60) : vp.endDate,
            dataStartDate: first.timestamp,
            dataEndDate: last.timestamp
        )
    }

    // MARK: - Interaction Handlers (shared by macOS/iOS)

    private func handlePan(deltaPixels: CGFloat) {
        guard var vp = viewport else { return }
        let mapper = makeMapper(size: canvasSize, viewport: vp)
        vp.pan(deltaX: -deltaPixels, plotWidth: mapper.plotRect.width)
        viewport = vp
    }

    private func handleZoom(scale: CGFloat, anchorFraction: CGFloat) {
        guard var vp = viewport else { return }
        let mapper = makeMapper(size: canvasSize, viewport: vp)
        vp.zoom(scale: scale, anchorFraction: anchorFraction, plotWidth: mapper.plotRect.width)
        viewport = vp
    }

    private func handleScrubAt(_ x: CGFloat) {
        scrubX = x
        guard let vp = viewport else { return }
        let mapper = makeMapper(size: canvasSize, viewport: vp)
        let date = mapper.dateForX(x)

        let sorted = sortedDataCache
        guard !sorted.isEmpty else { return }

        var lo = 0, hi = sorted.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].timestamp < date { lo = mid + 1 } else { hi = mid }
        }
        var best = sorted[lo]
        if lo > 0 {
            let prev = sorted[lo - 1]
            if abs(prev.timestamp.timeIntervalSince(date)) < abs(best.timestamp.timeIntervalSince(date)) {
                best = prev
            }
        }
        scrubPoint = best
    }

    private func handleScrubEnd() {
        scrubX = nil
        scrubPoint = nil
    }

    // MARK: - Canvas Chart

    private var canvasChart: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Canvas { context, canvasSize in
                    guard let vp = viewport else { return }
                    let mapper = makeMapper(size: canvasSize, viewport: vp)

                    // 1. Draw axis labels FIRST (unclipped)
                    drawYAxisLabels(context: &context, mapper: mapper)
                    drawXAxisLabels(context: &context, mapper: mapper)

                    // 2. Draw data in a clipped layer
                    context.drawLayer { ctx in
                        ctx.clip(to: Path(mapper.plotRect))
                        drawTargetBand(context: &ctx, mapper: mapper)
                        drawGrid(context: &ctx, mapper: mapper)
                        drawThresholdLines(context: &ctx, mapper: mapper)

                        if showAuto && !lineData.autoPoints.isEmpty {
                            drawLine(context: &ctx, points: lineData.autoPoints, gaps: lineData.autoGaps, color: .white.opacity(0.92))
                        }
                        if showRaw && !lineData.rawPoints.isEmpty {
                            drawLine(context: &ctx, points: lineData.rawPoints, gaps: lineData.rawGaps, color: .white.opacity(0.5))
                        }
                        if showDelta && !lineData.sensorPoints.isEmpty {
                            drawLine(context: &ctx, points: lineData.sensorPoints, gaps: lineData.sensorGaps, color: .white.opacity(0.28))
                        }
                    }

                    // 3. Scrub crosshair (above data, unclipped)
                    if let sx = scrubX {
                        drawScrubCrosshair(context: &context, mapper: mapper, x: sx)
                    }
                }
                .onChange(of: size) { _, newSize in
                    canvasSize = newSize
                    recomputeLineData()
                }
                .onChange(of: viewport) { _, _ in
                    recomputeLineData()
                }
                .onChange(of: showAuto) { _, _ in recomputeLineData() }
                .onChange(of: showRaw) { _, _ in recomputeLineData() }
                .onChange(of: showDelta) { _, _ in recomputeLineData() }
                .onAppear {
                    canvasSize = size
                    recomputeLineData()
                }

                // Platform-specific interaction overlay
                #if os(macOS)
                ChartInteractionOverlay(
                    onPan: { dx in handlePan(deltaPixels: dx) },
                    onZoom: { scale, anchor in handleZoom(scale: scale, anchorFraction: anchor) },
                    onScrubStart: { x in handleScrubAt(x) },
                    onScrubMove: { x in handleScrubAt(x) },
                    onScrubEnd: { handleScrubEnd() }
                )
                #endif
            }
            #if os(iOS)
            .highPriorityGesture(iosGestures)
            #endif
        }
    }

    // MARK: - iOS Gesture Handling

    #if os(iOS)
    private var iosGestures: some Gesture {
        let panGesture = DragGesture(minimumDistance: 6)
            .onChanged { value in
                if isScrubbing { return }
                if gestureStartViewport == nil {
                    gestureStartViewport = viewport
                }
                guard var vp = gestureStartViewport else { return }
                let mapper = makeMapper(size: canvasSize, viewport: vp)
                vp.pan(deltaX: -value.translation.width, plotWidth: mapper.plotRect.width)
                viewport = vp
            }
            .onEnded { _ in
                if !isScrubbing { gestureStartViewport = nil }
            }

        let zoomGesture = MagnifyGesture()
            .onChanged { value in
                if gestureStartViewport == nil {
                    gestureStartViewport = viewport
                }
                guard var vp = gestureStartViewport else { return }
                let mapper = makeMapper(size: canvasSize, viewport: vp)
                vp.zoom(scale: value.magnification, anchorFraction: 0.5, plotWidth: mapper.plotRect.width)
                viewport = vp
            }
            .onEnded { _ in gestureStartViewport = nil }

        let scrubGesture = LongPressGesture(minimumDuration: 0.15)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                switch value {
                case .second(true, let drag):
                    isScrubbing = true
                    if let drag {
                        handleScrubAt(drag.location.x)
                    }
                default: break
                }
            }
            .onEnded { _ in
                isScrubbing = false
                handleScrubEnd()
                gestureStartViewport = nil
            }

        return SimultaneousGesture(
            SimultaneousGesture(panGesture, zoomGesture),
            scrubGesture
        )
    }
    #endif

    // MARK: - Data Pipeline

    private func makeMapper(size: CGSize, viewport: ChartViewport) -> ChartCoordinateMapper {
        let yRange = computeYRange(viewport: viewport)
        return ChartCoordinateMapper(
            canvasSize: size,
            viewport: viewport,
            yMin: yRange.0,
            yMax: yRange.1
        )
    }

    private func computeYRange(viewport vp: ChartViewport) -> (Float, Float) {
        let sorted = sortedDataCache
        guard !sorted.isEmpty else { return (unit.convert(40), unit.convert(300)) }

        let margin = vp.duration * 0.02
        let visStart = vp.startDate.addingTimeInterval(-margin)
        let visEnd = vp.endDate.addingTimeInterval(margin)

        var lo: Float = unit.convert(300)
        var hi: Float = unit.convert(40)

        for p in sorted {
            if p.timestamp > visEnd { break }
            guard p.timestamp >= visStart else { continue }
            if showAuto && p.value > 0 { lo = min(lo, p.value); hi = max(hi, p.value) }
            if showRaw && p.rawValue > 0 { lo = min(lo, p.rawValue); hi = max(hi, p.rawValue) }
            if showDelta && p.sensorGlucose > 0 { lo = min(lo, p.sensorGlucose); hi = max(hi, p.sensorGlucose) }
        }

        if unit == .mmolL {
            lo = min(lo, 1.0)
            hi = max(hi, 12.0)
        } else {
            lo = min(lo, 18.0)
            hi = max(hi, 216.0)
        }

        let minSpan: Float = unit == .mmolL ? 4.0 : 72.0
        if (hi - lo) < minSpan {
            let mid = (hi + lo) / 2
            lo = mid - minSpan / 2
            hi = mid + minSpan / 2
        }

        let padding = max((hi - lo) * 0.08, unit == .mmolL ? 0.35 : 6)
        return (lo - padding, hi + padding)
    }

    private func recomputeLineData() {
        guard let vp = viewport, canvasSize.width > 0 else { return }

        let key = "\(vp.startDate.timeIntervalSince1970)_\(vp.endDate.timeIntervalSince1970)_\(canvasSize.width)_\(showAuto)_\(showRaw)_\(showDelta)"
        guard key != lastCacheKey else { return }
        lastCacheKey = key

        let mapper = makeMapper(size: canvasSize, viewport: vp)
        let sorted = sortedDataCache

        let margin = vp.duration * 0.05
        let startTime = vp.startDate.addingTimeInterval(-margin)
        let endTime = vp.endDate.addingTimeInterval(margin)
        let slice = binarySlice(sorted, from: startTime, to: endTime)
        let targetPoints = max(Int(mapper.plotRect.width * 3.0), 1600)

        var newData = ChartLineData()

        if showAuto {
            let filtered = slice.filter { $0.value > 0 }
            let ds = downsample(filtered, targetCount: targetPoints, keyPath: \.value)
            newData.autoSource = ds
            newData.autoPoints = ds.map { CGPoint(x: mapper.xForDate($0.timestamp), y: mapper.yForGlucose($0.value)) }
            newData.autoGaps = computeGaps(ds)
        }

        if showRaw {
            let filtered = slice.filter { $0.rawValue > 0 }
            let ds = downsample(filtered, targetCount: targetPoints, keyPath: \.rawValue)
            newData.rawSource = ds
            newData.rawPoints = ds.map { CGPoint(x: mapper.xForDate($0.timestamp), y: mapper.yForGlucose($0.rawValue)) }
            newData.rawGaps = computeGaps(ds)
        }

        if showDelta {
            let filtered = slice.filter { $0.sensorGlucose > 0 }
            let ds = downsample(filtered, targetCount: targetPoints, keyPath: \.sensorGlucose)
            newData.sensorSource = ds
            newData.sensorPoints = ds.map { CGPoint(x: mapper.xForDate($0.timestamp), y: mapper.yForGlucose($0.sensorGlucose)) }
            newData.sensorGaps = computeGaps(ds)
        }

        lineData = newData
    }

    private func computeGaps(_ points: [GlucosePoint]) -> Set<Int> {
        guard points.count > 1 else { return [] }
        var gaps = Set<Int>()
        for i in 1..<points.count {
            if points[i].timestamp.timeIntervalSince(points[i-1].timestamp) > Self.gapThreshold {
                gaps.insert(i)
            }
        }
        return gaps
    }

    private func binarySlice(_ sorted: [GlucosePoint], from: Date, to: Date) -> [GlucosePoint] {
        guard !sorted.isEmpty else { return [] }
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].timestamp < from { lo = mid + 1 } else { hi = mid }
        }
        let startIdx = max(lo - 1, 0)
        lo = startIdx; hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].timestamp <= to { lo = mid + 1 } else { hi = mid }
        }
        return Array(sorted[startIdx..<min(lo, sorted.count)])
    }

    private func downsample(_ points: [GlucosePoint], targetCount: Int, keyPath: KeyPath<GlucosePoint, Float>) -> [GlucosePoint] {
        guard points.count > targetCount else { return points }
        let bucketSize = Double(points.count) / Double(targetCount)
        var result: [GlucosePoint] = []
        result.reserveCapacity(targetCount)
        var i = 0
        while i < points.count {
            let bucketEnd = min(Int(Double(result.count + 1) * bucketSize), points.count)
            guard i < bucketEnd else { break }
            let bucket = points[i..<bucketEnd]
            if let maxP = bucket.max(by: { $0[keyPath: keyPath] < $1[keyPath: keyPath] }),
               let minP = bucket.min(by: { $0[keyPath: keyPath] < $1[keyPath: keyPath] }) {
                if bucket.count > 2 && abs(maxP[keyPath: keyPath] - minP[keyPath: keyPath]) > 0.03 {
                    if minP.timestamp < maxP.timestamp {
                        result.append(minP); result.append(maxP)
                    } else {
                        result.append(maxP); result.append(minP)
                    }
                } else {
                    result.append(points[bucket.startIndex + bucket.count / 2])
                }
            }
            i = bucketEnd
        }
        return result
    }

    // MARK: - Drawing

    private func drawTargetBand(context: inout GraphicsContext, mapper: ChartCoordinateMapper) {
        let yLo = mapper.yForGlucose(unit.convert(targetLow))
        let yHi = mapper.yForGlucose(unit.convert(targetHigh))
        let rect = CGRect(
            x: mapper.plotRect.minX,
            y: min(yLo, yHi),
            width: mapper.plotRect.width,
            height: abs(yLo - yHi)
        )
        context.fill(Path(rect), with: .color(.white.opacity(0.06)))
    }

    private func drawGrid(context: inout GraphicsContext, mapper: ChartCoordinateMapper) {
        let gridStyle = StrokeStyle(lineWidth: 0.3)
        let gridColor: Color = .secondary.opacity(0.15)

        let yStep = niceYStep(yMin: mapper.yMin, yMax: mapper.yMax)
        var yVal = (ceil(mapper.yMin / yStep)) * yStep
        while yVal <= mapper.yMax {
            let y = mapper.yForGlucose(yVal)
            if y >= mapper.plotRect.minY && y <= mapper.plotRect.maxY {
                var path = Path()
                path.move(to: CGPoint(x: mapper.plotRect.minX, y: y))
                path.addLine(to: CGPoint(x: mapper.plotRect.maxX, y: y))
                context.stroke(path, with: .color(gridColor), style: gridStyle)
            }
            yVal += yStep
        }

        let (stride, _) = xAxisParams(for: mapper.viewport.duration)
        let firstTick = ceil(mapper.viewport.startDate.timeIntervalSince1970 / stride) * stride
        var t = firstTick
        while t <= mapper.viewport.endDate.timeIntervalSince1970 {
            let x = mapper.xForDate(Date(timeIntervalSince1970: t))
            if x >= mapper.plotRect.minX && x <= mapper.plotRect.maxX {
                var path = Path()
                path.move(to: CGPoint(x: x, y: mapper.plotRect.minY))
                path.addLine(to: CGPoint(x: x, y: mapper.plotRect.maxY))
                context.stroke(path, with: .color(gridColor), style: gridStyle)
            }
            t += stride
        }
    }

    private func drawThresholdLines(context: inout GraphicsContext, mapper: ChartCoordinateMapper) {
        let dashStyle = StrokeStyle(lineWidth: 0.8, dash: [5, 4])

        let yLo = mapper.yForGlucose(unit.convert(targetLow))
        if yLo >= mapper.plotRect.minY && yLo <= mapper.plotRect.maxY {
            var path = Path()
            path.move(to: CGPoint(x: mapper.plotRect.minX, y: yLo))
            path.addLine(to: CGPoint(x: mapper.plotRect.maxX, y: yLo))
            context.stroke(path, with: .color(.red.opacity(0.4)), style: dashStyle)
        }

        let yHi = mapper.yForGlucose(unit.convert(targetHigh))
        if yHi >= mapper.plotRect.minY && yHi <= mapper.plotRect.maxY {
            var path = Path()
            path.move(to: CGPoint(x: mapper.plotRect.minX, y: yHi))
            path.addLine(to: CGPoint(x: mapper.plotRect.maxX, y: yHi))
            context.stroke(path, with: .color(.orange.opacity(0.4)), style: dashStyle)
        }
    }

    private func drawLine(context: inout GraphicsContext, points: [CGPoint], gaps: Set<Int>, color: Color) {
        guard points.count >= 2 else { return }
        var path = Path()
        path.move(to: points[0])
        for i in 1..<points.count {
            if gaps.contains(i) {
                path.move(to: points[i])
            } else {
                path.addLine(to: points[i])
            }
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
    }

    private func drawYAxisLabels(context: inout GraphicsContext, mapper: ChartCoordinateMapper) {
        let yStep = niceYStep(yMin: mapper.yMin, yMax: mapper.yMax)
        var yVal = (ceil(mapper.yMin / yStep)) * yStep
        while yVal <= mapper.yMax {
            let y = mapper.yForGlucose(yVal)
            if y >= mapper.plotRect.minY && y <= mapper.plotRect.maxY {
                let label = unit.format(yVal)
                let text = Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
                context.draw(
                    context.resolve(text),
                    at: CGPoint(x: ChartCoordinateMapper.leftInset - 6, y: y),
                    anchor: .trailing
                )
            }
            yVal += yStep
        }
    }

    private func drawXAxisLabels(context: inout GraphicsContext, mapper: ChartCoordinateMapper) {
        let (stride, formatter) = xAxisParams(for: mapper.viewport.duration)
        let firstTick = ceil(mapper.viewport.startDate.timeIntervalSince1970 / stride) * stride
        var t = firstTick
        let y = mapper.canvasSize.height - 4
        while t <= mapper.viewport.endDate.timeIntervalSince1970 {
            let x = mapper.xForDate(Date(timeIntervalSince1970: t))
            if x >= mapper.plotRect.minX && x <= mapper.plotRect.maxX {
                let date = Date(timeIntervalSince1970: t)
                let label = formatter.string(from: date)
                let text = Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
                context.draw(context.resolve(text), at: CGPoint(x: x, y: y), anchor: .bottom)
            }
            t += stride
        }
    }

    private func drawScrubCrosshair(context: inout GraphicsContext, mapper: ChartCoordinateMapper, x: CGFloat) {
        let dashStyle = StrokeStyle(lineWidth: 1, dash: [3, 3])
        var path = Path()
        path.move(to: CGPoint(x: x, y: mapper.plotRect.minY))
        path.addLine(to: CGPoint(x: x, y: mapper.plotRect.maxY))
        context.stroke(path, with: .color(.secondary.opacity(0.6)), style: dashStyle)

        guard let point = scrubPoint else { return }
        let dotSize: CGFloat = 8

        if showAuto && point.value > 0 {
            let py = mapper.yForGlucose(point.value)
            let px = mapper.xForDate(point.timestamp)
            context.fill(Circle().path(in: CGRect(x: px - dotSize/2, y: py - dotSize/2, width: dotSize, height: dotSize)), with: .color(.green))
        }
        if showRaw && point.rawValue > 0 {
            let py = mapper.yForGlucose(point.rawValue)
            let px = mapper.xForDate(point.timestamp)
            context.fill(Circle().path(in: CGRect(x: px - dotSize/2, y: py - dotSize/2, width: dotSize, height: dotSize)), with: .color(.orange))
        }
        if showDelta && point.sensorGlucose > 0 {
            let py = mapper.yForGlucose(point.sensorGlucose)
            let px = mapper.xForDate(point.timestamp)
            context.fill(Circle().path(in: CGRect(x: px - dotSize/2, y: py - dotSize/2, width: dotSize, height: dotSize)), with: .color(.blue))
        }
    }

    // MARK: - Axis Helpers

    private func niceYStep(yMin: Float, yMax: Float) -> Float {
        let range = yMax - yMin
        guard range > 0 else { return 20 }
        let rawStep = range / 6
        if unit == .mmolL {
            if rawStep < 0.5 { return 0.5 }
            if rawStep < 1 { return 1 }
            if rawStep < 2 { return 2 }
            return 5
        } else {
            if rawStep < 10 { return 10 }
            if rawStep < 20 { return 20 }
            if rawStep < 50 { return 50 }
            return 100
        }
    }

    private func xAxisParams(for duration: TimeInterval) -> (stride: TimeInterval, formatter: DateFormatter) {
        let fmt = DateFormatter()
        switch duration {
        case ..<(15 * 60):
            fmt.dateFormat = "HH:mm"
            return (2 * 60, fmt)
        case ..<(1 * 3600):
            fmt.dateFormat = "HH:mm"
            return (10 * 60, fmt)
        case ..<(4 * 3600):
            fmt.dateFormat = "HH:mm"
            return (30 * 60, fmt)
        case ..<(12 * 3600):
            fmt.dateFormat = "HH:mm"
            return (2 * 3600, fmt)
        case ..<(2 * 86400):
            fmt.dateFormat = "EEE HH"
            return (6 * 3600, fmt)
        case ..<(7 * 86400):
            fmt.dateFormat = "MMM d"
            return (86400, fmt)
        default:
            fmt.dateFormat = "MMM d"
            return (2 * 86400, fmt)
        }
    }

    // MARK: - Stats Bar

    private var statsBar: some View {
        let values = visibleValues
        let avg = values.isEmpty ? Float(0) : values.reduce(0, +) / Float(values.count)
        let inRange = values.isEmpty ? Float(0) : Float(values.filter {
            $0 >= unit.convert(targetLow) && $0 <= unit.convert(targetHigh)
        }.count) / Float(values.count) * 100
        let lo = values.min() ?? 0
        let hi = values.max() ?? 0

        return HStack(spacing: 16) {
            statPill(label: "AVG", value: unit.format(avg), color: .primary)
            statPill(label: "TIR", value: String(format: "%.0f%%", inRange),
                     color: .secondary)
            statPill(label: "LOW", value: unit.format(lo), color: .red.opacity(0.8))
            statPill(label: "HIGH", value: unit.format(hi), color: .orange)
            Spacer()
            Text("\(values.count) pts")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .font(.caption2)
    }

    private var visibleValues: [Float] {
        guard let vp = viewport else { return [] }
        let slice = binarySlice(sortedDataCache, from: vp.startDate, to: vp.endDate)
        return slice.compactMap { point in
            if showAuto, point.value > 0 { return point.value }
            if showRaw, point.rawValue > 0 { return point.rawValue }
            if showDelta, point.sensorGlucose > 0 { return point.sensorGlucose }
            return nil
        }
    }

    private func statPill(label: String, value: String, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium).monospacedDigit().foregroundStyle(color)
        }
    }

    // MARK: - Time Range Picker

    private var timeRangePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(TimeRange.allCases, id: \.self) { range in
                    Button {
                        selectedTimeRange = range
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
            Text(unit.label).font(.caption2).foregroundStyle(.tertiary)
            Spacer()
            Text(point.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 4)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text("No Data")
                .font(.headline).foregroundStyle(.secondary)
            Text("Glucose readings will appear here once your sensor starts sending data.")
                .font(.caption).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(height: 340)
        .frame(maxWidth: .infinity)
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
    let sampleData = (0..<2000).map { i -> GlucosePoint in
        let hour = Float(i) / 60.0
        let auto = 120 + 40 * sin(hour * 0.5) + Float.random(in: -5...5)
        return GlucosePoint(
            value: auto,
            rawValue: auto - Float.random(in: 5...15),
            timestamp: Date().addingTimeInterval(TimeInterval(-i * 60)),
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
        selectedTimeRange: .constant(.h6)
    )
    .padding()
}
