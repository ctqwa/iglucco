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

private struct SiFunctionFilterCascadeState: Codable {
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

    mutating func update(input: Float, index: Int) -> Float {
        let stageCount = max(index / 5 - 1, 0)
        var value = input
        value = stage1.update(input: value, stageCount: stageCount)
        value = stage2.update(input: value, stageCount: stageCount)
        value = stage3.update(input: value, stageCount: stageCount)
        value = stage4.update(input: value, stageCount: stageCount)
        value = stage5.update(input: value, stageCount: stageCount)
        return value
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
    var baseOffsetMmol: Float = 0.2
    var seededBaseOffsetMmol: Float?
    var sensitivity: Float = 1.27
    var shortCode: String = "GEPD802J"
}

private struct SiBionicsAlgorithmSnapshot: Codable {
    var livePollDeltaMmol: Float = 0
    var abnormalJudgement = SiAbnormalJudgementState()
    var currentCorrection = SiCurrentCorrectionState()
    var esaCompensate = SiESACompensateState()
    var functionFilters = SiFunctionFilterCascadeState()
    var kalman = SiKalmanState()
    var temperature = SiTemperatureState()
    var deconvolution = SiDeconvolutionState()
    var trend = SiTrendState()
    var calibration = SiCalibrationState()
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
    private static let keyPrefix = "sibionics_algorithm_context_v14_"
    private static let empiricalLowRangeRawThreshold: Float = 2.5
    private static let seededDeltaWarmupSamples = 12
    private static let historicalKeyPrefixes = [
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
    private var usesChineseEmpiricalLowRange = false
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
        snapshot.calibration.shortCode = shortCode
        snapshot.calibration.sensitivity = sensitivity
        usesChineseEmpiricalLowRange = useChineseEmpiricalLowRange
            && shortCode.hasPrefix("47PV")
            && SiBionicsSensitivityDecoder.tryDecode(shortCode: shortCode) != nil

        // The exact ESA helper is known, but the native feed into compensationSize is not
        // recovered yet. Keep this state cleared on configure so reconnects do not inherit
        // stale late-stage additive terms from older heuristic runs.
        snapshot.esaCompensate = SiESACompensateState()

        repairExplodedLateStageStateIfNeeded()
    }

    func persist() {
        let key = Self.keyPrefix + serial
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        Self.defaults.set(data, forKey: key)
    }

    private func repairExplodedLateStageStateIfNeeded() {
        let seed = snapshot.livePollDeltaMmol.isFinite && abs(snapshot.livePollDeltaMmol) > 0.1
            ? snapshot.livePollDeltaMmol
            : 0.2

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
        let baseOffsetExploded = abs(snapshot.calibration.baseOffsetMmol) > 4

        if deconvExploded || esaExploded || filtersExploded || baseOffsetExploded {
            snapshot.esaCompensate = SiESACompensateState()
            snapshot.functionFilters = SiFunctionFilterCascadeState()
            snapshot.deconvolution = SiDeconvolutionState()
            snapshot.calibration.seededBaseOffsetMmol = seed
            snapshot.calibration.baseOffsetMmol = seed
        } else if snapshot.calibration.seededBaseOffsetMmol == nil,
                  seed.isFinite {
            snapshot.calibration.seededBaseOffsetMmol = seed
            snapshot.calibration.baseOffsetMmol = clamp(snapshot.calibration.baseOffsetMmol, min: seed - 0.75, max: seed + 0.75)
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
        snapshot.calibration.seededBaseOffsetMmol = delta
        snapshot.calibration.baseOffsetMmol = delta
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

    private func process3Candidate(rawMmol: Float, temperatureC: Float, index: Int) -> Float? {
        let quantized: Float
        let indexMinusOne = max(index - 1, 0)

        let abnormalFlags = snapshot.abnormalJudgement.evaluate(
            current: rawMmol,
            temperatureC: temperatureC,
            index: indexMinusOne
        )
        let correctedRaw = snapshot.currentCorrection.update(currentRaw: rawMmol, index: indexMinusOne)

        if (abnormalFlags & 0x30) != 0 {
            return nil
        }

        if usesChineseEmpiricalLowRange {
            quantized = empiricalNativeSequentialCandidate(rawMmol: correctedRaw, temperatureC: temperatureC)
        } else {
            if shouldUseEmpiricalLowRangeBootstrap(for: rawMmol) {
                quantized = empiricalLowRangeCandidate(rawMmol: rawMmol)
                return quantized
            }

            let filteredRaw = snapshot.kalman.update(measurement: correctedRaw, index: index)
            let compensatedMmol = temperatureCompensatedMmol(rawMmol: filteredRaw, temperatureC: temperatureC, index: index)

            guard index % 5 == 0 else { return nil }

            let compensated = compensatedMmol + snapshot.calibration.baseOffsetMmol
            _ = snapshot.functionFilters.update(input: compensated, index: index)
            _ = snapshot.esaCompensate.update(current: 0)
            let smoothed = snapshot.deconvolution.update(compensated)
            quantized = quantize(smoothed)

            let offsetTarget = clamp(quantized - compensatedMmol, min: -4.0, max: 4.0)
            let lowerBound: Float
            let upperBound: Float
            if let seeded = snapshot.calibration.seededBaseOffsetMmol {
                lowerBound = seeded - 0.75
                upperBound = seeded + 0.75
            } else {
                lowerBound = -6.0
                upperBound = 6.0
            }
            snapshot.calibration.baseOffsetMmol = clamp(snapshot.calibration.baseOffsetMmol * 0.995 + offsetTarget * 0.005, min: lowerBound, max: upperBound)
            snapshot.esaCompensate.compensationSize = 0
        }

        return quantized
    }

    private func empiricalNativeSequentialCandidate(rawMmol: Float, temperatureC: Float) -> Float {
        let raw = clamp(rawMmol, min: 0.6, max: 20.0)
        let temp = clamp(temperatureC, min: 10.0, max: 42.0)

        guard let lastDisplay = snapshot.lastDisplayMmol, lastDisplay.isFinite, lastDisplay > 0 else {
            return empiricalNativeSurfaceCandidate(rawMmol: rawMmol, temperatureC: temperatureC)
        }

        let previousRaw = snapshot.currentCorrection.previousRaw > 0 ? snapshot.currentCorrection.previousRaw : raw
        let rawDelta = raw - previousRaw

        let predicted: Float
        if raw < 3.0 {
            if rawDelta >= 0 {
                predicted = 0.08350264
                    + 0.002348323 * raw
                    - 0.0018444091 * temp
                    + 0.9945648 * lastDisplay
                    + 0.89403266 * rawDelta
            } else {
                predicted = 0.07952865
                    + 0.008245302 * raw
                    - 0.0014332174 * temp
                    + 0.9881151 * lastDisplay
                    + 0.8365439 * rawDelta
            }
        } else if raw < 6.0 {
            if rawDelta >= 0 {
                predicted = 0.11772952
                    + 0.0013990237 * raw
                    - 0.0029515566 * temp
                    + 0.9957251 * lastDisplay
                    + 0.9226129 * rawDelta
            } else {
                predicted = 0.18361199
                    + 0.0006734727 * raw
                    - 0.004891406 * temp
                    + 0.9957198 * lastDisplay
                    + 0.83938146 * rawDelta
            }
        } else {
            if rawDelta >= 0 {
                predicted = -0.16883014
                    + 0.013714054 * raw
                    + 0.00461097 * temp
                    + 0.98634624 * lastDisplay
                    + 0.78465027 * rawDelta
            } else {
                predicted = 0.61462486
                    + 0.0045581334 * raw
                    - 0.01711407 * temp
                    + 0.98988277 * lastDisplay
                    + 0.7185265 * rawDelta
            }
        }

        let surface = empiricalNativeSurfaceCandidate(rawMmol: rawMmol, temperatureC: temperatureC)
        let surfaceWeight: Float
        if raw < 3.0 {
            surfaceWeight = 0.15
        } else if raw < 6.0 {
            surfaceWeight = 0.35
        } else {
            surfaceWeight = 0.25
        }

        let blended = predicted * (1 - surfaceWeight) + surface * surfaceWeight
        return quantizeToWholeMgdl(blended)
    }

    private func empiricalNativeSurfaceCandidate(rawMmol: Float, temperatureC: Float) -> Float {
        let raw = clamp(rawMmol, min: 0.6, max: 20.0)
        let temp = clamp(temperatureC, min: 10.0, max: 42.0)

        let predicted: Float
        if raw < 3.0 {
            predicted = -5.3696069
                + 9.2629390 * raw
                - 0.20957228 * raw * raw
                + 0.22256812 * temp
                - 0.22727144 * raw * temp
        } else if raw < 6.0 {
            predicted = 3.0307922
                + 2.5681720 * raw
                + 0.04534479 * raw * raw
                + 0.018835336 * temp
                - 0.070477605 * raw * temp
        } else {
            predicted = 66.48817
                - 7.22529 * raw
                + 0.039885994 * raw * raw
                - 1.8026463 * temp
                + 0.21187358 * raw * temp
        }

        return quantizeToWholeMgdl(predicted)
    }

    private func shouldUseEmpiricalLowRangeBootstrap(for rawMmol: Float) -> Bool {
        guard usesChineseEmpiricalLowRange,
              rawMmol > 0,
              rawMmol <= Self.empiricalLowRangeRawThreshold else {
            return false
        }

        return abs(snapshot.livePollDeltaMmol) < 0.1
            && abs(replayPollDeltaMmol) < 0.1
    }

    private func empiricalLowRangeCandidate(rawMmol: Float) -> Float {
        let raw = clamp(rawMmol, min: 0.6, max: Self.empiricalLowRangeRawThreshold)

        // Empirical bootstrap from local real-QR Juggluco traces (`sibi.txt`,
        // `sibigap.txt`) for Chinese SiBionics low-range sessions.
        // Piecewise fit works much better than a single curve, especially for
        // the extremely low 0.6-1.2 mmol/L region seen in the current sensor.
        let predicted: Float
        if raw <= 1.2 {
            predicted = 2.8640594 + 0.2710403 * raw + 0.3468353 * raw * raw
        } else {
            predicted = 1.7140924 + 2.4807394 * raw - 0.7142251 * raw * raw
        }

        return quantizeToWholeMgdl(predicted)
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

    private func temperatureDelta(index: Int, temperatureC: Float) -> Float {
        if index > 605 {
            return 0.5
        }
        return 0.2 * (temperatureC - 34.5) + 0.3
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

    private func temperatureCompensatedMmol(rawMmol: Float, temperatureC: Float, index: Int) -> Float {
        let temperatureForCompensation = snapshot.temperature.update(temperatureC, index: index)

        let tempPoly = temperaturePolynomial(temperatureC: temperatureForCompensation)
        let correction = ((rawMmol - 0.5) * (34.0 - tempPoly) * 0.04)
        let correctedMmol = rawMmol + correction
        let deltaTempMmol = temperatureDelta(index: index, temperatureC: temperatureForCompensation)
        return (correctedMmol - deltaTempMmol) / max(snapshot.calibration.sensitivity, 0.8)
    }

    private func quantize(_ value: Float) -> Float {
        quantizeToWholeMgdl(value)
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
