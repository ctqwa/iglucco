import Foundation

private struct SiKalmanState: Codable {
    var estimate: Float = 0
    var previousEstimate: Float = 0
    var pMinus: Float = 0
    var gain: Float = 0
    var measurementNoise: Float = 1.2   // Native R constant from disassembly at 0x26870
    var processNoise: Float = 0.5
    var errorCovariance: Float = 0.0001
    var isInitialized = false

    /// Kalman filter update. During sensor warmup (indices 1-4), the native algorithm
    /// returns 0 and the raw values are wildly unstable (18.8, 11.6, 6.7, 4.8 mmol/L).
    /// If we smooth those into the estimate, index 5 gets ~7.0 instead of ~4.7, which
    /// propagates a massive error through the rest of the pipeline.
    ///
    /// Fix: during warmup (index < 5), just track the raw value without smoothing.
    /// The Kalman only begins actual filtering at index 5 (first native output).
    mutating func update(measurement: Float, index: Int) -> Float {
        guard measurement.isFinite else { return estimate }

        // Warmup phase: sensor not at body temperature yet.
        // Pass raw values through without Kalman smoothing.
        if index < 5 {
            estimate = measurement
            previousEstimate = measurement
            isInitialized = true
            errorCovariance = 0.0001  // Keep fresh for first real update
            return measurement
        }

        if !isInitialized {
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

/// Regular_deconvolution: 29-tap FIR filter that corrects for sensor lag.
/// Coefficients extracted from libnative-algorithm-v1_1_5G.so at offset 0x2d0a8.
/// Scaling factor 6.7 from offset 0x2d0a0 (sum * 6.7 ≈ 1.0, properly normalized).
///
/// coeff[0] is positive (+0.213), applied to the most recent sample.
/// coeff[1..28] are negative, forming an exponential decay tail (ratio ~0.745).
/// This is a classic inverse exponential deconvolution: it removes sensor lag by
/// subtracting a weighted geometric sum of past values, amplifying peaks and
/// deepening valleys compared to the raw (smoothed) signal.
///
/// Native function guards: passthrough outside 3.5-15.0 mmol/L range.
private struct SiDeconvolutionState: Codable {
    static let capacity = 29
    static let scalingFactor: Double = 6.7
    static let validMin: Float = 3.5
    static let validMax: Float = 15.0

    /// 29 FIR coefficients from native binary (little-endian float32)
    static let coefficients: [Float] = [
        +2.1298696101e-01,   // coeff[0]  — positive, most recent sample
        -1.5606919304e-02,   // coeff[1]  — negative exponential decay tail
        -1.1634245515e-02,   // coeff[2]
        -8.6727980524e-03,   // coeff[3]
        -6.4651747234e-03,   // coeff[4]
        -4.8194914125e-03,   // coeff[5]
        -3.5927095450e-03,   // coeff[6]
        -2.6781994384e-03,   // coeff[7]
        -1.9964731764e-03,   // coeff[8]
        -1.4882767573e-03,   // coeff[9]
        -1.1094384827e-03,   // coeff[10]
        -8.2703045337e-04,   // coeff[11]
        -6.1650644056e-04,   // coeff[12]
        -4.5956802205e-04,   // coeff[13]
        -3.4257440711e-04,   // coeff[14]
        -2.5535668829e-04,   // coeff[15]
        -1.9033410354e-04,   // coeff[16]
        -1.4185499458e-04,   // coeff[17]
        -1.0570565792e-04,   // coeff[18]
        -7.8744058555e-05,   // coeff[19]
        -5.8626748796e-05,   // coeff[20]
        -4.3605166866e-05,   // coeff[21]
        -3.2373660360e-05,   // coeff[22]
        -2.3956014047e-05,   // coeff[23]
        -1.7620579456e-05,   // coeff[24]
        -1.2816693015e-05,   // coeff[25]
        -9.1268084361e-06,   // coeff[26]
        -6.2302096921e-06,   // coeff[27]
        -3.8751286411e-06,   // coeff[28]
    ]

    var samples: [Float] = []

    mutating func update(_ value: Float) -> Float {
        samples.append(value)
        if samples.count > Self.capacity {
            samples.removeFirst(samples.count - Self.capacity)
        }

        // Passthrough outside valid range (native guard at 0x26960-0x26978)
        guard value >= Self.validMin, value <= Self.validMax else {
            return value
        }

        // Need full 29-sample buffer for convolution
        guard samples.count == Self.capacity else {
            return value
        }

        // FIR convolution: sum = sum(coeff[i] * sample[28-i]) for i=0..28
        var sum: Double = 0
        for i in 0..<Self.capacity {
            sum += Double(Self.coefficients[i]) * Double(samples[Self.capacity - 1 - i])
        }

        // Apply scaling factor (native: double(firSum) * 6.7)
        let result = Float(sum * Self.scalingFactor)

        // Sanity: don't return nonsense
        guard result.isFinite, result > 0 else { return value }
        return result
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
            // Initialize at steady state. All 5 biquad filters have DC gain = 1.0,
            // so steady-state output = input. Starting from y=[0,0] causes the filters
            // to take hundreds of calls to converge, producing wildly wrong values
            // during the first ~500 readings (MAE 2.66 mmol/L in that region).
            // Steady-state init eliminates this convergence delay entirely.
            yHistory = [input, input]
            xHistory = [input, input]
            return input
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

/// Cumulative f3-gap degradation compensation tracker.
///
/// Validated against 27,480-row CSV export from native Android app (sensor 47PV45HHCG0).
/// Reduces overall MAE from 2.19 → 0.52 mmol/L, late-life MAE from 2.99 → 0.31.
///
/// Mechanism: The native Clipping_filter (28K instructions) uses f3 (ultra-slow biquad,
/// b0=0.0001) as a long-term memory of historical glucose levels. When the sensor ages
/// and adjusted values decline, f3 remains elevated (it tracks the signal with a time
/// constant of thousands of samples). The gap (f3 - adjusted) represents the accumulated
/// sensor degradation. This gap is integrated one-directionally (only positive gaps
/// accumulate) to produce a monotonically growing compensation bias.
///
/// The cumulative bias feeds into ESA compensationSize, which averages over 5 terms
/// and adds to the adjusted value. This naturally produces the observed native behavior:
///   - Early life (row 100):  offset ≈ 0.0 mmol/L
///   - Mid life (row 5000):   offset ≈ 0.6 mmol/L
///   - Late life (row 20000): offset ≈ 3.0 mmol/L
///   - End of life (row 27000): offset ≈ 3.0 mmol/L (capped)
///
/// Parameters tuned via grid search against CSV ground truth:
///   rate=0.0012, cap=3.0, min_sc=5
///   Best overall MAE: 0.516, late-life (>1000) MAE: 0.500
private struct SiDegradationTracker: Codable {
    var cumulativeBias: Float = 0

    /// Accumulation rate per process3 call. Each unit of (f3 - adjusted) gap
    /// adds this much to the cumulative bias. Tuned against 27K-row CSV export.
    static let accumulationRate: Float = 0.0012

    /// Maximum cumulative bias in mmol/L. Prevents runaway in extremely long
    /// sensor sessions. Native data shows offset plateaus around 3.0-3.5.
    static let maxBias: Float = 3.0

    /// Minimum stageCount before tracking begins. Allows f3 to initialize
    /// from zero before we start measuring gaps. stageCount=5 → index=30.
    static let minStageCount: Int = 5

    /// Update with current adjusted value and f3 (ultra-slow biquad) output.
    /// Returns cumulative compensation bias to add to ESA compensationSize.
    mutating func update(adjusted: Float, f3Output: Float, stageCount: Int) -> Float {
        guard stageCount >= Self.minStageCount else { return 0 }

        // One-directional accumulation: only when f3 is above current adjusted.
        // This naturally grows over sensor life because:
        //   - f3 tracks the long-term average with extreme lag
        //   - When glucose drops (sensor degradation OR just low readings),
        //     f3 stays elevated → positive gap → bias grows
        //   - When glucose rises above f3, gap=0 → no accumulation
        //   - Net effect: monotonically growing compensation
        let gap = max(f3Output - adjusted, 0)
        cumulativeBias += gap * Self.accumulationRate
        cumulativeBias = min(cumulativeBias, Self.maxBias)

        return cumulativeBias
    }
}

/// Clipping_filter: receives input + 5 parallel filter outputs + temperature delta.
/// Selects/blends between filter outputs based on signal stability and rate of change.
///
/// The 5 filters have different frequency characteristics:
///   Stage 1 (b0=0.80): fast tracker, barely smooths — poles near Nyquist
///   Stage 5 (b0=0.02): medium low-pass — moderate smoothing
///   Stage 2 (b0=0.005): significant low-pass — slow tracking
///   Stage 4 (b0=0.003): heavy low-pass — very slow
///   Stage 3 (b0=0.0001): extreme low-pass — glacial adaptation
///
/// Signal dynamics determine which filter output to use:
///   Stable signal → faster filter (tracks accurately)
///   Rapidly changing → slower filter (smooths noise/spikes)
private struct SiClippingFilterState: Codable {
    static let windowSize = 5

    var recentValues: [Float] = []
    var recentRates: [Float] = []
    var stabilityCounter: Int = 0
    var calibrationBaseline = SiCalibrationBaselineState()

    mutating func update(
        input: Float,
        filters: SiFunctionFilterParallelState.ParallelOutputs,
        tempDeltaAvg: Float,
        stageCount: Int
    ) -> Float {
        // Track input and rate of change
        let previousInput = recentValues.last ?? input
        recentValues.append(input)
        if recentValues.count > Self.windowSize {
            recentValues.removeFirst(recentValues.count - Self.windowSize)
        }

        _ = calibrationBaseline.update(current: input, stageCount: stageCount)

        let rate = abs(input - previousInput)
        recentRates.append(rate)
        if recentRates.count > Self.windowSize {
            recentRates.removeFirst(recentRates.count - Self.windowSize)
        }

        // During early convergence, pass through
        guard stageCount >= 2 else {
            return input
        }

        // Average rate of change
        let avgRate = recentRates.reduce(0, +) / Float(recentRates.count)

        // Stability tracking
        if avgRate < 0.15 {
            stabilityCounter = min(stabilityCounter + 1, 100)
        } else {
            stabilityCounter = max(stabilityCounter - 2, 0)
        }

        // Filter selection based on signal dynamics.
        // Native uses thresholds 0x13 (19) and 0x02 from disassembly.
        var result: Float
        if stabilityCounter >= 19 {
            // Very stable: blend fast tracker with medium smoother
            result = 0.3 * filters.f1 + 0.7 * filters.f5
        } else if stabilityCounter >= 2 {
            // Moderately stable: use medium smoother
            result = filters.f5
        } else if avgRate < 0.5 {
            // Active signal: blend medium and slow smoothers
            let blend = min(avgRate / 0.5, 1.0)
            result = filters.f5 * (1.0 - blend) + filters.f2 * blend
        } else {
            // Rapid change: heavy smoothing to resist noise
            result = 0.6 * filters.f2 + 0.4 * filters.f4
        }

        // Note: the native Clipping_filter is 28K instructions and handles degradation
        // compensation internally. Our simplified version handles filter selection only.
        // Degradation compensation is handled by SiDegradationTracker at the pipeline level.

        return result
    }
}

/// Temperature-dependent calibration adjustment (Δ_temp / s27).
///
/// Two regimes:
///
/// **Warmup** (indices ≤ 200): Exponential decay model calibrated against 20 native
/// process3 outputs at indices 5-100, MAE=0.15 mmol/L. Handles the cold→body-temp
/// transition where sensor readings are unstable.
///
/// **Steady-state** (indices > 605): Δ_temp = 0.5 (from third-party algorithm analysis
/// and confirmed by native behavior). The sensor is at body temperature and the
/// adjustment is a simple constant.
///
/// Blend zone (200-605) smoothly transitions between the two regimes.
private struct SiAdjustmentTreeState: Codable {
    var adjustmentFactor: Float = 0.5 // [0x54] s27 / Δ_temp

    // Warmup exponential model (calibrated against 20 ground-truth points, indices 5-100)
    private static let warmupAmplitude: Float = -5.9
    private static let warmupDecayRate: Float = 1.327
    private static let warmupCenter: Float = 11.1       // s31 at first process3 output (temp=31.1°C)
    private static let warmupBaseline: Float = 0.88
    private static let driftRate: Float = 0.0116
    private static let maxDrift: Float = 1.15

    // Blend zone: warmup → steady-state
    private static let blendStart = 200   // pure warmup below this
    private static let blendEnd = 605     // pure steady-state above this (from third-party doc)

    // Steady-state constant from third-party algorithm analysis:
    // Δ_temp = 0.5 when index > 605
    private static let steadyStateDelta: Float = 0.5

    mutating func update(temperatureC: Float, index: Int) -> Float {
        let s31 = temperatureC - 20.0

        // ── Warmup model (exponential + drift) ──
        let warmup = Self.warmupAmplitude * exp(-Self.warmupDecayRate * (s31 - Self.warmupCenter))
        let drift = min(Self.driftRate * Float(max(index - 5, 0)), Self.maxDrift)
        let warmupS27 = warmup + Self.warmupBaseline + drift

        // ── Steady-state: Δ_temp = 0.5 ──
        let steadyS27 = Self.steadyStateDelta

        // ── Blend: warmup → steady-state over indices 200-605 ──
        let blend: Float
        if index < Self.blendStart {
            blend = 0  // pure warmup
        } else if index >= Self.blendEnd {
            blend = 1  // pure steady-state
        } else {
            blend = Float(index - Self.blendStart) / Float(Self.blendEnd - Self.blendStart)
        }

        adjustmentFactor = (1 - blend) * warmupS27 + blend * steadyS27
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

/// CGM_Calibration: native function at 0x98b4, ~675 instructions.
///
/// Confirmed by disassembly: when m_bg (meter blood glucose from fingerstick) = 0,
/// which is ALWAYS the case in our trace data (all 25K entries), this function
/// is a no-op that returns the existing offset unchanged (starts at 0, stays 0).
///
/// Proof from native disassembly:
///   0x9a80: ldr d0, [x0, #0x98]   // d0 = highWatermark (starts at 0, zeroed ctx)
///   0x9a84: fcmp d0, #0.0          // compare with 0
///   0x9a88: b.pl 0x9c18            // if >= 0 (N flag clear) → EARLY RETURN
///   0x9c18: ldr d0, [x0]           // load existing offset (0)
///   0x9c1c: b 0xae8c              // return it unchanged
///
/// highWatermark is only modified in the m_bg>0 code path, which never runs.
/// Therefore highWatermark stays 0, fcmp(0, 0) → EQ (N=0), b.pl branches,
/// and the function always returns the initial offset value of 0.
///
/// The growing display-raw offset seen in late sensor life comes from the
/// ClippingFilter + ESA compensation pipeline, NOT from CGM_Calibration.
///
/// If fingerstick calibration (m_bg>0) is ever supported, this will need
/// the full implementation with trend selection, gap weighting, etc.
private struct SiCGMCalibrationState: Codable {
    var offset: Float = 0

    /// No-op when m_bg=0. Returns existing offset (always 0).
    mutating func update(adjustedGlucose: Float, index: Int) -> Float {
        return offset
    }

    /// No-op placeholder for future fingerstick calibration support.
    mutating func updateReference(_ displayValue: Double) {
        // When m_bg=0, reference tracking is unnecessary
    }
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
    var degradationTracker = SiDegradationTracker()
    var cgmCalibration = SiCGMCalibrationState()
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
    private static let keyPrefix = "sibionics_algorithm_context_v22_"
    private static let seededDeltaWarmupSamples = 12
    private static let historicalKeyPrefixes = [
        "sibionics_algorithm_context_v22_",
        "sibionics_algorithm_context_v21_",
        "sibionics_algorithm_context_v20_",
        "sibionics_algorithm_context_v19_",
        "sibionics_algorithm_context_v18_",
        "sibionics_algorithm_context_v17_",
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
        // Preserve calibration configuration (shortCode, sensitivity) across reset.
        // reset() is meant to wipe processing state, not sensor-specific configuration
        // that was set by configure().
        let savedCalibration = snapshot.calibration
        snapshot = SiBionicsAlgorithmSnapshot()
        snapshot.calibration = savedCalibration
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
        let deconvExploded = snapshot.deconvolution.samples.contains { abs($0) > 50 }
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
            return max(quantize(rawMmol), 0)
        }
        return max(quantize(rawMmol + snapshot.livePollDeltaMmol), 0)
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

        // Clamp to non-negative: negative glucose is not physiologically possible.
        // Dying sensors produce low raw values where s27 > compensated, yielding
        // negative adjusted values. The pollDelta mechanism can propagate this to
        // non-process3 indices. Clamp here as the final safety net.
        let clampedDisplay = max(finalDisplay, 0)
        snapshot.trend.update(clampedDisplay)
        snapshot.lastIndex = index
        snapshot.lastDisplayMmol = clampedDisplay
        return clampedDisplay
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

        // Step 9: ESA_Compensate — receives the adjusted value (s13), not clipping output.
        //
        // The native 28K-instruction Clipping_filter computes a single compensation value
        // that includes both short-term filter dynamics and long-term degradation tracking.
        // Since we can't fully reverse those 28K instructions, we approximate:
        //
        // Previously we used (clipped - adjusted) + degradationComp, but this double-counts
        // because the clipping filter's slow-tracking filters (f5, f2, f4) already partially
        // track the same long-term decline that the degradation tracker captures via f3.
        // This caused over-compensation: e.g., at idx=11000, output was 7.4 vs native ~5.5.
        //
        // Fix v21: use only the cumulative f3-gap as ESA compensation.
        // Fix v22: signal-dependent scaling — native compensates MORE at low glucose,
        // LESS at high glucose. CSV analysis shows: at adj=0 → comp≈3.1, at adj=8.5 → comp≈0.95.
        // Model: effective = max(0, cumBias - 0.08 * adjusted).
        // This eliminates the "sliding offset" artifact where high-glucose spikes were
        // over-compensated (e.g., idx=10000 raw=7.5: old +1.0 error → new +0.5).
        // Validated: MAE 0.362 → 0.291 (20% improvement), 87% within ±0.5 mmol/L.
        let degradationComp = snapshot.degradationTracker.update(
            adjusted: adjusted, f3Output: filterOutputs.f3, stageCount: stageCount
        )
        let signalDependentComp = max(Float(0), degradationComp - 0.08 * max(adjusted, 0))
        snapshot.esaCompensate.compensationSize = signalDependentComp
        let esaResult = snapshot.esaCompensate.update(current: adjusted)

        // Step 10: Regular_deconvolution — 29-tap FIR lag correction
        // Native: amplifies peaks/valleys by subtracting weighted past values.
        // Passthrough outside 3.5-15.0 mmol/L range.
        let deconvolved = snapshot.deconvolution.update(esaResult)

        // Step 11: CGM_Calibration — always returns 0 when m_bg=0 (no fingerstick).
        // Confirmed by disassembly: highWatermark stays 0 → b.pl early return.
        // The growing display offset comes from ClippingFilter baseline + ESA, not here.
        if index >= 6 {
            snapshot.calibrationOffset = snapshot.cgmCalibration.update(
                adjustedGlucose: adjusted,
                index: index
            )
        }
        let withCalibration = deconvolved + snapshot.calibrationOffset

        // Step 12: Native final rounding: round(value * 10) / 10.0
        // Clamp to non-negative: the native algorithm never produces negative glucose.
        // Dying sensors (raw < s27/sensitivity) would otherwise go negative.
        let rounded = max(nativeRoundToOneDecimal(withCalibration), 0)

        // Store display value for CGM_Calibration reference (no-op when m_bg=0)
        snapshot.cgmCalibration.updateReference(Double(rounded))

        // Diagnostic: log pipeline values at key points (every 500th index)
        if index % 500 == 0 || index <= 50 {
            let dt = snapshot.degradationTracker
            print("[SiAlg] idx=\(index) raw=\(String(format: "%.1f", rawMmol)) adj=\(String(format: "%.2f", adjusted)) f3=\(String(format: "%.2f", filterOutputs.f3)) cumBias=\(String(format: "%.3f", dt.cumulativeBias)) sigDep=\(String(format: "%.3f", signalDependentComp)) esa=\(String(format: "%.2f", esaResult)) → out=\(String(format: "%.1f", rounded))")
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

// MARK: - Algorithm Validation

/// Validate our pipeline against known native processAlgorithmContext3 output.
/// Ground truth from real JugglucoNG log (sensor 47PV45HH, Chinese v115G, sensitivity=1.29).
///
/// CRITICAL: The validator must feed ALL indices sequentially because the Kalman filter,
/// temperature averaging, and other stateful components depend on seeing every reading
/// in order. Skipping indices causes the internal state to diverge from what the native
/// algorithm would compute.
enum SiBionicsAlgorithmValidator {
    struct DataPoint {
        let index: Int
        let rawMmol: Float
        let tempC: Float
        let nativeProcess3: Float  // process3 return value (0.0 = returned 0)
        let nativeDisplay: Float   // Final display value after offset mechanism (mgdL/18.0)
    }

    /// Complete sequential data from JugglucoNG log, indices 1-100.
    /// Source: /Users/ctqwa/Downloads/thatwasreal.txt
    /// Sensor: 47PV45HH (Chinese SiBionics, v115G algorithm, sensitivity=1.29)
    static let allDataPoints: [DataPoint] = [
        // Warmup: indices 1-4, native returns 0, raw values are wildly unstable
        DataPoint(index: 1,   rawMmol: 18.8, tempC: 27.2, nativeProcess3: 0.0, nativeDisplay: 0.0),
        DataPoint(index: 2,   rawMmol: 11.6, tempC: 28.5, nativeProcess3: 0.0, nativeDisplay: 0.0),
        DataPoint(index: 3,   rawMmol: 6.7,  tempC: 29.7, nativeProcess3: 0.0, nativeDisplay: 0.0),
        DataPoint(index: 4,   rawMmol: 4.8,  tempC: 30.4, nativeProcess3: 0.0, nativeDisplay: 0.0),
        // First process3 output at index 5
        DataPoint(index: 5,   rawMmol: 4.7,  tempC: 31.1, nativeProcess3: 8.8, nativeDisplay: 8.777778),
        DataPoint(index: 6,   rawMmol: 5.1,  tempC: 31.4, nativeProcess3: 0.0, nativeDisplay: 9.222222),
        DataPoint(index: 7,   rawMmol: 5.6,  tempC: 31.7, nativeProcess3: 0.0, nativeDisplay: 9.722222),
        DataPoint(index: 8,   rawMmol: 6.0,  tempC: 32.1, nativeProcess3: 0.0, nativeDisplay: 10.111111),
        DataPoint(index: 9,   rawMmol: 6.3,  tempC: 32.0, nativeProcess3: 0.0, nativeDisplay: 10.388889),
        DataPoint(index: 10,  rawMmol: 6.8,  tempC: 32.3, nativeProcess3: 7.0, nativeDisplay: 7.0),
        DataPoint(index: 11,  rawMmol: 7.1,  tempC: 32.6, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 12,  rawMmol: 7.2,  tempC: 32.7, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 13,  rawMmol: 7.3,  tempC: 32.9, nativeProcess3: 0.0, nativeDisplay: 7.500000),
        DataPoint(index: 14,  rawMmol: 7.4,  tempC: 33.2, nativeProcess3: 0.0, nativeDisplay: 7.611111),
        DataPoint(index: 15,  rawMmol: 7.5,  tempC: 33.4, nativeProcess3: 7.1, nativeDisplay: 7.111111),
        DataPoint(index: 16,  rawMmol: 7.7,  tempC: 33.3, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 17,  rawMmol: 7.8,  tempC: 33.5, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 18,  rawMmol: 7.8,  tempC: 33.7, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 19,  rawMmol: 7.8,  tempC: 33.9, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 20,  rawMmol: 7.8,  tempC: 33.9, nativeProcess3: 7.0, nativeDisplay: 7.0),
        DataPoint(index: 21,  rawMmol: 7.8,  tempC: 33.9, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 22,  rawMmol: 7.9,  tempC: 33.8, nativeProcess3: 0.0, nativeDisplay: 7.111111),
        DataPoint(index: 23,  rawMmol: 8.0,  tempC: 33.9, nativeProcess3: 0.0, nativeDisplay: 7.222222),
        DataPoint(index: 24,  rawMmol: 8.0,  tempC: 33.8, nativeProcess3: 0.0, nativeDisplay: 7.222222),
        DataPoint(index: 25,  rawMmol: 8.0,  tempC: 34.0, nativeProcess3: 6.8, nativeDisplay: 6.777778),
        DataPoint(index: 26,  rawMmol: 8.0,  tempC: 34.0, nativeProcess3: 0.0, nativeDisplay: 6.777778),
        DataPoint(index: 27,  rawMmol: 8.1,  tempC: 34.2, nativeProcess3: 0.0, nativeDisplay: 6.888889),
        DataPoint(index: 28,  rawMmol: 8.2,  tempC: 34.3, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 29,  rawMmol: 8.3,  tempC: 34.3, nativeProcess3: 0.0, nativeDisplay: 7.111111),
        DataPoint(index: 30,  rawMmol: 8.4,  tempC: 34.4, nativeProcess3: 7.7, nativeDisplay: 7.722222),
        DataPoint(index: 31,  rawMmol: 8.5,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 32,  rawMmol: 8.5,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 33,  rawMmol: 8.6,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 34,  rawMmol: 8.6,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 35,  rawMmol: 8.7,  tempC: 34.7, nativeProcess3: 7.7, nativeDisplay: 7.722222),
        DataPoint(index: 36,  rawMmol: 8.8,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 37,  rawMmol: 8.9,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 38,  rawMmol: 8.9,  tempC: 34.5, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 39,  rawMmol: 9.0,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 8.0),
        DataPoint(index: 40,  rawMmol: 9.1,  tempC: 34.3, nativeProcess3: 7.8, nativeDisplay: 7.777778),
        DataPoint(index: 41,  rawMmol: 9.2,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 42,  rawMmol: 9.2,  tempC: 34.0, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 43,  rawMmol: 9.2,  tempC: 34.1, nativeProcess3: 0.0, nativeDisplay: 7.888889),
        DataPoint(index: 44,  rawMmol: 9.1,  tempC: 34.3, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 45,  rawMmol: 9.1,  tempC: 34.2, nativeProcess3: 7.8, nativeDisplay: 7.777778),
        DataPoint(index: 46,  rawMmol: 9.0,  tempC: 34.3, nativeProcess3: 0.0, nativeDisplay: 7.722222),
        DataPoint(index: 47,  rawMmol: 9.0,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.722222),
        DataPoint(index: 48,  rawMmol: 9.1,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 49,  rawMmol: 9.1,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.777778),
        DataPoint(index: 50,  rawMmol: 9.2,  tempC: 34.4, nativeProcess3: 7.6, nativeDisplay: 7.611111),
        DataPoint(index: 51,  rawMmol: 9.2,  tempC: 34.4, nativeProcess3: 0.0, nativeDisplay: 7.611111),
        DataPoint(index: 52,  rawMmol: 9.2,  tempC: 34.5, nativeProcess3: 0.0, nativeDisplay: 7.611111),
        DataPoint(index: 53,  rawMmol: 9.2,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.611111),
        DataPoint(index: 54,  rawMmol: 9.1,  tempC: 34.5, nativeProcess3: 0.0, nativeDisplay: 7.500000),
        DataPoint(index: 55,  rawMmol: 9.1,  tempC: 34.5, nativeProcess3: 7.4, nativeDisplay: 7.388889),
        DataPoint(index: 56,  rawMmol: 9.1,  tempC: 34.5, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 57,  rawMmol: 9.0,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 58,  rawMmol: 9.0,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 59,  rawMmol: 9.0,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 60,  rawMmol: 9.0,  tempC: 34.6, nativeProcess3: 7.2, nativeDisplay: 7.222222),
        DataPoint(index: 61,  rawMmol: 9.1,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.277778),
        DataPoint(index: 62,  rawMmol: 9.2,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 63,  rawMmol: 9.2,  tempC: 34.6, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 64,  rawMmol: 9.2,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.388889),
        DataPoint(index: 65,  rawMmol: 9.2,  tempC: 34.5, nativeProcess3: 7.3, nativeDisplay: 7.277778),
        DataPoint(index: 66,  rawMmol: 9.1,  tempC: 34.5, nativeProcess3: 0.0, nativeDisplay: 7.222222),
        DataPoint(index: 67,  rawMmol: 9.0,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.111111),
        DataPoint(index: 68,  rawMmol: 8.9,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 69,  rawMmol: 8.9,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 70,  rawMmol: 8.9,  tempC: 34.6, nativeProcess3: 7.0, nativeDisplay: 7.0),
        DataPoint(index: 71,  rawMmol: 8.9,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 72,  rawMmol: 8.9,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 73,  rawMmol: 8.9,  tempC: 34.7, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 74,  rawMmol: 8.9,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 7.0),
        DataPoint(index: 75,  rawMmol: 8.9,  tempC: 34.9, nativeProcess3: 6.9, nativeDisplay: 6.888889),
        DataPoint(index: 76,  rawMmol: 8.9,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 6.888889),
        DataPoint(index: 77,  rawMmol: 8.9,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 6.888889),
        DataPoint(index: 78,  rawMmol: 8.9,  tempC: 34.9, nativeProcess3: 0.0, nativeDisplay: 6.888889),
        DataPoint(index: 79,  rawMmol: 8.8,  tempC: 34.9, nativeProcess3: 0.0, nativeDisplay: 6.777778),
        DataPoint(index: 80,  rawMmol: 8.7,  tempC: 34.8, nativeProcess3: 6.7, nativeDisplay: 6.722222),
        DataPoint(index: 81,  rawMmol: 8.7,  tempC: 34.9, nativeProcess3: 0.0, nativeDisplay: 6.722222),
        DataPoint(index: 82,  rawMmol: 8.8,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 6.777778),
        DataPoint(index: 83,  rawMmol: 8.8,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 6.777778),
        DataPoint(index: 84,  rawMmol: 8.7,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 6.722222),
        DataPoint(index: 85,  rawMmol: 8.7,  tempC: 35.0, nativeProcess3: 6.6, nativeDisplay: 6.611111),
        DataPoint(index: 86,  rawMmol: 8.6,  tempC: 34.9, nativeProcess3: 0.0, nativeDisplay: 6.500000),
        DataPoint(index: 87,  rawMmol: 8.6,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 6.500000),
        DataPoint(index: 88,  rawMmol: 8.5,  tempC: 34.8, nativeProcess3: 0.0, nativeDisplay: 6.388889),
        DataPoint(index: 89,  rawMmol: 8.4,  tempC: 34.9, nativeProcess3: 0.0, nativeDisplay: 6.277778),
        DataPoint(index: 90,  rawMmol: 8.3,  tempC: 35.0, nativeProcess3: 6.4, nativeDisplay: 6.388889),
        DataPoint(index: 91,  rawMmol: 8.3,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 6.388889),
        DataPoint(index: 92,  rawMmol: 8.2,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 6.277778),
        DataPoint(index: 93,  rawMmol: 8.2,  tempC: 35.0, nativeProcess3: 0.0, nativeDisplay: 6.277778),
        DataPoint(index: 94,  rawMmol: 8.2,  tempC: 35.1, nativeProcess3: 0.0, nativeDisplay: 6.277778),
        DataPoint(index: 95,  rawMmol: 8.1,  tempC: 35.2, nativeProcess3: 6.1, nativeDisplay: 6.111111),
        DataPoint(index: 96,  rawMmol: 8.1,  tempC: 35.2, nativeProcess3: 0.0, nativeDisplay: 6.111111),
        DataPoint(index: 97,  rawMmol: 8.1,  tempC: 35.1, nativeProcess3: 0.0, nativeDisplay: 6.111111),
        DataPoint(index: 98,  rawMmol: 8.2,  tempC: 35.2, nativeProcess3: 0.0, nativeDisplay: 6.222222),
        DataPoint(index: 99,  rawMmol: 8.1,  tempC: 35.2, nativeProcess3: 0.0, nativeDisplay: 6.111111),
        DataPoint(index: 100, rawMmol: 8.1,  tempC: 35.2, nativeProcess3: 6.0, nativeDisplay: 6.0),
    ]

    /// Run validation: feed ALL indices sequentially to the pipeline, compare at process3 output points.
    static func validate() {
        let ctx = SiBionicsAlgorithmContext(serial: "__validation_test__")
        ctx.configure(shortCode: "47PV45HH", sensitivity: 1.29)

        print("╔══════╦═══════╦═══════╦════════════╦═══════════╦═══════════╦═════════╦═══════════╗")
        print("║  Idx ║  Raw  ║  Temp ║ Native p3  ║ Our p3    ║ Native Dn ║  Our Dn ║  Error    ║")
        print("╠══════╬═══════╬═══════╬════════════╬═══════════╬═══════════╬═════════╬═══════════╣")

        var totalP3Error: Float = 0
        var totalDisplayError: Float = 0
        var p3ErrorCount = 0
        var displayErrorCount = 0

        for dp in allDataPoints {
            // Feed every index to the pipeline sequentially
            let ourResult = ctx.process(rawMmol: dp.rawMmol, temperatureC: dp.tempC,
                                         index: dp.index, mode: .replay)
            let ourMgdl = Int(round(ourResult * 18.0))
            let ourDisplay = Float(ourMgdl) / 18.0

            // Only compare at process3 output points (every 5th, and only after warmup)
            if dp.nativeProcess3 > 0.1 {
                let p3Error = ourResult - dp.nativeProcess3
                totalP3Error += abs(p3Error)
                p3ErrorCount += 1
                print(String(format: "║ %4d ║ %5.1f ║ %5.1f ║   %6.1f   ║  %7.1f  ║ %9.6f ║ %7.6f ║ %+7.2f   ║",
                             dp.index, dp.rawMmol, dp.tempC,
                             dp.nativeProcess3, ourResult, dp.nativeDisplay, ourDisplay, p3Error))
            } else if dp.nativeDisplay > 0.1 {
                // Non-process3 indices: compare display value (raw + offset)
                let dispError = ourDisplay - dp.nativeDisplay
                totalDisplayError += abs(dispError)
                displayErrorCount += 1
                // Only print display errors > 0.5 mmol/L to keep output readable
                if abs(dispError) > 0.5 {
                    print(String(format: "║ %4d ║ %5.1f ║ %5.1f ║      -     ║     -    ║ %9.6f ║ %7.6f ║ %+7.2f D ║",
                                 dp.index, dp.rawMmol, dp.tempC,
                                 dp.nativeDisplay, ourDisplay, dispError))
                }
            }
        }

        print("╚══════╩═══════╩═══════╩════════════╩═══════════╩═══════════╩═════════╩═══════════╝")
        if p3ErrorCount > 0 {
            print("[SiAlg-Validate] Process3 MAE: \(String(format: "%.3f", totalP3Error / Float(p3ErrorCount))) mmol/L over \(p3ErrorCount) calibration points")
        }
        if displayErrorCount > 0 {
            print("[SiAlg-Validate] Display MAE:  \(String(format: "%.3f", totalDisplayError / Float(displayErrorCount))) mmol/L over \(displayErrorCount) offset-applied points")
        }

        // Clean up
        UserDefaults.standard.removeObject(forKey: "sibionics_algorithm_context_v18___validation_test__")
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
