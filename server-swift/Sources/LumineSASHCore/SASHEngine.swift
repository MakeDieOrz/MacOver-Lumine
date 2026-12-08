// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM

/// Complete Apple Silicon MLX inference engine enforcing all SASH & Wire v1 invariants
/// (`ML-ADR-0002`, `ML-ADR-0005`, `ML-ADR-0008`, `ML-ADR-0009`).
public final class SASHEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public let reasoning: Bool
        public let actionWindowFrames: Int
        public let reasoningHistoryRounds: Int
        public let forceThinkingSteps: Int
        public let maxLen: Int
        public let idleResetSecs: Int
        public let prefillChunkSize: Int
        public let reasoningTopP: Float
        public let actionTopP: Float
        public let maxImagePixelsOverride: Int?

        public init(
            reasoning: Bool = false,
            actionWindowFrames: Int = 40,
            reasoningHistoryRounds: Int = 15,
            forceThinkingSteps: Int = -1,
            maxLen: Int = 32_768,
            idleResetSecs: Int = 3600,
            prefillChunkSize: Int = 256,
            reasoningTopP: Float = TwoStageSampler.defaultReasoningTopP,
            actionTopP: Float = TwoStageSampler.defaultActionTopP,
            maxImagePixelsOverride: Int? = nil
        ) {
            self.reasoning = reasoning
            self.actionWindowFrames = max(1, actionWindowFrames)
            self.reasoningHistoryRounds = max(0, reasoningHistoryRounds)
            self.forceThinkingSteps = forceThinkingSteps
            self.maxLen = max(256, maxLen)
            self.idleResetSecs = max(0, idleResetSecs)
            self.prefillChunkSize = max(16, prefillChunkSize)
            self.reasoningTopP = reasoningTopP
            self.actionTopP = actionTopP
            self.maxImagePixelsOverride = maxImagePixelsOverride
        }
    }

    public struct TurnOutput: Sendable {
        public let replyText: String
        public let generatedTokens: [Int32]
        public let stopTokenID: Int32?
        public let resetTrigger: String?
        public let evictedTurns: Int
        public let decoderPolicy: [String: AnySendable]?
        public let reasoningContext: [String: AnySendable]?
        public let timing: TurnTiming
    }

    public struct TurnTiming: Sendable {
        public let preprocessMs: Double
        public let prefillMs: Double
        public let decodeMs: Double
        public let totalMs: Double
        public let promptTokenCount: Int
        public let completionTokenCount: Int
        public let kvOffset: Int
    }

    public struct HealthSnapshot: Sendable {
        public let reasoning: Bool
        public let forceThinkingSteps: Int
        public let actionWindowFrames: Int
        public let maxLen: Int
        public let reasoningHistoryRounds: Int
        public let cachedTurns: Int
        public let actionFrames: Int
        public let reqPos: Int
        public let totalTurns: Int
        public let stepsSinceThinking: Int
        public let modelID: String
        public let quant: String
        public let hasMetalGPU: Bool
    }

    public enum EngineError: Error, LocalizedError, Sendable {
        case sashValidationFailed(String)
        case actionOnlyViolation(String)
        case invalidParameters(String)

        public var errorDescription: String? {
            switch self {
            case .sashValidationFailed(let msg): return msg
            case .actionOnlyViolation(let msg): return msg
            case .invalidParameters(let msg): return msg
            }
        }
    }

    private struct TurnSpan {
        var kvCount: Int
        var ropeCount: Int
    }

    private struct ReasoningRoundRecord {
        let userPlaceholderText: String
        let imageRef: String
        let assistantReply: String
    }

    private static let ropeDeltasKey = LMOutput.Key<MLXArray>("qwen35.ropeDeltas")
    private static let precomputedPositionIdsKey = LMOutput.Key<MLXArray>("qwen35.precomputedPositionIds")

    public let modelDirectory: VerifiedModelDirectory
    public let config: Configuration
    public let modelConfig: Qwen35Configuration
    public let preprocConfig: CatmullRomPreprocessor.PreprocessorConfig
    public let tokenizer: QwenByteLevelBPE
    public let tokenIDs: ResolvedTokenIDs
    public let dfa: CompiledActionDFA

    private let qwen35: Qwen35
    private let headProjection: SparseActionLMHead
    private let fullAttnLayerIndices: [Int]
    private let mambaLayerIndices: [Int]

    private let lock = NSLock()
    private var kvCaches: [any KVCache] = []
    private var lmState: LMOutput.State?
    private var activeSystemPrompt: String?
    private var systemPrefixKV: Int = 0
    private var systemPrefixRope: Int = 0
    private var currentRopePos: Int = 0
    private var turnSpans: [TurnSpan] = []
    private var pendingTailToken: Int32?
    private var pendingClosedByReply: Bool = false
    private var assistantHistory: [String] = []
    private var reasoningRounds: [ReasoningRoundRecord] = []
    private var continuousActionFrames: Int = 0
    private var mambaReasoningCheckpoint: [Int: MaterializedMambaCheckpoint] = [:]
    private var totalTurns: Int = 0
    private var episodeTurns: Int = 0
    private var stepsSinceThinking: Int = 0
    private var lastRequestDate: Date?

    public init(
        verifiedDir: VerifiedModelDirectory,
        config: Configuration = Configuration()
    ) throws {
        self.modelDirectory = verifiedDir
        self.config = config

        if HardwareAndSecurityGuards.hasMetalGPUDevice() {
            Memory.cacheLimit = HardwareAndSecurityGuards.gpuCacheLimitBytes
        }

        let cfgData = try Data(contentsOf: verifiedDir.configURL)
        let decodedCfg = try JSONDecoder().decode(Qwen35Configuration.self, from: cfgData)
        self.modelConfig = decodedCfg

        let baseConfig = try? JSONDecoder().decode(BaseConfiguration.self, from: cfgData)
        let isTinyTestVocab =
            ((try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any])?["lumine_tiny_test_vocab"] as? Bool)
            ?? false

        self.preprocConfig = try CatmullRomPreprocessor.PreprocessorConfig.load(from: verifiedDir.preprocessorURL)
        self.tokenizer = try QwenByteLevelBPE.load(
            from: verifiedDir.tokenizerURL,
            configVocabSize: decodedCfg.vocabSize
        )
        self.tokenIDs = try ResolvedTokenIDs(
            tokenizer: self.tokenizer,
            requireCanonicalLumine2IDs: !isTinyTestVocab
        )
        self.dfa = try CompiledActionDFA.load(from: verifiedDir.actionDFAURL)

        let model = Qwen35(decodedCfg)
        try loadWeights(
            modelDirectory: verifiedDir.rootURL,
            model: model,
            perLayerQuantization: baseConfig?.perLayerQuantization,
            weightFileSelection: .automatic,
            componentLoading: .immediate
        )
        try model.prepare()
        model.train(false)

        self.qwen35 = model
        self.headProjection = try SparseActionLMHead(
            qwen35: model,
            actionUnionIDs: dfa.actionUnionIDs
        )

        var faIndices: [Int] = []
        var mIndices: [Int] = []
        let layerTypes = decodedCfg.textConfiguration.layerTypes
        for i in 0..<decodedCfg.textConfiguration.hiddenLayers {
            let isLinear: Bool
            if let layerTypes, i < layerTypes.count {
                isLinear = (layerTypes[i] == "linear_attention")
            } else {
                isLinear = ((i + 1) % max(1, decodedCfg.textConfiguration.fullAttentionInterval)) != 0
            }
            if isLinear {
                mIndices.append(i)
            } else {
                faIndices.append(i)
            }
        }
        self.fullAttnLayerIndices = faIndices
        self.mambaLayerIndices = mIndices
        self.kvCaches = allocateFreshCaches(modelConfig: decodedCfg, linearFlags: layerTypes)
    }

    // MARK: - Public API

    public func healthSnapshot() -> HealthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return HealthSnapshot(
            reasoning: config.reasoning,
            forceThinkingSteps: config.forceThinkingSteps,
            actionWindowFrames: config.actionWindowFrames,
            maxLen: config.maxLen,
            reasoningHistoryRounds: config.reasoningHistoryRounds,
            cachedTurns: turnSpans.count,
            actionFrames: continuousActionFrames,
            reqPos: currentKVOffset(),
            totalTurns: totalTurns,
            stepsSinceThinking: stepsSinceThinking,
            modelID: modelDirectory.modelSlug,
            quant: modelDirectory.quantLabel ?? "bf16",
            hasMetalGPU: HardwareAndSecurityGuards.hasMetalGPUDevice()
        )
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        performResetLocked()
    }

    /// Executes one full SASH `[system, user_image_only]` inference turn.
    public func runChatCompletion(
        systemPrompt: String,
        imageDataURL: String,
        maxTokens: Int? = nil,
        temperature: Float = 0.0,
        topP: Float? = nil,
        actionOnly: Bool = false,
        includeReasoningContext: Bool = false
    ) throws -> TurnOutput {
        lock.lock()
        defer { lock.unlock() }

        let tStart = DispatchTime.now().uptimeNanoseconds

        if let maxTokens, maxTokens < 1 {
            throw EngineError.invalidParameters("max_tokens must be >= 1")
        }

        // Enforce action_only history cleanliness before mutating caches.
        if actionOnly {
            for reply in assistantHistory {
                if !reply.hasPrefix(SpecialTokens.actionStart) ||
                    SpecialTokens.actionOnlyForbiddenMarkers.contains(where: { reply.contains($0) }) {
                    throw EngineError.actionOnlyViolation(
                        "Reset is required before action-only decoding: assistant history is not action-only"
                    )
                }
            }
        }

        var resetTrigger: String?
        let now = Date()
        if config.idleResetSecs > 0,
           let last = lastRequestDate,
           now.timeIntervalSince(last) >= Double(config.idleResetSecs) {
            performResetLocked()
            resetTrigger = "idle_timeout"
        } else if let prevSystem = activeSystemPrompt, prevSystem != systemPrompt {
            performResetLocked()
            resetTrigger = "system_prompt_changed"
        }

        // 1. CPU anti-aliased Catmull-Rom uint8 preprocessing.
        let decodedImg = try CatmullRomPreprocessor.decodeDataURLToRGB(imageDataURL)
        let frame = try CatmullRomPreprocessor.prepareFrame(
            image: decodedImg,
            config: preprocConfig,
            maxPixelsOverride: config.maxImagePixelsOverride
        )
        let tAfterPreproc = DispatchTime.now().uptimeNanoseconds

        // 2. Initialize byte-immutable system prefix on cold cache.
        if activeSystemPrompt == nil {
            try prefillSystemPrefixLocked(systemPrompt: systemPrompt)
        }

        // 3. Slide action window BEFORE carrying pending tail so evicting the sole previous turn never leaves orphan close tokens.
        var evictedCount = 0
        while turnSpans.count >= config.actionWindowFrames {
            if try evictOldestTurnLocked() {
                evictedCount += 1
            } else {
                break
            }
        }
        if turnSpans.isEmpty {
            pendingTailToken = nil
            pendingClosedByReply = false
        }

        // 4. Flush unbacked previous turn tail + `<|im_end|>\n` into delta user prefill.
        var deltaPrefixTokens: [Int32] = []
        if let tail = pendingTailToken, !turnSpans.isEmpty {
            deltaPrefixTokens.append(tail)
            if !pendingClosedByReply {
                deltaPrefixTokens.append(tokenIDs.imEnd)
                deltaPrefixTokens.append(tokenIDs.newline)
            }
            turnSpans[turnSpans.count - 1].kvCount += deltaPrefixTokens.count
            turnSpans[turnSpans.count - 1].ropeCount += deltaPrefixTokens.count
            pendingTailToken = nil
            pendingClosedByReply = false
        }

        let userHeader = [tokenIDs.imStart] + tokenizer.encode("user\n", allowSpecialTokens: false) + [tokenIDs.visionStart]
        let userPads = Array(repeating: tokenIDs.imagePad, count: frame.imageTokenCount)
        let userFooter = [tokenIDs.visionEnd, tokenIDs.imEnd, tokenIDs.newline, tokenIDs.imStart]
            + tokenizer.encode("assistant\n", allowSpecialTokens: false)
        let fullTurnPrompt = deltaPrefixTokens + userHeader + userPads + userFooter

        // Evict additional oldest turns if remaining room would overflow maxLen.
        while !turnSpans.isEmpty && (currentKVOffset() + fullTurnPrompt.count + (maxTokens ?? 128) > config.maxLen) {
            if try evictOldestTurnLocked() {
                evictedCount += 1
            } else {
                break
            }
        }

        let preTurnKV = currentKVOffset()
        let preTurnRope = currentRopePos

        // 5. Chunked prefill via Qwen35.prepare(chunk=256).
        let inputArray = MLXArray(fullTurnPrompt).expandedDimensions(axis: 0)
        let processedImage = LMInput.ProcessedImage(pixels: frame.patches, frames: [frame.gridTHW])
        let lmInput = LMInput(text: .init(tokens: inputArray), image: processedImage)
        let prefillParams = PrefillParameters(stepSize: config.prefillChunkSize, chunking: .remainder)
        let prepareResult = try qwen35.prepare(
            lmInput,
            cache: kvCaches,
            state: lmState,
            prefill: prefillParams
        )

        let firstLogits: MLXArray
        switch prepareResult {
        case .logits(let output):
            lmState = output.state
            firstLogits = output.logits
        case .tokens(let remaining):
            let out = qwen35(remaining, cache: kvCaches, state: lmState)
            lmState = out.state
            firstLogits = out.logits
        }
        MLX.eval(firstLogits)

        let postPrefillKV = currentKVOffset()
        let postPrefillDelta = readRopeDelta(from: lmState)
        currentRopePos = postPrefillKV + postPrefillDelta

        let tAfterPrefill = DispatchTime.now().uptimeNanoseconds

        // 6. Autoregressive decode loop using compiled segments + ActionDFA + sparse action head.
        let decodeLimit = min(maxTokens ?? 96, max(1, config.maxLen - postPrefillKV))
        var generatedTokens: [Int32] = []
        generatedTokens.reserveCapacity(min(decodeLimit, 48))

        var dfaState = dfa.initialState
        let samplerParams = TwoStageSampler.Parameters(
            temperature: temperature,
            requestTopP: topP,
            reasoningTopP: config.reasoningTopP,
            actionTopP: config.actionTopP
        )

        var stepLogits = firstLogits[0, -1, 0...]
        var nextIsSparseLogits = false
        var stopTokenID: Int32?

        for stepIdx in 0..<decodeLimit {
            let tokenID: Int32
            let isReasoningStep = dfa.isReasoningState(dfaState)

            if nextIsSparseLogits {
                let validMask = dfa.validActionUnionMask(forState: dfaState, actionOnly: actionOnly)
                tokenID = TwoStageSampler.sampleSparseAction(
                    sparseLogits: stepLogits,
                    actionUnionIDs: dfa.actionUnionIDs,
                    validMask: validMask,
                    params: samplerParams
                )
            } else {
                var fullMask = dfa.validFullVocabMask(
                    forState: dfaState,
                    actionOnly: actionOnly,
                    extraForbiddenIDs: actionOnly ? tokenIDs.actionOnlyForbiddenIDs : []
                )
                // In instant mode (reasoning == false), mask thoughtStart so decoding always enters `<|action_start|>...<|action_end|>`.
                if !config.reasoning {
                    if let ts = dfa.markerIDs[SpecialTokens.thoughtStart], Int(ts) < fullMask.count {
                        fullMask[Int(ts)] = false
                    }
                }
                tokenID = TwoStageSampler.sampleFullVocab(
                    logits: stepLogits,
                    validMask: fullMask,
                    forbiddenIDs: actionOnly ? tokenIDs.actionOnlyForbiddenIDs : [],
                    isReasoning: isReasoningStep,
                    params: samplerParams
                )
            }

            generatedTokens.append(tokenID)
            let nextDFA = dfa.nextState(from: dfaState, tokenID: tokenID)
            if nextDFA != CompiledActionDFA.invalidState {
                dfaState = nextDFA
            }

            if tokenIDs.stopIDs.contains(tokenID) {
                stopTokenID = tokenID
                pendingTailToken = tokenID
                pendingClosedByReply = (tokenID == tokenIDs.imEnd)
                break
            }

            if stepIdx + 1 == decodeLimit {
                pendingTailToken = tokenID
                pendingClosedByReply = false
                break
            }

            // Advance one token through Qwen35Language.Model (`CompiledDecodeSegment` fast path).
            let stepPosIDs = decodePositionIds(
                kvOffset: currentKVOffset(),
                ropeDelta: readRopeDelta(from: lmState)
            )
            let optionalCaches: [KVCache?] = kvCaches.map { Optional($0) }
            let tokenArr = MLXArray([tokenID], [1, 1])
            let hidden = headProjection.lmModel(
                tokenArr,
                cache: optionalCaches,
                positionIds: stepPosIDs,
                applyFinalNorm: true
            )
            let lastHidden = hidden[0, -1, 0...]
            if dfa.isActionState(dfaState) {
                let projected = headProjection.sparseActionLogits(lastHidden)
                stepLogits = projected.logits
                nextIsSparseLogits = projected.isSparse
            } else {
                stepLogits = headProjection.fullLogits(lastHidden)
                nextIsSparseLogits = false
            }
            MLX.eval(stepLogits)
            currentRopePos += 1
        }

        // Update bookkeeping for the committed portion of this turn (unbacked tail rides next turn).
        let committedKVDelta = currentKVOffset() - preTurnKV - deltaPrefixTokens.count
        let committedRopeDelta = currentRopePos - preTurnRope - deltaPrefixTokens.count
        turnSpans.append(TurnSpan(kvCount: max(0, committedKVDelta), ropeCount: max(0, committedRopeDelta)))
        updateRopeDeltaStateLocked()

        let replyText = tokenizer.decode(generatedTokens, skipSpecialTokens: false)

        if actionOnly {
            if !replyText.hasPrefix(SpecialTokens.actionStart) ||
                SpecialTokens.actionOnlyForbiddenMarkers.contains(where: { replyText.contains($0) }) {
                throw EngineError.actionOnlyViolation("Action-only decode violated action envelope constraint")
            }
        }

        assistantHistory.append(replyText)
        totalTurns += 1
        episodeTurns += 1
        lastRequestDate = now

        if replyText.contains(SpecialTokens.thoughtStart) {
            stepsSinceThinking = 0
            if config.reasoningHistoryRounds > 0 {
                reasoningRounds.append(
                    ReasoningRoundRecord(
                        userPlaceholderText: "Turn \(episodeTurns) frame",
                        imageRef: "image_ref_\(episodeTurns)",
                        assistantReply: replyText
                    )
                )
                if reasoningRounds.count > config.reasoningHistoryRounds {
                    reasoningRounds.removeFirst(reasoningRounds.count - config.reasoningHistoryRounds)
                }
            }
            continuousActionFrames = 0
            captureMambaReasoningCheckpointLocked()
        } else {
            stepsSinceThinking += 1
            continuousActionFrames += 1
        }

        let tEnd = DispatchTime.now().uptimeNanoseconds

        let policyObj: [String: AnySendable]? = actionOnly ? [
            "protocol_version": .string("action_only_v1"),
            "action_only_requested": .bool(true),
            "action_only_effective": .bool(true),
            "opening_marker": .string(SpecialTokens.actionStart),
            "reasoning_tokens_generated": .int(0),
        ] : nil

        let reasoningCtxObj: [String: AnySendable]?
        if config.reasoning || includeReasoningContext {
            var historyItems: [AnySendable] = []
            for round in reasoningRounds {
                historyItems.append(.object([
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("image_ref"), "image_ref": .string(round.imageRef)])
                    ]),
                ]))
                historyItems.append(.object([
                    "role": .string("assistant"),
                    "content": .string(round.assistantReply),
                ]))
            }
            reasoningCtxObj = [
                "history": .array(historyItems),
                "rounds_retained": .int(reasoningRounds.count),
                "action_frames": .int(continuousActionFrames),
            ]
        } else {
            reasoningCtxObj = nil
        }

        return TurnOutput(
            replyText: replyText,
            generatedTokens: generatedTokens,
            stopTokenID: stopTokenID,
            resetTrigger: resetTrigger,
            evictedTurns: evictedCount,
            decoderPolicy: policyObj,
            reasoningContext: reasoningCtxObj,
            timing: TurnTiming(
                preprocessMs: Double(tAfterPreproc - tStart) / 1_000_000.0,
                prefillMs: Double(tAfterPrefill - tAfterPreproc) / 1_000_000.0,
                decodeMs: Double(tEnd - tAfterPrefill) / 1_000_000.0,
                totalMs: Double(tEnd - tStart) / 1_000_000.0,
                promptTokenCount: fullTurnPrompt.count,
                completionTokenCount: generatedTokens.count,
                kvOffset: currentKVOffset()
            )
        )
    }

    // MARK: - Cache & SASH State Management

    private func prefillSystemPrefixLocked(systemPrompt: String) throws {
        let prefixTokens = [tokenIDs.imStart]
            + tokenizer.encode("system\n" + systemPrompt, allowSpecialTokens: false)
            + [tokenIDs.imEnd, tokenIDs.newline]
        let inputArr = MLXArray(prefixTokens).expandedDimensions(axis: 0)
        let input = LMInput(text: .init(tokens: inputArr))
        let res = try qwen35.prepare(
            input,
            cache: kvCaches,
            state: lmState,
            prefill: PrefillParameters(stepSize: config.prefillChunkSize, chunking: .remainder)
        )
        switch res {
        case .logits(let out):
            lmState = out.state
            MLX.eval(out.logits)
        case .tokens(let rem):
            let out = qwen35(rem, cache: kvCaches, state: lmState)
            lmState = out.state
            MLX.eval(out.logits)
        }
        activeSystemPrompt = systemPrompt
        systemPrefixKV = currentKVOffset()
        systemPrefixRope = systemPrefixKV
        currentRopePos = systemPrefixRope
        updateRopeDeltaStateLocked()
    }

    private func evictOldestTurnLocked() throws -> Bool {
        guard let oldest = turnSpans.first else { return false }
        for faIdx in fullAttnLayerIndices where faIdx < kvCaches.count {
            if let slideCache = kvCaches[faIdx] as? SlideableMRoPEKVCache {
                let ok = slideCache.evictSpan(
                    offset: systemPrefixKV,
                    evictCount: oldest.kvCount,
                    ropeShift: oldest.ropeCount
                )
                guard ok else { return false }
            }
        }
        turnSpans.removeFirst()
        currentRopePos = max(systemPrefixRope, currentRopePos - oldest.ropeCount)
        continuousActionFrames = max(0, continuousActionFrames - 1)
        updateRopeDeltaStateLocked()
        Memory.clearCache()
        return true
    }

    private func captureMambaReasoningCheckpointLocked() {
        var checkpoints: [Int: MaterializedMambaCheckpoint] = [:]
        for idx in mambaLayerIndices where idx < kvCaches.count {
            if let mCache = kvCaches[idx] as? MambaCache {
                checkpoints[idx] = mCache.captureMaterializedCheckpoint()
            }
        }
        mambaReasoningCheckpoint = checkpoints
    }

    private func performResetLocked() {
        kvCaches = allocateFreshCaches(
            modelConfig: modelConfig,
            linearFlags: modelConfig.textConfiguration.layerTypes
        )
        lmState = nil
        activeSystemPrompt = nil
        systemPrefixKV = 0
        systemPrefixRope = 0
        currentRopePos = 0
        turnSpans.removeAll()
        pendingTailToken = nil
        pendingClosedByReply = false
        assistantHistory.removeAll()
        reasoningRounds.removeAll()
        continuousActionFrames = 0
        mambaReasoningCheckpoint.removeAll()
        episodeTurns = 0
        stepsSinceThinking = 0
        Memory.clearCache()
    }

    private func allocateFreshCaches(modelConfig: Qwen35Configuration, linearFlags: [String]?) -> [any KVCache] {
        let textCfg = modelConfig.textConfiguration
        let headDim = textCfg.headDim ?? (textCfg.hiddenSize / max(1, textCfg.attentionHeads))
        let rotDim = max(2, Int(Float(headDim) * textCfg.partialRotaryFactor))
        let ropeTheta = textCfg.ropeParameters?["rope_theta"]?.asFloat() ?? textCfg.ropeTheta

        return (0..<textCfg.hiddenLayers).map { idx in
            let isLinear: Bool
            if let linearFlags, idx < linearFlags.count {
                isLinear = (linearFlags[idx] == "linear_attention")
            } else {
                isLinear = ((idx + 1) % max(1, textCfg.fullAttentionInterval)) != 0
            }
            if isLinear {
                return MambaCache()
            } else {
                return SlideableMRoPEKVCache(rotaryDim: rotDim, ropeTheta: ropeTheta)
            }
        }
    }

    private func currentKVOffset() -> Int {
        if let faIdx = fullAttnLayerIndices.first, faIdx < kvCaches.count {
            return kvCaches[faIdx].offset
        }
        if let mIdx = mambaLayerIndices.first, mIdx < kvCaches.count {
            return kvCaches[mIdx].offset
        }
        return 0
    }

    private func readRopeDelta(from state: LMOutput.State?) -> Int {
        guard let arr = state?[Self.ropeDeltasKey] else { return 0 }
        return arr.asType(.int32).item(Int.self)
    }

    private func updateRopeDeltaStateLocked() {
        let kvOff = currentKVOffset()
        let delta = currentRopePos - kvOff
        var st = lmState ?? LMOutput.State()
        st[Self.ropeDeltasKey] = MLXArray([Int32(delta)])
        st[Self.precomputedPositionIdsKey] = nil
        lmState = st
    }

    private func decodePositionIds(kvOffset: Int, ropeDelta: Int) -> MLXArray {
        let pos = Int32(kvOffset + ropeDelta)
        return MLXArray([pos, pos, pos], [3, 1, 1])
    }
}

/// Lightweight JSON-serializable Any wrapper for wire payloads (`Sendable`).
public enum AnySendable: Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AnySendable])
    case object([String: AnySendable])
    case null

    public func toAny() -> Any {
        switch self {
        case .string(let v): return v
        case .int(let v): return v
        case .double(let v): return v
        case .bool(let v): return v
        case .array(let arr): return arr.map { $0.toAny() }
        case .object(let dict): return dict.mapValues { $0.toAny() }
        case .null: return NSNull()
        }
    }
}
