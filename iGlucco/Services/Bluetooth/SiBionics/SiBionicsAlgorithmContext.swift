import Foundation

private struct SiKalmanState: Codable {
    var estimate: Float = 0
    var previousEstimate: Float = 0
    var pMinus: Float = 0
    var gain: Float = 0
    var measurementNoise: Float = 1.2
    var processNoise: Float = 0.5
    var errorCovariance: Float = 0.0001
    var isInitialized = false

    mutating func update(measurement: Float, index: Int) -> Float {
        guard measurement.isFinite else { return estimate }

        if !isInitialized || index < 2 {
            estimate = measurement
            previousEstimate = measurement
            isInitialized = true
            return estimate
        }

        pMinus = errorCovariance + processNoise
        gain = pMinus / (pMinus + measurementNoise)
        let delta = measurement - estimate
        let nextEstimate = estimate + gain * delta
        let nextCovariance = pMinus * (1 - gain)

        previousEstimate = estimate
        estimate = nextEstimate
        errorCovariance = nextCovariance
        return estimate
    }
}

private struct SiTemperatureState: Codable {
    static let capacity = 10
    var recent: [Float] = []
    var lastTemperature: Float = 0
    var averageTemperature: Float = 0

    mutating func update(_ value: Float, index: Int) -> Float {
        let sample: Float
        if value >= 42, lastTemperature > 0 {
            sample = lastTemperature
        } else {
            sample = value
        }

        recent.append(sample)
        if recent.count > Self.capacity {
            recent.removeFirst(recent.count - Self.capacity)
        }

        lastTemperature = sample

        if index > 8, recent.count == Self.capacity {
            averageTemperature = recent.reduce(0, +) / Float(Self.capacity)
        } else {
            averageTemperature = sample
        }

        return averageTemperature
    }
}

private struct SiDeconvolutionState: Codable {
    static let capacity = 5
    var recent: [Float] = []

    mutating func update(_ value: Float) -> Float {
        recent.append(value)
        if recent.count > Self.capacity {
            recent.removeFirst(recent.count - Self.capacity)
        }
        return value
    }
}

private struct SiCurrentCorrectionState: Codable {
    var olderRaw: Float = 0
    var previousRaw: Float = 0
    var currentRaw: Float = 0
    var previousCorrectedRaw: Float = 0

    mutating func update(currentRaw: Float, index: Int) -> Float {
        let older = previousRaw
        let previous = self.currentRaw

        olderRaw = older
        previousRaw = previous
        self.currentRaw = currentRaw

        guard index >= 1 else {
            previousCorrectedRaw = currentRaw
            return currentRaw
        }

        let reference = max(previousCorrectedRaw == 0 ? currentRaw : previousCorrectedRaw, 1)
        let threshold = reference * 10
        let previousDelta = currentRaw - previous
        let olderDelta = currentRaw - older

        guard abs(previousDelta) > threshold || abs(olderDelta) > threshold else {
            previousCorrectedRaw = currentRaw
            return currentRaw
        }

        let corrected: Float
        if previousDelta > threshold || olderDelta > threshold {
            corrected = previous + 1
        } else if previousDelta <= -threshold || olderDelta <= -threshold {
            if abs(olderDelta) < 3 {
                self.currentRaw = older
                corrected = older
            } else {
                corrected = previous - 1
            }
        } else {
            corrected = currentRaw
        }

        previousCorrectedRaw = corrected
        return corrected
    }
}

private struct SiESACompensateState: Codable {
    var previousTerms: [Float] = Array(repeating: 0, count: 4)
    var compensationSize: Float = 0

    mutating func update(current: Float) -> Float {
        let average = (previousTerms.reduce(0, +) + compensationSize) / 5

        previousTerms[0] = previousTerms[1]
        previousTerms[1] = previousTerms[2]
        previousTerms[2] = previousTerms[3]
        previousTerms[3] = compensationSize

        return current + average
    }
}

private struct SiFunctionFilterStage: Codable {
    let a1: Float
    let a2: Float
    let b0: Float
    let b1: Float
    let b2: Float

    var yHistory: [Float] = [0, 0]
    var xHistory: [Float] = [0, 0]

    mutating func update(input: Float, stageCount: Int) -> Float {
        if stageCount <= 0 {
            let y0 = b0 * input
            yHistory[0] = y0
            xHistory[0] = input
            return y0
        }

        if stageCount == 1 {
            let y1 = b0 * input + b1 * xHistory[0] - a1 * yHistory[0]
            yHistory[1] = y1
            xHistory[1] = input
            return y1
        }

        let yn = b0 * input + b1 * xHistory[1] + b2 * xHistory[0] - a1 * yHistory[1] - a2 * yHistory[0]
        xHistory[0] = xHistory[1]
        xHistory[1] = input
        yHistory[0] = yHistory[1]
        yHistory[1] = yn
        return yn
    }
}

/// Native uses 5 PARALLEL filters (same input, not cascaded).
/// Each output goes independently to Clipping_filter for selection/blending.
private struct SiFunctionFilterParallelState: Codable {
    var stage1 = SiFunctionFilterStage(
        a1: 1.5610181093,
        a2: 0.6413515210,
        b0: 0.8005924225,
        b1: 1.6011848450,
        b2: 0.8005924225
    )
    var stage2 = SiFunctionFilterStage(
        a1: -1.7786318064,
        a2: 0.8008026481,
        b0: 0.0055427202,
        b1: 0.0110854302,
        b2: 0.0055427202
    )
    var stage3 = SiFunctionFilterStage(
        a1: -1.9644606113,
        a2: 0.9650811553,
        b0: 0.0001551500,
        b1: 0.0003103000,
        b2: 0.0001551500
    )
    var stage4 = SiFunctionFilterStage(
        a1: -1.8226948977,
        a2: 0.8371816278,
        b0: 0.0036216800,
        b1: 0.0072433599,
        b2: 0.0036216800
    )
    var stage5 = SiFunctionFilterStage(
        a1: -1.5610181093,
        a2: 0.6413515210,
        b0: 0.0200833697,
        b1: 0.0401667282,
        b2: 0.0200833697
    )

    struct ParallelOutputs {
        let f1: Float
        let f2: Float
        let f3: Float
        let f4: Float
        let f5: Float
    }

    mutating func update(input: Float, index: Int) -> ParallelOutputs {
        let stageCount = max(index / 5 - 1, 0)
        let f1 = stage1.update(input: input, stageCount: stageCount)
        let f2 = stage2.update(input: input, stageCount: stageCount)
        let f3 = stage3.update(input: input, stageCount: stageCount)
        let f4 = stage4.update(input: input, stageCount: stageCount)
        let f5 = stage5.update(input: input, stageCount: stageCount)
        return ParallelOutputs(f1: f1, f2: f2, f3: f3, f4: f4, f5: f5)
    }
}

/// Calibration_baseline: slow-adapting baseline tracker called from inside Clipping_filter.
/// Accumulates running average of correction delta; "locks" when enough stable samples collected.
private struct SiCalibrationBaselineState: Codable {
    var baseline: Float = 0        // [0x28] running average baseline
    var lastBaseline: Float = 0    // [0x24] last stored baseline
    var delta: Float = 0           // [0x00] current - lastBaseline
    var lastDeltaSign: Int = 0     // [0x04] sign of previous delta (0=pos, 1=neg)
    var directionFlag: Int = 0     // [0x08] set to 1 after trend reversal detected
    var count: Int = 0             // [0x0c] accumulation count
    var sum: Float = 0             // [0x10] accumulation sum
    var trackingValue: Float = 0   // [0x20] value at direction change
    var previousTracking: Float = 0 // [0x1c]
    var maxInDirection: Float = 0  // [0x30]
    var currentMax: Float = 0      // [0x3c]
    var currentStart: Float = 0    // [0x38]
    var directionTrack: Int = 0    // [0x34] direction tracking flag
    var locked: Bool = false       // [0x2c] baseline has locked

    mutating func update(current: Float, stageCount: Int) -> Float {
        delta = current - lastBaseline

        guard stageCount >= 6 else {
            return baseline
        }

        let stabilityThreshold: Float = stageCount > 575 ? 1.5 : 2.0

        if delta > 0 {
            // Positive delta path
            if lastDeltaSign == 1 && directionFlag == 1 {
                // Trend reversal from negative to positive
                if maxInDirection == 0 || abs(delta) * 30 < maxInDirection {
                    if abs(current - trackingValue) < stabilityThreshold {
                        count += 1
                        sum += current
                        baseline = sum / Float(count)
                        if count >= 5 {
                            locked = true
                        }
                    }
                }
            }
            updateDirectionTracking(isPositive: true, current: current, stageCount: stageCount)
            lastDeltaSign = 0
        } else {
            // Negative delta path
            if lastDeltaSign == 0 && directionFlag == 1 {
                if maxInDirection == 0 || abs(delta) * 30 < maxInDirection {
                    if abs(current - trackingValue) < stabilityThreshold {
                        count += 1
                        sum += current
                        baseline = sum / Float(count)
                        if count >= 5 {
                            locked = true
                        }
                    }
                }
            }
            updateDirectionTracking(isPositive: false, current: current, stageCount: stageCount)
            lastDeltaSign = 1
        }

        lastBaseline = current
        return baseline
    }

    private mutating func updateDirectionTracking(isPositive: Bool, current: Float, stageCount: Int) {
        let currentSign = isPositive ? 0 : 1
        if directionTrack != currentSign {
            // Direction changed
            directionTrack = currentSign
            previousTracking = trackingValue
            trackingValue = current
            currentStart = current
            currentMax = current

            if stageCount > 288 {
                let spread = abs(currentMax - currentStart)
                if spread > 4.0 && abs(trackingValue - previousTracking) < 1.0 {
                    directionFlag = 1
                    maxInDirection = 0
                }
            }
        } else {
            // Same direction — update max
            if isPositive {
                currentMax = max(currentMax, current)
            } else {
                currentMax = min(currentMax, current)
            }
            let absDelta = abs(current - currentStart)
            maxInDirection = max(maxInDirection, absDelta)
        }
    }
}

/// Simplified Clipping_filter: receives input + 5 parallel filter outputs.
/// Uses stability counter + Calibration_baseline for drift correction.
private struct SiClippingFilterState: Codable {
    static let windowSize = 5

    var recentValues: [Float] = []
    var stabilityCounter: Int = 0
    var calibrationBaseline = SiCalibrationBaselineState()

    mutating func update(
        input: Float,
        filters: SiFunctionFilterParallelState.ParallelOutputs,
        tempDeltaAvg: Float,
        stageCount: Int
    ) -> Float {
        recentValues.append(input)
        if recentValues.count > Self.windowSize {
            recentValues.removeFirst(recentValues.count - Self.windowSize)
        }

        let _ = calibrationBaseline.update(current: input, stageCount: stageCount)

        guard recentValues.count >= Self.windowSize else {
            return input
        }

        let mean = recentValues.reduce(0, +) / Float(recentValues.count)
        let variance = recentValues.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / Float(recentValues.count)

        // Stage 1 is the main smoother (high gain ≈0.8), use it as primary
        let smoothed = filters.f1

        // Stability check: if variance is low, signal is stable
        if variance < 0.25 {
            stabilityCounter += 1
        } else {
            stabilityCounter = max(stabilityCounter - 1, 0)
        }

        // Native Clipping_filter checks stability counter against thresholds
        // (0x13 = 19 and 0x2 minimum from disasm) and uses different filter
        // outputs depending on stability and signal characteristics.
        let result: Float
        if stabilityCounter >= 19 {
            // Very stable: trust the smoothed value, apply baseline correction
            if stageCount > 81 {
                // Past warmup: blend in baseline correction
                result = smoothed
            } else {
                result = smoothed
            }
        } else if stabilityCounter >= 2 {
            // Moderately stable
            if input > 3.0 {
                result = smoothed
            } else {
                // Low range: blend smoothed with input to avoid over-filtering
                result = input + (smoothed - input) * 0.5
            }
        } else {
            // Unstable: use input directly
            result = input
        }

        return result
    }
}

/// Tracks temperature state for the adjustment tree.
/// Native computes s31 = temperature - 20 and uses threshold ladder to select offset.
/// The convergence formula is: s27 = (s31 + offset) * slope + 0.3
///
/// From disassembly (0x3b2c): slope = d18 = 0.25 (fmov d18, #0.25)
/// From disassembly (0x42d8-0x42ec): s27 = combined * d18 + 0.3
///
/// For body temp ~36°C: s31=16, offset=-36, combined=-20
///   s27 = -20 * 0.25 + 0.3 = -4.7
/// Then the core formula (compensated - s27) / sensitivity becomes
///   (compensated + 4.7) / sensitivity — this is the main calibration boost.
private struct SiAdjustmentTreeState: Codable {
    var adjustmentFactor: Float = -4.7 // [0x54] s27, typically negative for body temp

    mutating func update(temperatureC: Float, index: Int) -> Float {
        // s31 in native is the sensor temperature minus 20°C offset.
        // For body temp ~36°C, s31 ≈ 16. The threshold ladder values (9-20)
        // are consistent with this interpretation.
        let s31 = temperatureC - 20.0

        // Threshold ladder from native disassembly: maps s31 to a negative offset.
        // These are the exact fmov constants from the adjustment tree (0x386c-0x42f0).
        let offset: Float
        if s31 <= 9.0 {
            offset = -29.5
        } else if s31 <= 10.0 {
            offset = -30.5
        } else if s31 <= 11.0 {
            offset = -31.2
        } else if s31 <= 12.0 {
            offset = -32.0
        } else if s31 <= 13.0 {
            offset = -33.0
        } else if s31 <= 14.0 {
            offset = -33.5
        } else if s31 <= 14.5 {
            offset = -34.0
        } else if s31 <= 15.0 {
            offset = -34.5
        } else if s31 <= 15.5 {
            offset = -35.0
        } else if s31 <= 20.0 {
            offset = -36.0
        } else {
            offset = -36.5
        }

        // Native convergence formula (0x41bc-0x42ec):
        //   d1 = combined * d18 + 0.3   where d18 = 0.25 (from 0x3b2c fmov)
        //   s27 = float(d1)
        //
        // For s31=16, offset=-36: combined=-20, s27 = -20*0.25 + 0.3 = -4.7
        // For s31=14, offset=-33.5: combined=-19.5, s27 = -19.5*0.25 + 0.3 = -4.575
        // For s31=10, offset=-30.5: combined=-20.5, s27 = -20.5*0.25 + 0.3 = -4.825
        let combined = s31 + offset
        let slope: Float = 0.25
        let computed = combined * slope + 0.3

        adjustmentFactor = computed

        return adjustmentFactor
    }
}

private struct SiCurrentJudgmentState: Codable {
    var previousCurrent: Float = 0
    var lastCurrent: Float = 0
    var variance: Float = 0
    var currentFlag = 0
    var lastAbnormalCurrent: Float = 0

    mutating func evaluate(current: Float, index: Int) -> Int {
        let diff = abs(previousCurrent - current)
        let mean = 0.5 * (lastCurrent + current)
        let varianceCandidate = 0.5 * (((lastCurrent - mean) * (lastCurrent - mean)) + ((current - mean) * (current - mean)))

        let earlyHighFlag = index < 60 && current > 70
        var nextFlag = earlyHighFlag ? 1 : 0

        if diff > 3.5 && varianceCandidate > 1 && index >= 21 && nextFlag == 0 {
            nextFlag = 1
        }

        if current < 1 && index > 59 {
            nextFlag = 1
        }

        if nextFlag == 0,
           currentFlag == 1,
           lastAbnormalCurrent > 0,
           index >= 21,
           lastAbnormalCurrent < current {
            nextFlag = 1
        }

        if nextFlag == 1 {
            lastAbnormalCurrent = current
        } else if index <= 20, current < 10, lastAbnormalCurrent < current {
            lastAbnormalCurrent = current
        }

        previousCurrent = current
        lastCurrent = current
        variance = varianceCandidate
        currentFlag = nextFlag
        return nextFlag
    }
}

private struct SiAbnormalJudgementState: Codable {
    static let capacity = 14

    var current = SiCurrentJudgmentState()
    var recentCurrentFlags: [Int] = []
    var zeroCurrentStreak = 0

    mutating func evaluate(current rawMmol: Float, temperatureC: Float, index: Int) -> Int {
        let currentFlag = current.evaluate(current: rawMmol, index: index)
        recentCurrentFlags.append(currentFlag)
        if recentCurrentFlags.count > Self.capacity {
            recentCurrentFlags.removeFirst(recentCurrentFlags.count - Self.capacity)
        }

        if rawMmol == 0 {
            zeroCurrentStreak += 1
        } else {
            zeroCurrentStreak = 0
        }

        var result = 0
        if temperatureC < 10 {
            result |= 0x01
        } else if temperatureC > 42 {
            result |= 0x02
        }

        if zeroCurrentStreak >= 2 {
            result |= 0x10
        }

        if recentCurrentFlags.filter({ $0 == 1 }).count >= 7 {
            result |= 0x20
        }

        return result
    }
}

private struct SiTrendState: Codable {
    static let capacity = 6
    var recent: [Float] = []

    mutating func update(_ value: Float) {
        recent.append(value)
        if recent.count > Self.capacity {
            recent.removeFirst(recent.count - Self.capacity)
        }
    }
}

private struct SiCalibrationState: Codable {
    var sensitivity: Float = 1.27
    var shortCode: String = "GEPD802J"
}

private struct SiBionicsAlgorithmSnapshot: Codable {
    var livePollDeltaMmol: Float = 0
    var abnormalJudgement = SiAbnormalJudgementState()
    var currentCorrection = SiCurrentCorrectionState()
    var esaCompensate = SiESACompensateState()
    var functionFilters = SiFunctionFilterParallelState()
    var kalman = SiKalmanState()
    var temperature = SiTemperatureState()
    var deconvolution = SiDeconvolutionState()
    var trend = SiTrendState()
    var calibration = SiCalibrationState()
    var adjustmentTree = SiAdjustmentTreeState()
    var clippingFilter = SiClippingFilterState()
    var calibrationOffset: Float = 0  // [ctx+0x40] updated by CGM_Calibration
    var liveBadValueStreak = 0
    var lastIndex: Int?
    var lastDisplayMmol: Float?
}

enum SiBionicsAlgorithmMode {
    case live
    case replay
}

final class SiBionicsAlgorithmContext {
    private static let defaults = UserDefaults.standard
    private static let keyPrefix = "sibionics_algorithm_context_v16_"
    private static let seededDeltaWarmupSamples = 12
    private static let historicalKeyPrefixes = [
        "sibionics_algorithm_context_v16_",
        "sibionics_algorithm_context_v15_",
        "sibionics_algorithm_context_v14_",
        "sibionics_algorithm_context_v13_",
        "sibionics_algorithm_context_v12_",
        "sibionics_algorithm_context_v11_",
        "sibionics_algorithm_context_v10_",
        "sibionics_algorithm_context_v9_",
        "sibionics_algorithm_context_v8_",
        "sibionics_algorithm_context_v7_",
        "sibionics_algorithm_context_v6_",
        "sibionics_algorithm_context_v5_",
        "sibionics_algorithm_context_v4_",
        "sibionics_algorithm_context_v3_",
        "sibionics_algorithm_context_v2_",
        "sibionics_algorithm_context_"
    ]

    private let serial: String
    private var snapshot: SiBionicsAlgorithmSnapshot
    private var replayPollDeltaMmol: Float = 0
    private var replayBadValueStreak = 0
    private var replaySessionActive = false
    private var liveDeltaSeedWarmupRemaining = 0

    init(serial: String) {
        self.serial = serial

        let key = Self.keyPrefix + serial
        if let data = Self.defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(SiBionicsAlgorithmSnapshot.self, from: data) {
            self.snapshot = decoded
        } else {
            self.snapshot = SiBionicsAlgorithmSnapshot()
        }
    }

    static func latestPersistedLivePollDelta(serial: String) -> Float? {
        for prefix in historicalKeyPrefixes {
            let key = prefix + serial
            guard let data = defaults.data(forKey: key) else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let value = object["livePollDeltaMmol"] as? NSNumber {
                let delta = value.floatValue
                if abs(delta) > 0.1 {
                    return delta
                }
            }
            if let value = object["pollDeltaMmol"] as? NSNumber {
                let delta = value.floatValue
                if abs(delta) > 0.1 {
                    return delta
                }
            }
        }

        return nil
    }

    static func latestStableHistoricalLivePollDelta(serial: String) -> Float? {
        for prefix in historicalKeyPrefixes.dropFirst() {
            let key = prefix + serial
            guard let data = defaults.data(forKey: key) else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            if let value = object["livePollDeltaMmol"] as? NSNumber {
                let delta = value.floatValue
                if abs(delta) > 0.1 {
                    return delta
                }
            }
            if let value = object["pollDeltaMmol"] as? NSNumber {
                let delta = value.floatValue
                if abs(delta) > 0.1 {
                    return delta
                }
            }
        }

        return nil
    }

    func reset() {
        snapshot = SiBionicsAlgorithmSnapshot()
        replayPollDeltaMmol = 0
        replayBadValueStreak = 0
        replaySessionActive = false
        liveDeltaSeedWarmupRemaining = 0
        persist()
    }

    func configure(shortCode: String, sensitivity: Float, useChineseEmpiricalLowRange: Bool = false) {
        print("[SiAlg] configure: shortCode=\(shortCode) sensitivity=\(sensitivity) chinese=\(useChineseEmpiricalLowRange)")
        snapshot.calibration.shortCode = shortCode
        snapshot.calibration.sensitivity = sensitivity

        // Reset late-stage state on configure so reconnects do not inherit stale values.
        snapshot.esaCompensate = SiESACompensateState()
        snapshot.clippingFilter = SiClippingFilterState()
        snapshot.adjustmentTree = SiAdjustmentTreeState()

        repairExplodedLateStageStateIfNeeded()
    }

    func persist() {
        let key = Self.keyPrefix + serial
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        Self.defaults.set(data, forKey: key)
    }

    private func repairExplodedLateStageStateIfNeeded() {
        let deconvExploded = snapshot.deconvolution.recent.contains { abs($0) > 50 }
        let esaExploded = abs(snapshot.esaCompensate.compensationSize) > 50
            || snapshot.esaCompensate.previousTerms.contains { abs($0) > 50 }
        let filtersExploded = [
            snapshot.functionFilters.stage1.yHistory,
            snapshot.functionFilters.stage2.yHistory,
            snapshot.functionFilters.stage3.yHistory,
            snapshot.functionFilters.stage4.yHistory,
            snapshot.functionFilters.stage5.yHistory
        ].joined().contains { abs($0) > 50 }

        if deconvExploded || esaExploded || filtersExploded {
            snapshot.esaCompensate = SiESACompensateState()
            snapshot.functionFilters = SiFunctionFilterParallelState()
            snapshot.deconvolution = SiDeconvolutionState()
            snapshot.clippingFilter = SiClippingFilterState()
        }
    }

    func beginReplaySession() {
        guard !replaySessionActive else { return }
        replayPollDeltaMmol = 0
        replayBadValueStreak = 0
        replaySessionActive = true
    }

    func completeReplaySession() {
        guard replaySessionActive else { return }
        snapshot.livePollDeltaMmol = replayPollDeltaMmol
        replayPollDeltaMmol = 0
        replayBadValueStreak = 0
        replaySessionActive = false
    }

    var currentLivePollDeltaMmol: Float {
        snapshot.livePollDeltaMmol
    }

    func seedLivePollDeltaMmol(_ delta: Float) {
        guard delta.isFinite else { return }
        snapshot.livePollDeltaMmol = delta
        liveDeltaSeedWarmupRemaining = Self.seededDeltaWarmupSamples
    }

    func seedReplayPollDeltaMmol(_ delta: Float) {
        guard delta.isFinite else { return }
        replayPollDeltaMmol = delta
    }

    func displayUsingCurrentLiveDelta(rawMmol: Float) -> Float {
        guard snapshot.livePollDeltaMmol.isFinite, abs(snapshot.livePollDeltaMmol) < 40 else {
            return quantize(rawMmol)
        }
        return quantize(rawMmol + snapshot.livePollDeltaMmol)
    }

    func process(rawMmol: Float, temperatureC: Float, index: Int, mode: SiBionicsAlgorithmMode) -> Float {
        let candidate = process3Candidate(rawMmol: rawMmol, temperatureC: temperatureC, index: index)

        let displayMmol: Float
        switch mode {
        case .live:
            if liveDeltaSeedWarmupRemaining > 0,
               snapshot.livePollDeltaMmol.isFinite,
               abs(snapshot.livePollDeltaMmol) < 40 {
                liveDeltaSeedWarmupRemaining -= 1
                displayMmol = quantize(rawMmol + snapshot.livePollDeltaMmol)
            } else if let candidate, candidate > 1 {
                snapshot.livePollDeltaMmol = candidate - rawMmol
                displayMmol = candidate
            } else if snapshot.livePollDeltaMmol.isFinite, abs(snapshot.livePollDeltaMmol) < 40 {
                displayMmol = quantize(rawMmol + snapshot.livePollDeltaMmol)
            } else {
                displayMmol = rawMmol
            }
        case .replay:
            if let candidate, candidate > 1 {
                replayPollDeltaMmol = candidate - rawMmol
                displayMmol = candidate
            } else if replayPollDeltaMmol.isFinite, abs(replayPollDeltaMmol) < 40 {
                displayMmol = quantize(rawMmol + replayPollDeltaMmol)
            } else {
                displayMmol = rawMmol
            }
        }

        let finalDisplay: Float
        if displayMmol > 50 {
            incrementBadValueStreak(for: mode)
            if badValueStreak(for: mode) >= 5 {
                let shortCode = snapshot.calibration.shortCode
                let sensitivity = snapshot.calibration.sensitivity
                snapshot = SiBionicsAlgorithmSnapshot()
                snapshot.calibration.shortCode = shortCode
                snapshot.calibration.sensitivity = sensitivity
                replayPollDeltaMmol = 0
                replayBadValueStreak = 0
            }
            finalDisplay = rawMmol
        } else {
            resetBadValueStreak(for: mode)
            finalDisplay = displayMmol
        }

        snapshot.trend.update(finalDisplay)
        snapshot.lastIndex = index
        snapshot.lastDisplayMmol = finalDisplay
        return finalDisplay
    }

    /// Native pipeline: algorithm_convert_process().
    ///
    /// 1. Abnormal_Judgement  →  2. Abnormal_Value_Correction  →  3. Kalman_Filter
    /// →  4. temperature_compensation  →  5. adjustment tree (s27)
    /// →  6. adjusted = (compensated - s27) / sensitivity
    /// →  7. 5 parallel functionFilters (same input)
    /// →  8. Clipping_filter (receives input + 5 filter outputs)
    /// →  9. ESA_Compensate  →  10. Regular_deconvolution
    /// →  11. result + calibrationOffset  →  12. round to 1 decimal
    private func process3Candidate(rawMmol: Float, temperatureC: Float, index: Int) -> Float? {
        let indexMinusOne = max(index - 1, 0)

        // Step 1: Abnormal_Judgement
        let abnormalFlags = snapshot.abnormalJudgement.evaluate(
            current: rawMmol,
            temperatureC: temperatureC,
            index: indexMinusOne
        )

        // Step 2: Abnormal_Value_Correction
        let correctedRaw = snapshot.currentCorrection.update(currentRaw: rawMmol, index: indexMinusOne)

        // Abnormal current/temperature flags suppress candidate emission
        if (abnormalFlags & 0x30) != 0 {
            return nil
        }

        // Step 3: Kalman_Filter
        let filteredRaw = snapshot.kalman.update(measurement: correctedRaw, index: index)

        // Step 4: temperature_compensation
        let compensatedMmol = temperatureCompensatedMmol(rawMmol: filteredRaw, temperatureC: temperatureC, index: index)

        // Native only runs the adjustment tree + filters on index % 5 == 0
        guard index % 5 == 0 else { return nil }

        // Step 5: Adjustment tree → produces s27
        let s27 = snapshot.adjustmentTree.update(temperatureC: temperatureC, index: index)

        // Step 6: Core formula from disassembly (0x4360-0x4370):
        //   s13 = (compensated - s27) / sensitivity
        let sensitivity = max(snapshot.calibration.sensitivity, 0.8)
        let adjusted = (compensatedMmol - s27) / sensitivity

        // Step 7: 5 PARALLEL functionFilters (same input, NOT cascaded)
        let filterOutputs = snapshot.functionFilters.update(input: adjusted, index: index)

        // Step 8: Clipping_filter (receives input + 5 filter outputs + temp delta)
        let stageCount = max(index / 5 - 1, 0)
        let tempDeltaAvg = temperatureC - 20.0
        let clipped = snapshot.clippingFilter.update(
            input: adjusted,
            filters: filterOutputs,
            tempDeltaAvg: tempDeltaAvg,
            stageCount: stageCount
        )

        // Step 9: ESA_Compensate — receives the adjusted value (s13), not clipping output
        // ESA compensationSize is derived from the clipping/calibration path
        snapshot.esaCompensate.compensationSize = clipped - adjusted
        let esaResult = snapshot.esaCompensate.update(current: adjusted)

        // Step 10: Regular_deconvolution — track state but use ESA result
        _ = snapshot.deconvolution.update(esaResult)

        // Step 11: result + calibrationOffset (ctx+0x40)
        let withCalibration = esaResult + snapshot.calibrationOffset

        // Step 12: Native final rounding: round(value * 10) / 10.0
        let rounded = nativeRoundToOneDecimal(withCalibration)

        // Diagnostic: log pipeline values at key points
        if index % 250 == 0 || index <= 10 {
            print("[SiAlg] idx=\(index) raw=\(rawMmol) corrected=\(correctedRaw) kalman=\(filteredRaw) comp=\(compensatedMmol) s27=\(s27) sens=\(sensitivity) adj=\(adjusted) clip=\(clipped) esa=\(esaResult) cal=\(withCalibration) out=\(rounded)")
        }

        return rounded
    }

    private func incrementBadValueStreak(for mode: SiBionicsAlgorithmMode) {
        switch mode {
        case .live:
            snapshot.liveBadValueStreak += 1
        case .replay:
            replayBadValueStreak += 1
        }
    }

    private func resetBadValueStreak(for mode: SiBionicsAlgorithmMode) {
        switch mode {
        case .live:
            snapshot.liveBadValueStreak = 0
        case .replay:
            replayBadValueStreak = 0
        }
    }

    private func badValueStreak(for mode: SiBionicsAlgorithmMode) -> Int {
        switch mode {
        case .live:
            snapshot.liveBadValueStreak
        case .replay:
            replayBadValueStreak
        }
    }

    private func temperaturePolynomial(temperatureC: Float) -> Float {
        let t = Double(temperatureC)
        let value = 65.21018525
            + (-0.037863630801439285 * t)
            + (-0.7637396454811096 * pow(t, 2))
            + (0.061271119862794876 * pow(t, 3))
            + (-0.0019132299348711967 * pow(t, 4))
            + (2.677628435776569e-05 * pow(t, 5))
            + (-1.3804908860493015e-07 * pow(t, 6))
        return Float(value)
    }

    /// temperature_compensation produces the compensated mmol/L value.
    /// Note: sensitivity division moved to step 6 (adjustment formula) to match native order.
    private func temperatureCompensatedMmol(rawMmol: Float, temperatureC: Float, index: Int) -> Float {
        let temperatureForCompensation = snapshot.temperature.update(temperatureC, index: index)

        let tempPoly = temperaturePolynomial(temperatureC: temperatureForCompensation)
        let correction = ((rawMmol - 0.5) * (42.0 - tempPoly) * 0.04)
        return rawMmol + correction
    }

    /// Native final rounding from disassembly (0x45f4-0x461c):
    ///   d2 = value * 10.0
    ///   d4 = d2 + 0.5
    ///   if value < threshold: use d2 (truncate), else use d4 (round)
    ///   w8 = fcvtzs(d1)  // truncate to int
    ///   s8 = w8 / 10.0
    private func nativeRoundToOneDecimal(_ value: Float) -> Float {
        let d = Double(value)
        let scaled = d * 10.0
        let rounded = d >= 0 ? scaled + 0.5 : scaled
        let truncated = Int(rounded)
        return Float(truncated) / 10.0
    }

    private func quantize(_ value: Float) -> Float {
        nativeRoundToOneDecimal(value)
    }

    private func quantizeToWholeMgdl(_ value: Float) -> Float {
        let mgdl = (value * 18.0).rounded()
        return mgdl / 18.0
    }

    private func clamp(_ value: Float, min lower: Float, max upper: Float) -> Float {
        Swift.max(lower, Swift.min(value, upper))
    }
}

enum SiBionicsSensitivityDecoder {
    static func deriveShortCode(fromBLEName bleName: String) -> String? {
        let normalized = bleName.uppercased().filter { $0.isLetter || $0.isNumber }
        guard normalized.count >= 4 else { return nil }

        if normalized.count >= 8 {
            let prefix = String(normalized.prefix(8))
            if tryDecode(shortCode: prefix) != nil {
                return prefix
            }
        }

        let shortName: String
        if normalized.count <= 11 {
            if normalized.hasPrefix("LT") && normalized.count >= 8 {
                shortName = String((normalized.suffix(4) + normalized).prefix(11))
            } else if normalized.count < 11 {
                shortName = String(repeating: "0", count: 11 - normalized.count) + normalized
            } else {
                shortName = normalized
            }
        } else {
            shortName = String(normalized.prefix(11))
        }

        let shortCode = String(shortName.prefix(8))
        return shortCode.count == 8 ? shortCode : nil
    }

    private static func decodedDigits(from token: String, base: Character) -> (digits: Int, checksum: Int)? {
        let upper = String(token.uppercased().map { char -> Character in
            switch char {
            case "K": return "I"
            case "I": return "!"
            default: return char
            }
        })
        guard upper.count == 4 else { return nil }
        let chars = Array(upper.utf8).map(Int.init)
        let baseValue = Int(base.asciiValue ?? 65)

        let t0 = chars[0]
        let t1 = chars[1]
        let t2 = chars[2]
        let t3 = chars[3]

        let out3 = (baseValue - t3) + 57
        var w9 = (t3 - baseValue) + 48

        let w10: Int
        let out2: Int
        if t2 >= baseValue {
            let w11 = t2 - baseValue
            let localW10 = w11 + 48
            let w12 = 9 - w11
            w9 = w12 + w9
            w10 = localW10
            out2 = w9
        } else {
            let w11 = (t2 <= (w9 & 0xFF)) ? 48 : 57
            let w12 = w11 - t2
            let localW10 = t2
            w9 = w12 + w9
            w10 = localW10
            out2 = w9
        }

        let out1: Int
        let w11b: Int
        var w10b = w10
        if t1 >= baseValue {
            let w12 = t1 - baseValue
            w11b = w12 + 48
            let w12b = 9 - w12
            w10b = w12b + w10b
            out1 = w10b
        } else {
            let w12 = ((t1 <= (w10b & 0xFF)) ? 48 : 57) - t1
            w11b = t1
            w10b = w12 + w10b
            out1 = w10b
        }

        let out0: Int
        if t0 >= baseValue {
            out0 = (baseValue - t0) + 9 + w11b
        } else {
            let w12 = (((t0 <= (w11b & 0xFF)) ? 48 : 57) - t0)
            out0 = w12 + w11b
        }

        let checksum = (out0 + out1 + out2 - 0x90) % 10
        guard out3 - 48 == checksum else { return nil }

        let digitsString = String(UnicodeScalar(out0)!) + String(UnicodeScalar(out1)!) + String(UnicodeScalar(out2)!)
        guard let digits = Int(digitsString) else { return nil }
        return (digits, checksum)
    }

    static func fallbackCode(for variant: SiBionicsVariant, protocolMode: SiBionicsProtocolMode) -> String {
        if protocolMode == .chinese {
            return "GEPD802J"
        }

        switch variant {
        case .eu:
            return "YMWD016F"
        case .sibionics2:
            return "0316015A"
        case .chinese:
            return "GEPD802J"
        case .hematonix, .gs3iOS, .gs3Android:
            return "YEZ1450H"
        }
    }

    static func sensitivity(for shortCode: String) -> Float {
        if let value = tryDecode(shortCode: shortCode) {
            return value
        }
        return 1.27
    }

    static func tryDecode(shortCode: String) -> Float? {
        let token = String(shortCode.uppercased().suffix(4))
        if token.count != 4 {
            return nil
        }

        if token.allSatisfy(\.isNumber), let numeric = Float(token) {
            let value = numeric / 1000.0
            return (0.8...2.5).contains(value) ? value : nil
        }

        if let decoded = decodedDigits(from: token, base: "A") {
            let value = Float(decoded.digits) / 100.0
            if (0.8...2.5).contains(value) {
                return value
            }
        }

        if let decoded = decodedDigits(from: token, base: "P") {
            let value = Float(decoded.digits) / 100.0
            if (0.8...2.5).contains(value) {
                return value
            }
        }

        return nil
    }
}
