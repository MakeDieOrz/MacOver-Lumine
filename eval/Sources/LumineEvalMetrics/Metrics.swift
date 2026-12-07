// Apache-2.0 — Offline numerical parity evaluation metrics and ML-ADR-0007 red-line gates.
// Zero external dependencies (Foundation only).

import Foundation

public enum EvalThresholds {
    public static let preprocessFirstTokenKLMax: Double = 0.005
    public static let bf16Top1AgreementMin: Double = 0.99
    public static let bf16MeanKLMax: Double = 0.02
    public static let bf16DriftKLMax: Double = 0.03
    public static let bf16DriftRequiredSteps: Int = 150
    public static let awqGrammarValidMin: Double = 1.0
    public static let awqKeyJaccardMin: Double = 0.90
    public static let awqMouseMAEMaxPx: Double = 8.0
    public static let awqMouseCosineMin: Double = 0.96
    public static let thermalDecayMax: Double = 0.20
    public static let soakRequiredSteps: Int = 1000
    public static let slicesPerTurn: Int = 6

    public static let datasetTotalFrames: Int = 200
    public static let datasetPCFrames: Int = 100
    public static let datasetIOSFrames: Int = 100
    public static let datasetCategories: [String] = [
        "exploration",
        "camera_combat",
        "ui_click",
        "loading_black",
        "force_thinking",
    ]
}

public enum EvalMetricsError: Error, LocalizedError, Sendable {
    case invalidInput(String)
    case nonFiniteValue(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        case .nonFiniteValue(let msg): return "Non-finite value: \(msg)"
        }
    }
}

public enum PreprocessingMode: String, Codable, Sendable {
    case uint8
    case float
}

public struct PreprocessingParityResult: Codable, Sendable, Equatable {
    public let gate: String
    public let mode: PreprocessingMode
    public let passed: Bool
    public let hasNonFinite: Bool
    public let maxAbs: Double
    public let maxLSBRatio: Double?
    public let pixelPassed: Bool
    public let firstTokenKL: Double
    public let firstTokenKLThreshold: Double
    public let klPassed: Bool
}

public struct BF16ParityResult: Codable, Sendable, Equatable {
    public let gate: String
    public let passed: Bool
    public let hasNonFinite: Bool
    public let numFrames: Int
    public let top1Agreement: Double
    public let top1Threshold: Double
    public let top1Passed: Bool
    public let meanKL: Double
    public let maxKL: Double
    public let meanKLThreshold: Double
    public let klPassed: Bool
}

public struct BF16DriftResult: Codable, Sendable, Equatable {
    public let gate: String
    public let passed: Bool
    public let hasNonFinite: Bool
    public let numSteps: Int
    public let minSteps: Int
    public let stepsPassed: Bool
    public let finalKL: Double
    public let meanKL: Double
    public let maxKL: Double
    public let driftKLThreshold: Double
    public let klPassed: Bool
}

public struct ActionTurn: Codable, Sendable, Equatable {
    public let dx: Double
    public let dy: Double
    public let wheel: Double
    public let keys: [[String]]
    public let raw: String?

    public init(dx: Double, dy: Double, wheel: Double = 0.0, keys: [[String]], raw: String? = nil) {
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.keys = keys
        self.raw = raw
    }
}

public struct AWQQuantizationResult: Codable, Sendable, Equatable {
    public let gate: String
    public let passed: Bool
    public let numTurns: Int
    public let grammarValidRate: Double
    public let grammarThreshold: Double
    public let grammarPassed: Bool
    public let keyJaccard: Double
    public let keyJaccardThreshold: Double
    public let keyJaccardPassed: Bool
    public let mouseMAEDx: Double
    public let mouseMAEDy: Double
    public let mouseMAEXY: Double
    public let mouseMAEThreshold: Double
    public let mouseMAEPassed: Bool
    public let mouseDirectionCosine: Double
    public let mouseCosineThreshold: Double
    public let mouseCosinePassed: Bool
}

public struct ThermalDecayResult: Codable, Sendable, Equatable {
    public let gate: String
    public let passed: Bool
    public let baselineThroughput: Double
    public let sustainedThroughput: Double
    public let throughputDecay: Double
    public let throughputDecayThreshold: Double
    public let durationMinutes: Double
}

public struct SoakMemoryResult: Codable, Sendable, Equatable {
    public let gate: String
    public let passed: Bool
    public let hasNonFinite: Bool
    public let numSteps: Int
    public let minSteps: Int
    public let baselineRSSMB: Double
    public let tailRSSMB: Double
    public let netGrowthMB: Double
    public let maxNetGrowthMB: Double
}

public struct DatasetCategoryCounts: Codable, Sendable, Equatable {
    public let exploration: Int
    public let camera_combat: Int
    public let ui_click: Int
    public let loading_black: Int
    public let force_thinking: Int

    public init(exploration: Int, camera_combat: Int, ui_click: Int, loading_black: Int, force_thinking: Int) {
        self.exploration = exploration
        self.camera_combat = camera_combat
        self.ui_click = ui_click
        self.loading_black = loading_black
        self.force_thinking = force_thinking
    }
}

public struct DatasetSummary: Codable, Sendable, Equatable {
    public let totalFrames: Int
    public let pcFrames: Int
    public let iosMacoverFrames: Int
    public let categoryCounts: DatasetCategoryCounts

    public init(totalFrames: Int, pcFrames: Int, iosMacoverFrames: Int, categoryCounts: DatasetCategoryCounts) {
        self.totalFrames = totalFrames
        self.pcFrames = pcFrames
        self.iosMacoverFrames = iosMacoverFrames
        self.categoryCounts = categoryCounts
    }
}

public struct DatasetFrame: Codable, Sendable, Equatable {
    public let frameIndex: Int
    public let timestampMs: Int
    public let category: String
    public let imagePath: String
    public let imageSha256: String
    public let width: Int
    public let height: Int
    public let forceThinking: Bool
    public let isLoadingBlack: Bool?
    public let notes: String?

    public init(
        frameIndex: Int,
        timestampMs: Int,
        category: String,
        imagePath: String,
        imageSha256: String,
        width: Int,
        height: Int,
        forceThinking: Bool,
        isLoadingBlack: Bool? = nil,
        notes: String? = nil
    ) {
        self.frameIndex = frameIndex
        self.timestampMs = timestampMs
        self.category = category
        self.imagePath = imagePath
        self.imageSha256 = imageSha256
        self.width = width
        self.height = height
        self.forceThinking = forceThinking
        self.isLoadingBlack = isLoadingBlack
        self.notes = notes
    }
}

public struct DatasetSequence: Codable, Sendable, Equatable {
    public let sequenceId: String
    public let source: String
    public let gameId: String
    public let resolutionTier: String
    public let systemPromptSha256: String
    public let instruction: String
    public let reasoningEnabled: Bool?
    public let frames: [DatasetFrame]

    public init(
        sequenceId: String,
        source: String,
        gameId: String,
        resolutionTier: String,
        systemPromptSha256: String,
        instruction: String,
        reasoningEnabled: Bool? = true,
        frames: [DatasetFrame]
    ) {
        self.sequenceId = sequenceId
        self.source = source
        self.gameId = gameId
        self.resolutionTier = resolutionTier
        self.systemPromptSha256 = systemPromptSha256
        self.instruction = instruction
        self.reasoningEnabled = reasoningEnabled
        self.frames = frames
    }
}

public struct EvalDatasetManifest: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let datasetId: String
    public let description: String?
    public let licenseNote: String?
    public let createdAt: String
    public let obsFps: Int
    public let actionFps: Int
    public let slicesPerTurn: Int
    public let summary: DatasetSummary
    public let sequences: [DatasetSequence]

    public init(
        schemaVersion: String = "1.0",
        datasetId: String,
        description: String? = nil,
        licenseNote: String? = nil,
        createdAt: String,
        obsFps: Int = 5,
        actionFps: Int = 30,
        slicesPerTurn: Int = 6,
        summary: DatasetSummary,
        sequences: [DatasetSequence]
    ) {
        self.schemaVersion = schemaVersion
        self.datasetId = datasetId
        self.description = description
        self.licenseNote = licenseNote
        self.createdAt = createdAt
        self.obsFps = obsFps
        self.actionFps = actionFps
        self.slicesPerTurn = slicesPerTurn
        self.summary = summary
        self.sequences = sequences
    }
}

public struct DatasetValidationResult: Codable, Sendable, Equatable {
    public let valid: Bool
    public let totalFrames: Int
    public let pcFrames: Int
    public let iosMacoverFrames: Int
    public let errors: [String]
}

public struct EvalReportInput: Codable, Sendable {
    public struct PreprocessingSection: Codable, Sendable {
        public let mode: PreprocessingMode?
        public let floatLSBTol: Double?
        public let refPixels: [Double]
        public let candPixels: [Double]
        public let refFirstTokenLogits: [Double]
        public let candFirstTokenLogits: [Double]

        public init(
            mode: PreprocessingMode? = .uint8,
            floatLSBTol: Double? = nil,
            refPixels: [Double],
            candPixels: [Double],
            refFirstTokenLogits: [Double],
            candFirstTokenLogits: [Double]
        ) {
            self.mode = mode
            self.floatLSBTol = floatLSBTol
            self.refPixels = refPixels
            self.candPixels = candPixels
            self.refFirstTokenLogits = refFirstTokenLogits
            self.candFirstTokenLogits = candFirstTokenLogits
        }
    }

    public struct BF16ParitySection: Codable, Sendable {
        public let refLogitsPerFrame: [[Double]]
        public let candLogitsPerFrame: [[Double]]

        public init(refLogitsPerFrame: [[Double]], candLogitsPerFrame: [[Double]]) {
            self.refLogitsPerFrame = refLogitsPerFrame
            self.candLogitsPerFrame = candLogitsPerFrame
        }
    }

    public struct BF16DriftSection: Codable, Sendable {
        public let recomputeLogitsSteps: [[Double]]
        public let sashLogitsSteps: [[Double]]
        public let minSteps: Int?

        public init(recomputeLogitsSteps: [[Double]], sashLogitsSteps: [[Double]], minSteps: Int? = nil) {
            self.recomputeLogitsSteps = recomputeLogitsSteps
            self.sashLogitsSteps = sashLogitsSteps
            self.minSteps = minSteps
        }
    }

    public struct AWQSection: Codable, Sendable {
        public let refActions: [ActionTurn]
        public let candActions: [ActionTurn]

        public init(refActions: [ActionTurn], candActions: [ActionTurn]) {
            self.refActions = refActions
            self.candActions = candActions
        }
    }

    public struct ThermalSection: Codable, Sendable {
        public let baselineThroughput: Double
        public let sustainedThroughput: Double
        public let durationMinutes: Double?

        public init(baselineThroughput: Double, sustainedThroughput: Double, durationMinutes: Double? = 15.0) {
            self.baselineThroughput = baselineThroughput
            self.sustainedThroughput = sustainedThroughput
            self.durationMinutes = durationMinutes
        }
    }

    public struct SoakSection: Codable, Sendable {
        public let rssMBSamples: [Double]
        public let maxNetGrowthMB: Double?
        public let minSteps: Int?

        public init(rssMBSamples: [Double], maxNetGrowthMB: Double? = 64.0, minSteps: Int? = nil) {
            self.rssMBSamples = rssMBSamples
            self.maxNetGrowthMB = maxNetGrowthMB
            self.minSteps = minSteps
        }
    }

    public let preprocessing: PreprocessingSection?
    public let bf16Parity: BF16ParitySection?
    public let bf16Drift: BF16DriftSection?
    public let awqQuantization: AWQSection?
    public let thermal: ThermalSection?
    public let soakMemory: SoakSection?

    public init(
        preprocessing: PreprocessingSection? = nil,
        bf16Parity: BF16ParitySection? = nil,
        bf16Drift: BF16DriftSection? = nil,
        awqQuantization: AWQSection? = nil,
        thermal: ThermalSection? = nil,
        soakMemory: SoakSection? = nil
    ) {
        self.preprocessing = preprocessing
        self.bf16Parity = bf16Parity
        self.bf16Drift = bf16Drift
        self.awqQuantization = awqQuantization
        self.thermal = thermal
        self.soakMemory = soakMemory
    }
}

public struct EvalReportOutput: Codable, Sendable, Equatable {
    public let passed: Bool
    public let preprocessing: PreprocessingParityResult?
    public let bf16Parity: BF16ParityResult?
    public let bf16Drift: BF16DriftResult?
    public let awqQuantization: AWQQuantizationResult?
    public let thermal: ThermalDecayResult?
    public let soakMemory: SoakMemoryResult?
}

public enum LumineEval {
    public static func hasNonFinite(_ values: [Double]) -> Bool {
        values.contains { !$0.isFinite }
    }

    public static func hasNonFinite(_ matrix: [[Double]]) -> Bool {
        matrix.contains { hasNonFinite($0) }
    }

    /// Exact IEEE-754 binary32 1 ULP (1 LSB) at `value`.
    public static func float32ULP(_ value: Double) -> Double {
        guard value.isFinite else { return Double.nan }
        let f = Float(abs(value))
        if f == 0.0 {
            return Double(Float.leastNonzeroMagnitude)
        }
        return Double(f.ulp)
    }

    public static func logSoftmax(_ logits: [Double]) throws -> [Double] {
        guard !logits.isEmpty else {
            throw EvalMetricsError.invalidInput("logits must not be empty")
        }
        guard !hasNonFinite(logits) else {
            throw EvalMetricsError.nonFiniteValue("logits contain NaN or Inf")
        }
        guard let maxVal = logits.max() else {
            throw EvalMetricsError.invalidInput("logits must not be empty")
        }
        var sumExp = 0.0
        for v in logits {
            sumExp += exp(v - maxVal)
        }
        let lse = maxVal + log(sumExp)
        return logits.map { $0 - lse }
    }

    /// Computes KL(P_ref || Q_cand) in nats from raw logit vectors.
    public static func klDivergenceFromLogits(ref: [Double], cand: [Double]) throws -> Double {
        guard ref.count == cand.count else {
            throw EvalMetricsError.invalidInput("Logit length mismatch: ref=\(ref.count) vs cand=\(cand.count)")
        }
        guard !ref.isEmpty else {
            throw EvalMetricsError.invalidInput("Logit vectors must not be empty")
        }
        let logP = try logSoftmax(ref)
        let logQ = try logSoftmax(cand)
        var kl = 0.0
        for i in 0..<logP.count {
            let p = exp(logP[i])
            if p > 0.0 {
                kl += p * (logP[i] - logQ[i])
            }
        }
        if kl < 0.0 && kl > -1e-12 {
            return 0.0
        }
        return kl
    }

    public static func argmaxIndex(_ logits: [Double]) throws -> Int {
        guard !logits.isEmpty else {
            throw EvalMetricsError.invalidInput("logits must not be empty")
        }
        guard !hasNonFinite(logits) else {
            throw EvalMetricsError.nonFiniteValue("logits contain NaN or Inf")
        }
        var bestIdx = 0
        var bestVal = logits[0]
        for i in 1..<logits.count {
            if logits[i] > bestVal {
                bestVal = logits[i]
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// ML-ADR-0007 Gate 1: Swift CPU preprocessing vs Python AutoProcessor.
    public static func evaluatePreprocessingParity(
        refPixels: [Double],
        candPixels: [Double],
        refFirstTokenLogits: [Double],
        candFirstTokenLogits: [Double],
        mode: PreprocessingMode = .uint8,
        floatLSBTol: Double? = nil,
        firstTokenKLMax: Double = EvalThresholds.preprocessFirstTokenKLMax
    ) throws -> PreprocessingParityResult {
        guard refPixels.count == candPixels.count else {
            throw EvalMetricsError.invalidInput("Pixel array length mismatch: ref=\(refPixels.count) vs cand=\(candPixels.count)")
        }
        guard !refPixels.isEmpty else {
            throw EvalMetricsError.invalidInput("Pixel arrays must not be empty")
        }
        if hasNonFinite(refPixels) || hasNonFinite(candPixels)
            || hasNonFinite(refFirstTokenLogits) || hasNonFinite(candFirstTokenLogits)
        {
            return PreprocessingParityResult(
                gate: "preprocessing_parity",
                mode: mode,
                passed: false,
                hasNonFinite: true,
                maxAbs: Double.greatestFiniteMagnitude,
                maxLSBRatio: nil,
                pixelPassed: false,
                firstTokenKL: Double.greatestFiniteMagnitude,
                firstTokenKLThreshold: firstTokenKLMax,
                klPassed: false
            )
        }

        var maxAbs = 0.0
        var maxLSBRatio = 0.0
        var pixelPassed = true

        for i in 0..<refPixels.count {
            let diff = abs(refPixels[i] - candPixels[i])
            if diff > maxAbs {
                maxAbs = diff
            }
            switch mode {
            case .uint8:
                if diff != 0.0 {
                    pixelPassed = false
                }
            case .float:
                let tol = floatLSBTol ?? float32ULP(refPixels[i])
                if tol > 0.0 {
                    let ratio = diff / tol
                    if ratio > maxLSBRatio {
                        maxLSBRatio = ratio
                    }
                }
                if diff > tol {
                    pixelPassed = false
                }
            }
        }

        let kl = try klDivergenceFromLogits(ref: refFirstTokenLogits, cand: candFirstTokenLogits)
        let klPassed = kl < firstTokenKLMax
        return PreprocessingParityResult(
            gate: "preprocessing_parity",
            mode: mode,
            passed: pixelPassed && klPassed,
            hasNonFinite: false,
            maxAbs: maxAbs,
            maxLSBRatio: mode == .float ? maxLSBRatio : nil,
            pixelPassed: pixelPassed,
            firstTokenKL: kl,
            firstTokenKLThreshold: firstTokenKLMax,
            klPassed: klPassed
        )
    }

    /// ML-ADR-0007 Gate 2a: Swift BF16 vs PyTorch BF16 first-action Top-1 (>= 0.99) and mean KL (< 0.02).
    public static func evaluateBF16Parity(
        refLogitsPerFrame: [[Double]],
        candLogitsPerFrame: [[Double]],
        top1Min: Double = EvalThresholds.bf16Top1AgreementMin,
        meanKLMax: Double = EvalThresholds.bf16MeanKLMax
    ) throws -> BF16ParityResult {
        guard refLogitsPerFrame.count == candLogitsPerFrame.count else {
            throw EvalMetricsError.invalidInput("Frame count mismatch between ref and cand logits")
        }
        guard !refLogitsPerFrame.isEmpty else {
            throw EvalMetricsError.invalidInput("Frame logits list must not be empty")
        }

        if hasNonFinite(refLogitsPerFrame) || hasNonFinite(candLogitsPerFrame) {
            return BF16ParityResult(
                gate: "bf16_parity",
                passed: false,
                hasNonFinite: true,
                numFrames: refLogitsPerFrame.count,
                top1Agreement: 0.0,
                top1Threshold: top1Min,
                top1Passed: false,
                meanKL: Double.greatestFiniteMagnitude,
                maxKL: Double.greatestFiniteMagnitude,
                meanKLThreshold: meanKLMax,
                klPassed: false
            )
        }

        var matches = 0
        var sumKL = 0.0
        var maxKL = 0.0
        for i in 0..<refLogitsPerFrame.count {
            let refIdx = try argmaxIndex(refLogitsPerFrame[i])
            let candIdx = try argmaxIndex(candLogitsPerFrame[i])
            if refIdx == candIdx {
                matches += 1
            }
            let kl = try klDivergenceFromLogits(ref: refLogitsPerFrame[i], cand: candLogitsPerFrame[i])
            sumKL += kl
            if kl > maxKL {
                maxKL = kl
            }
        }

        let n = Double(refLogitsPerFrame.count)
        let top1 = Double(matches) / n
        let meanKL = sumKL / n
        let top1Passed = top1 >= top1Min
        let klPassed = meanKL < meanKLMax

        return BF16ParityResult(
            gate: "bf16_parity",
            passed: top1Passed && klPassed,
            hasNonFinite: false,
            numFrames: refLogitsPerFrame.count,
            top1Agreement: top1,
            top1Threshold: top1Min,
            top1Passed: top1Passed,
            meanKL: meanKL,
            maxKL: maxKL,
            meanKLThreshold: meanKLMax,
            klPassed: klPassed
        )
    }

    /// ML-ADR-0007 Gate 2b: 150-step SASH drift (3 compressions + 30 evictions + FP32 spinBack).
    /// Zero NaN/Inf across all steps and KL vs full recompute < 0.03.
    public static func evaluateBF16Drift(
        recomputeLogitsSteps: [[Double]],
        sashLogitsSteps: [[Double]],
        driftKLMax: Double = EvalThresholds.bf16DriftKLMax,
        minSteps: Int = 1
    ) throws -> BF16DriftResult {
        guard recomputeLogitsSteps.count == sashLogitsSteps.count else {
            throw EvalMetricsError.invalidInput("Step count mismatch between full recompute and SASH logits")
        }
        guard !recomputeLogitsSteps.isEmpty else {
            throw EvalMetricsError.invalidInput("Step logits list must not be empty")
        }

        let numSteps = recomputeLogitsSteps.count
        let stepsPassed = numSteps >= minSteps

        if hasNonFinite(recomputeLogitsSteps) || hasNonFinite(sashLogitsSteps) {
            return BF16DriftResult(
                gate: "bf16_drift",
                passed: false,
                hasNonFinite: true,
                numSteps: numSteps,
                minSteps: minSteps,
                stepsPassed: stepsPassed,
                finalKL: Double.greatestFiniteMagnitude,
                meanKL: Double.greatestFiniteMagnitude,
                maxKL: Double.greatestFiniteMagnitude,
                driftKLThreshold: driftKLMax,
                klPassed: false
            )
        }

        var sumKL = 0.0
        var maxKL = 0.0
        var finalKL = 0.0
        for i in 0..<numSteps {
            let kl = try klDivergenceFromLogits(ref: recomputeLogitsSteps[i], cand: sashLogitsSteps[i])
            sumKL += kl
            if kl > maxKL { maxKL = kl }
            if i == numSteps - 1 { finalKL = kl }
        }

        let meanKL = sumKL / Double(numSteps)
        let klPassed = maxKL < driftKLMax

        return BF16DriftResult(
            gate: "bf16_drift",
            passed: stepsPassed && klPassed,
            hasNonFinite: false,
            numSteps: numSteps,
            minSteps: minSteps,
            stepsPassed: stepsPassed,
            finalKL: finalKL,
            meanKL: meanKL,
            maxKL: maxKL,
            driftKLThreshold: driftKLMax,
            klPassed: klPassed
        )
    }

    public static func validateRawActionEnvelope(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let startMarker = "<|action_start|>"
        let endMarker = "<|action_end|>"
        guard trimmed.hasPrefix(startMarker), trimmed.hasSuffix(endMarker) else {
            return false
        }
        let bodyStart = trimmed.index(trimmed.startIndex, offsetBy: startMarker.count)
        let bodyEnd = trimmed.index(trimmed.endIndex, offsetBy: -endMarker.count)
        guard bodyStart < bodyEnd else {
            return false
        }
        let body = String(trimmed[bodyStart..<bodyEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty || body.contains(startMarker) || body.contains(endMarker) {
            return false
        }
        return true
    }

    public static func validateActionGrammar(_ action: ActionTurn) -> Bool {
        if let raw = action.raw, !validateRawActionEnvelope(raw) {
            return false
        }
        guard action.dx.isFinite, action.dy.isFinite, action.wheel.isFinite else {
            return false
        }
        guard action.keys.count == EvalThresholds.slicesPerTurn else {
            return false
        }
        for slice in action.keys {
            for token in slice {
                guard !token.isEmpty else { return false }
                let validChars = token.unicodeScalars.allSatisfy { scalar in
                    (scalar.value >= 48 && scalar.value <= 57) // 0-9
                        || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                        || (scalar.value >= 97 && scalar.value <= 122) // a-z
                        || scalar == "_" || scalar == "+" || scalar == "-"
                }
                if !validChars {
                    return false
                }
            }
        }
        return true
    }

    /// Computes Jaccard similarity for one 33.3 ms key slice; empty-empty returns 1.0.
    public static func keySliceJaccard(refKeys: [String], candKeys: [String]) -> Double {
        let refSet = Set(refKeys.map { $0.uppercased() })
        let candSet = Set(candKeys.map { $0.uppercased() })
        if refSet.isEmpty && candSet.isEmpty {
            return 1.0
        }
        let unionCount = refSet.union(candSet).count
        if unionCount == 0 {
            return 1.0
        }
        return Double(refSet.intersection(candSet).count) / Double(unionCount)
    }

    /// Cosine similarity of 2D mouse delta vectors; (0,0) vs (0,0) returns 1.0.
    public static func mouseDirectionCosine(
        refDx: Double,
        refDy: Double,
        candDx: Double,
        candDy: Double,
        zeroEps: Double = 1e-9
    ) -> Double {
        let rNorm = hypot(refDx, refDy)
        let cNorm = hypot(candDx, candDy)
        if rNorm <= zeroEps && cNorm <= zeroEps {
            return 1.0
        }
        if rNorm <= zeroEps || cNorm <= zeroEps {
            return 0.0
        }
        let cosVal = (refDx * candDx + refDy * candDy) / (rNorm * cNorm)
        return max(-1.0, min(1.0, cosVal))
    }

    /// ML-ADR-0007 Gate 3: AWQ mixed_4_6 vs BF16 quantization parity.
    public static func evaluateAWQQuantizationParity(
        refActions: [ActionTurn],
        candActions: [ActionTurn],
        grammarValidMin: Double = EvalThresholds.awqGrammarValidMin,
        keyJaccardMin: Double = EvalThresholds.awqKeyJaccardMin,
        mouseMAEMaxPx: Double = EvalThresholds.awqMouseMAEMaxPx,
        mouseCosineMin: Double = EvalThresholds.awqMouseCosineMin
    ) throws -> AWQQuantizationResult {
        guard refActions.count == candActions.count else {
            throw EvalMetricsError.invalidInput("Action count mismatch between ref and cand")
        }
        guard !refActions.isEmpty else {
            throw EvalMetricsError.invalidInput("Action sequences must not be empty")
        }

        let nTurns = refActions.count
        var validCount = 0
        var jaccardSum = 0.0
        var totalSlices = 0
        var absDxSum = 0.0
        var absDySum = 0.0
        var cosineSum = 0.0
        var hasInvalidNumeric = false

        for i in 0..<nTurns {
            let refAct = refActions[i]
            let candAct = candActions[i]
            guard validateActionGrammar(refAct) else {
                throw EvalMetricsError.invalidInput("Reference action at index \(i) failed grammar validation")
            }

            let isValid = validateActionGrammar(candAct)
            if isValid {
                validCount += 1
                for s in 0..<EvalThresholds.slicesPerTurn {
                    jaccardSum += keySliceJaccard(refKeys: refAct.keys[s], candKeys: candAct.keys[s])
                    totalSlices += 1
                }
                absDxSum += abs(candAct.dx - refAct.dx)
                absDySum += abs(candAct.dy - refAct.dy)
                cosineSum += mouseDirectionCosine(
                    refDx: refAct.dx,
                    refDy: refAct.dy,
                    candDx: candAct.dx,
                    candDy: candAct.dy
                )
            } else {
                totalSlices += EvalThresholds.slicesPerTurn
                hasInvalidNumeric = true
            }
        }

        let grammarValidRate = Double(validCount) / Double(nTurns)
        let meanKeyJaccard = jaccardSum / Double(max(1, totalSlices))
        let maeDx = hasInvalidNumeric ? Double.greatestFiniteMagnitude : (absDxSum / Double(nTurns))
        let maeDy = hasInvalidNumeric ? Double.greatestFiniteMagnitude : (absDySum / Double(nTurns))
        let maeXY = hasInvalidNumeric ? Double.greatestFiniteMagnitude : (0.5 * (maeDx + maeDy))
        let meanCosine = cosineSum / Double(nTurns)

        let grammarPassed = grammarValidRate >= grammarValidMin
        let jaccardPassed = meanKeyJaccard >= keyJaccardMin
        let maePassed = !hasInvalidNumeric
            && maeDx <= mouseMAEMaxPx
            && maeDy <= mouseMAEMaxPx
            && maeXY <= mouseMAEMaxPx
        let cosinePassed = meanCosine >= mouseCosineMin

        return AWQQuantizationResult(
            gate: "awq_quantization_parity",
            passed: grammarPassed && jaccardPassed && maePassed && cosinePassed,
            numTurns: nTurns,
            grammarValidRate: grammarValidRate,
            grammarThreshold: grammarValidMin,
            grammarPassed: grammarPassed,
            keyJaccard: meanKeyJaccard,
            keyJaccardThreshold: keyJaccardMin,
            keyJaccardPassed: jaccardPassed,
            mouseMAEDx: maeDx,
            mouseMAEDy: maeDy,
            mouseMAEXY: maeXY,
            mouseMAEThreshold: mouseMAEMaxPx,
            mouseMAEPassed: maePassed,
            mouseDirectionCosine: meanCosine,
            mouseCosineThreshold: mouseCosineMin,
            mouseCosinePassed: cosinePassed
        )
    }

    /// ML-ADR-0007 Gate 4a: Thermal throughput decay <= 20% over 15 min co-running a game.
    public static func evaluateThermalDecay(
        baselineThroughput: Double,
        sustainedThroughput: Double,
        maxDecay: Double = EvalThresholds.thermalDecayMax,
        durationMinutes: Double = 15.0
    ) throws -> ThermalDecayResult {
        guard baselineThroughput.isFinite, baselineThroughput > 0.0 else {
            throw EvalMetricsError.invalidInput("baselineThroughput must be a finite positive number")
        }
        guard sustainedThroughput.isFinite, sustainedThroughput >= 0.0 else {
            throw EvalMetricsError.invalidInput("sustainedThroughput must be a finite non-negative number")
        }
        let decay = (baselineThroughput - sustainedThroughput) / baselineThroughput
        return ThermalDecayResult(
            gate: "thermal_throughput_decay",
            passed: decay <= maxDecay,
            baselineThroughput: baselineThroughput,
            sustainedThroughput: sustainedThroughput,
            throughputDecay: decay,
            throughputDecayThreshold: maxDecay,
            durationMinutes: durationMinutes
        )
    }

    /// ML-ADR-0007 Gate 4b: 1000-step soak zero memory leak check.
    public static func evaluateSoakMemory(
        rssMBSamples: [Double],
        maxNetGrowthMB: Double = 64.0,
        minSteps: Int = 1
    ) throws -> SoakMemoryResult {
        guard !rssMBSamples.isEmpty else {
            throw EvalMetricsError.invalidInput("rssMBSamples must not be empty")
        }
        let n = rssMBSamples.count
        if hasNonFinite(rssMBSamples) {
            return SoakMemoryResult(
                gate: "soak_memory",
                passed: false,
                hasNonFinite: true,
                numSteps: n,
                minSteps: minSteps,
                baselineRSSMB: 0.0,
                tailRSSMB: Double.greatestFiniteMagnitude,
                netGrowthMB: Double.greatestFiniteMagnitude,
                maxNetGrowthMB: maxNetGrowthMB
            )
        }

        let window = max(1, n / 10)
        let startIdx = n >= 20 ? window : 0
        let baselineSlice = rssMBSamples[startIdx..<(startIdx + window)]
        let tailSlice = rssMBSamples[(n - window)..<n]
        let baselineMB = baselineSlice.reduce(0.0, +) / Double(baselineSlice.count)
        let tailMB = tailSlice.reduce(0.0, +) / Double(tailSlice.count)
        let netGrowthMB = tailMB - baselineMB

        return SoakMemoryResult(
            gate: "soak_memory",
            passed: n >= minSteps && netGrowthMB <= maxNetGrowthMB,
            hasNonFinite: false,
            numSteps: n,
            minSteps: minSteps,
            baselineRSSMB: baselineMB,
            tailRSSMB: tailMB,
            netGrowthMB: netGrowthMB,
            maxNetGrowthMB: maxNetGrowthMB
        )
    }

    /// Validates an eval dataset manifest against ML-ADR-0007 200-frame invariants.
    public static func validateDatasetManifest(_ manifest: EvalDatasetManifest) -> DatasetValidationResult {
        var errors: [String] = []
        if manifest.schemaVersion != "1.0" {
            errors.append("schemaVersion must be '1.0'")
        }
        if manifest.obsFps != 5 {
            errors.append("obsFps must be 5")
        }
        if manifest.actionFps != 30 {
            errors.append("actionFps must be 30")
        }
        if manifest.slicesPerTurn != 6 {
            errors.append("slicesPerTurn must be 6")
        }
        if manifest.sequences.isEmpty {
            errors.append("sequences must be non-empty")
        }

        var pcFrames = 0
        var iosFrames = 0
        var catCounts: [String: Int] = Dictionary(uniqueKeysWithValues: EvalThresholds.datasetCategories.map { ($0, 0) })

        for seq in manifest.sequences {
            switch seq.source {
            case "pc_reference":
                pcFrames += seq.frames.count
            case "ios_macover":
                iosFrames += seq.frames.count
            default:
                errors.append("Unknown sequence source '\(seq.source)'")
            }

            if seq.systemPromptSha256.count != 64 || !seq.systemPromptSha256.allSatisfy({ $0.isHexDigit }) {
                errors.append("Sequence '\(seq.sequenceId)' has invalid systemPromptSha256")
            }

            for frame in seq.frames {
                if let current = catCounts[frame.category] {
                    catCounts[frame.category] = current + 1
                } else {
                    errors.append("Unknown frame category '\(frame.category)'")
                }
                if frame.imageSha256.count != 64 || !frame.imageSha256.allSatisfy({ $0.isHexDigit }) {
                    errors.append("Frame \(frame.frameIndex) in '\(seq.sequenceId)' has invalid imageSha256")
                }
            }
        }

        let totalFrames = pcFrames + iosFrames
        if totalFrames != EvalThresholds.datasetTotalFrames {
            errors.append("Expected \(EvalThresholds.datasetTotalFrames) total frames, got \(totalFrames)")
        }
        if pcFrames != EvalThresholds.datasetPCFrames {
            errors.append("Expected \(EvalThresholds.datasetPCFrames) PC frames, got \(pcFrames)")
        }
        if iosFrames != EvalThresholds.datasetIOSFrames {
            errors.append("Expected \(EvalThresholds.datasetIOSFrames) iOS MacOver frames, got \(iosFrames)")
        }
        for cat in EvalThresholds.datasetCategories where (catCounts[cat] ?? 0) < 1 {
            errors.append("Category '\(cat)' has 0 frames (all 5 categories must be covered)")
        }

        if manifest.summary.totalFrames != totalFrames {
            errors.append("summary.totalFrames (\(manifest.summary.totalFrames)) != actual (\(totalFrames))")
        }
        if manifest.summary.pcFrames != pcFrames {
            errors.append("summary.pcFrames (\(manifest.summary.pcFrames)) != actual (\(pcFrames))")
        }
        if manifest.summary.iosMacoverFrames != iosFrames {
            errors.append("summary.iosMacoverFrames (\(manifest.summary.iosMacoverFrames)) != actual (\(iosFrames))")
        }

        return DatasetValidationResult(
            valid: errors.isEmpty,
            totalFrames: totalFrames,
            pcFrames: pcFrames,
            iosMacoverFrames: iosFrames,
            errors: errors
        )
    }

    public static func evaluateAllGates(_ report: EvalReportInput) throws -> EvalReportOutput {
        var anyGate = false
        var allPassed = true

        var prepRes: PreprocessingParityResult?
        if let sec = report.preprocessing {
            anyGate = true
            let r = try evaluatePreprocessingParity(
                refPixels: sec.refPixels,
                candPixels: sec.candPixels,
                refFirstTokenLogits: sec.refFirstTokenLogits,
                candFirstTokenLogits: sec.candFirstTokenLogits,
                mode: sec.mode ?? .uint8,
                floatLSBTol: sec.floatLSBTol
            )
            prepRes = r
            allPassed = allPassed && r.passed
        }

        var bf16Res: BF16ParityResult?
        if let sec = report.bf16Parity {
            anyGate = true
            let r = try evaluateBF16Parity(
                refLogitsPerFrame: sec.refLogitsPerFrame,
                candLogitsPerFrame: sec.candLogitsPerFrame
            )
            bf16Res = r
            allPassed = allPassed && r.passed
        }

        var driftRes: BF16DriftResult?
        if let sec = report.bf16Drift {
            anyGate = true
            let r = try evaluateBF16Drift(
                recomputeLogitsSteps: sec.recomputeLogitsSteps,
                sashLogitsSteps: sec.sashLogitsSteps,
                minSteps: sec.minSteps ?? EvalThresholds.bf16DriftRequiredSteps
            )
            driftRes = r
            allPassed = allPassed && r.passed
        }

        var awqRes: AWQQuantizationResult?
        if let sec = report.awqQuantization {
            anyGate = true
            let r = try evaluateAWQQuantizationParity(
                refActions: sec.refActions,
                candActions: sec.candActions
            )
            awqRes = r
            allPassed = allPassed && r.passed
        }

        var thermalRes: ThermalDecayResult?
        if let sec = report.thermal {
            anyGate = true
            let r = try evaluateThermalDecay(
                baselineThroughput: sec.baselineThroughput,
                sustainedThroughput: sec.sustainedThroughput,
                durationMinutes: sec.durationMinutes ?? 15.0
            )
            thermalRes = r
            allPassed = allPassed && r.passed
        }

        var soakRes: SoakMemoryResult?
        if let sec = report.soakMemory {
            anyGate = true
            let r = try evaluateSoakMemory(
                rssMBSamples: sec.rssMBSamples,
                maxNetGrowthMB: sec.maxNetGrowthMB ?? 64.0,
                minSteps: sec.minSteps ?? EvalThresholds.soakRequiredSteps
            )
            soakRes = r
            allPassed = allPassed && r.passed
        }

        guard anyGate else {
            throw EvalMetricsError.invalidInput("Report contains no recognized ML-ADR-0007 gate sections")
        }

        return EvalReportOutput(
            passed: allPassed,
            preprocessing: prepRes,
            bf16Parity: bf16Res,
            bf16Drift: driftRes,
            awqQuantization: awqRes,
            thermal: thermalRes,
            soakMemory: soakRes
        )
    }
}
