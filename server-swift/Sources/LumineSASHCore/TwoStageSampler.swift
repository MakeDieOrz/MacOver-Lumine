// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX

/// Two-stage SASH sampler (`ML-ADR-0005` & `Lumine2/server/sash/protocol/action_only.py`):
/// - Reasoning phase: `REASONING_TOP_P = 0.95`
/// - Action phase: `ACTION_TOP_P = 0.99`
/// - Strict `action_only` masking of `<think>`, `</think>`, `<|thought_start|>`, `<|thought_end|>`.
public enum TwoStageSampler {
    public static let defaultReasoningTopP: Float = 0.95
    public static let defaultActionTopP: Float = 0.99
    public static let zeroMassLogit: Float = -1e30

    public struct Parameters: Sendable, Equatable {
        public let temperature: Float
        public let requestTopP: Float?
        public let reasoningTopP: Float
        public let actionTopP: Float

        public init(
            temperature: Float = 0.0,
            requestTopP: Float? = nil,
            reasoningTopP: Float = TwoStageSampler.defaultReasoningTopP,
            actionTopP: Float = TwoStageSampler.defaultActionTopP
        ) {
            self.temperature = temperature
            self.requestTopP = requestTopP
            self.reasoningTopP = reasoningTopP
            self.actionTopP = actionTopP
        }

        public func effectiveTopP(isReasoning: Bool) -> Float {
            if let requestTopP, requestTopP > 0 && requestTopP <= 1.0 {
                return requestTopP
            }
            return isReasoning ? reasoningTopP : actionTopP
        }
    }

    /// Samples a vocabulary token ID from compact sparse `action_union` logits `[K]`.
    public static func sampleSparseAction(
        sparseLogits: MLXArray,
        actionUnionIDs: [Int32],
        validMask: [Bool],
        params: Parameters,
        seed: UInt64? = nil
    ) -> Int32 {
        let flatFP32 = sparseLogits.reshaped(-1).asType(.float32)
        MLX.eval(flatFP32)
        var scores = flatFP32.asArray(Float.self)
        precondition(scores.count == validMask.count && scores.count == actionUnionIDs.count)

        var anyValid = false
        for i in 0..<scores.count {
            if !validMask[i] || !scores[i].isFinite {
                scores[i] = zeroMassLogit
            } else {
                anyValid = true
            }
        }
        if !anyValid {
            // Finite fallback to first legal column if logits were pathological.
            for i in 0..<validMask.count where validMask[i] {
                return actionUnionIDs[i]
            }
            return actionUnionIDs[0]
        }

        let localIdx = sampleHostScores(
            scores,
            temperature: params.temperature,
            topP: params.effectiveTopP(isReasoning: false),
            seed: seed
        )
        return actionUnionIDs[localIdx]
    }

    /// Samples a vocabulary token ID from full-vocabulary logits `[V]` with optional DFA/action_only masks.
    public static func sampleFullVocab(
        logits: MLXArray,
        validMask: [Bool]?,
        forbiddenIDs: Set<Int32>,
        isReasoning: Bool,
        params: Parameters,
        seed: UInt64? = nil
    ) -> Int32 {
        let flatFP32 = logits.reshaped(-1).asType(.float32)
        MLX.eval(flatFP32)
        var scores = flatFP32.asArray(Float.self)

        for tid in forbiddenIDs {
            let idx = Int(tid)
            if idx >= 0 && idx < scores.count {
                scores[idx] = zeroMassLogit
            }
        }

        if let validMask {
            let limit = min(scores.count, validMask.count)
            var anyValid = false
            for i in 0..<limit {
                if !validMask[i] || !scores[i].isFinite {
                    scores[i] = zeroMassLogit
                } else {
                    anyValid = true
                }
            }
            if !anyValid {
                for i in 0..<limit where validMask[i] {
                    return Int32(i)
                }
            }
        } else {
            for i in 0..<scores.count where !scores[i].isFinite {
                scores[i] = zeroMassLogit
            }
        }

        let idx = sampleHostScores(
            scores,
            temperature: params.temperature,
            topP: params.effectiveTopP(isReasoning: isReasoning),
            seed: seed
        )
        return Int32(idx)
    }

    /// Exact nucleus (top-p) sampling in Float32 over masked scores.
    public static func sampleHostScores(
        _ scores: [Float],
        temperature: Float,
        topP: Float,
        seed: UInt64? = nil
    ) -> Int {
        guard !scores.isEmpty else { return 0 }

        var maxIdx = 0
        var maxVal = -Float.greatestFiniteMagnitude
        for (i, s) in scores.enumerated() where s > maxVal {
            maxVal = s
            maxIdx = i
        }

        if temperature <= 1e-6 || maxVal <= zeroMassLogit * 0.5 {
            return maxIdx
        }

        let invTemp = 1.0 / temperature
        var indexed: [(idx: Int, prob: Double)] = []
        indexed.reserveCapacity(min(scores.count, 2048))
        var sumExp = 0.0
        for (i, s) in scores.enumerated() {
            if s <= zeroMassLogit * 0.5 { continue }
            let scaled = Double((s - maxVal) * invTemp)
            let p = scaled > -80.0 ? Foundation.exp(scaled) : 0.0
            if p > 0.0 {
                indexed.append((i, p))
                sumExp += p
            }
        }
        guard !indexed.isEmpty, sumExp > 0 else {
            return maxIdx
        }

        indexed.sort { $0.prob > $1.prob }
        let clampedTopP = Double(min(max(topP, 1e-6), 1.0))

        var cutoff = 0
        var cumulative = 0.0
        for (k, item) in indexed.enumerated() {
            cumulative += item.prob / sumExp
            cutoff = k + 1
            if cumulative >= clampedTopP {
                break
            }
        }

        let kept = indexed[0..<cutoff]
        let keptSum = kept.reduce(0.0) { $0 + $1.prob }
        guard keptSum > 0 else {
            return indexed[0].idx
        }

        let draw: Double
        if let seed {
            var rng = SplitMix64(seed: seed)
            draw = rng.nextUnitDouble() * keptSum
        } else {
            draw = Double.random(in: 0.0..<1.0) * keptSum
        }

        var running = 0.0
        for item in kept {
            running += item.prob
            if draw <= running {
                return item.idx
            }
        }
        return kept.last?.idx ?? maxIdx
    }

    private struct SplitMix64 {
        var state: UInt64

        init(seed: UInt64) {
            self.state = seed &+ 0x9e3779b97f4a7c15
        }

        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }

        mutating func nextUnitDouble() -> Double {
            let bits = next() >> 11
            return Double(bits) / Double(1 << 53)
        }
    }
}
