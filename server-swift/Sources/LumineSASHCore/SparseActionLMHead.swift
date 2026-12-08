// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXNN
import MLXVLM

/// Extracts `Qwen35Language.Model` and projects either full-vocabulary logits or the
/// pre-gathered `action_union` sparse action head (`ML-ADR-0005`), cutting `lm_head` decode
/// memory bandwidth by ~99% during action tokens while supporting both BF16 `Linear` and `QuantizedLinear`.
public final class SparseActionLMHead: @unchecked Sendable {
    public let lmModel: Qwen35Language.Model
    public let actionUnionIDs: [Int32]

    private enum FullProjection {
        case linear(Linear)
        case embedding(Embedding)
    }

    private enum SparseProjection {
        case dense(subWeight: MLXArray, subBias: MLXArray?)
        case quantized(
            subWeight: MLXArray,
            subScales: MLXArray,
            subBiases: MLXArray?,
            subLinearBias: MLXArray?,
            groupSize: Int,
            bits: Int,
            mode: QuantizationMode
        )
    }

    private let fullProjection: FullProjection
    private let sparseProjection: SparseProjection?

    public init(qwen35: Qwen35, actionUnionIDs: [Int32]) throws {
        let named = qwen35.namedModules()
        var byPath: [String: Module] = [:]
        byPath.reserveCapacity(named.count)
        for (path, mod) in named {
            byPath[path] = mod
        }

        guard let coreModel = byPath["language_model.model"] as? Qwen35Language.Model else {
            throw SparseHeadError.missingModule("language_model.model")
        }
        self.lmModel = coreModel
        self.actionUnionIDs = actionUnionIDs

        let headProjection: FullProjection
        if let explicitHead = byPath["language_model.lm_head"] as? Linear {
            headProjection = .linear(explicitHead)
        } else if let embed = byPath["language_model.model.embed_tokens"] as? Embedding {
            headProjection = .embedding(embed)
        } else {
            throw SparseHeadError.missingModule("language_model.lm_head or embed_tokens")
        }
        self.fullProjection = headProjection

        if actionUnionIDs.isEmpty {
            self.sparseProjection = nil
        } else {
            let idx = MLXArray(actionUnionIDs)
            switch headProjection {
            case .linear(let linear):
                if let qLinear = linear as? QuantizedLinear {
                    let subW = contiguous(qLinear.weight[idx])
                    let subS = contiguous(qLinear.scales[idx])
                    let subB = qLinear.biases.map { contiguous($0[idx]) }
                    let subLB = qLinear.bias.map { contiguous($0[idx]) }
                    var toEval = [subW, subS]
                    if let subB { toEval.append(subB) }
                    if let subLB { toEval.append(subLB) }
                    MLX.eval(toEval)
                    self.sparseProjection = .quantized(
                        subWeight: subW,
                        subScales: subS,
                        subBiases: subB,
                        subLinearBias: subLB,
                        groupSize: qLinear.groupSize,
                        bits: qLinear.bits,
                        mode: qLinear.mode
                    )
                } else {
                    let subW = contiguous(linear.weight[idx])
                    let subB = linear.bias.map { contiguous($0[idx]) }
                    var toEval = [subW]
                    if let subB { toEval.append(subB) }
                    MLX.eval(toEval)
                    self.sparseProjection = .dense(subWeight: subW, subBias: subB)
                }
            case .embedding(let embed):
                if let qEmbed = embed as? QuantizedEmbedding {
                    let subW = contiguous(qEmbed.weight[idx])
                    let subS = contiguous(qEmbed.scales[idx])
                    let subB = qEmbed.biases.map { contiguous($0[idx]) }
                    var toEval = [subW, subS]
                    if let subB { toEval.append(subB) }
                    MLX.eval(toEval)
                    self.sparseProjection = .quantized(
                        subWeight: subW,
                        subScales: subS,
                        subBiases: subB,
                        subLinearBias: nil,
                        groupSize: qEmbed.groupSize,
                        bits: qEmbed.bits,
                        mode: qEmbed.mode
                    )
                } else {
                    let subW = contiguous(embed.weight[idx])
                    MLX.eval(subW)
                    self.sparseProjection = .dense(subWeight: subW, subBias: nil)
                }
            }
        }
    }

    /// Standalone initializer for unit-testing `Linear` / `QuantizedLinear` parity directly.
    public init(linear: Linear, actionUnionIDs: [Int32], dummyModel: Qwen35Language.Model) {
        self.lmModel = dummyModel
        self.actionUnionIDs = actionUnionIDs
        self.fullProjection = .linear(linear)
        if actionUnionIDs.isEmpty {
            self.sparseProjection = nil
        } else {
            let idx = MLXArray(actionUnionIDs)
            if let qLinear = linear as? QuantizedLinear {
                let subW = contiguous(qLinear.weight[idx])
                let subS = contiguous(qLinear.scales[idx])
                let subB = qLinear.biases.map { contiguous($0[idx]) }
                let subLB = qLinear.bias.map { contiguous($0[idx]) }
                MLX.eval([subW, subS] + (subB.map { [$0] } ?? []) + (subLB.map { [$0] } ?? []))
                self.sparseProjection = .quantized(
                    subWeight: subW,
                    subScales: subS,
                    subBiases: subB,
                    subLinearBias: subLB,
                    groupSize: qLinear.groupSize,
                    bits: qLinear.bits,
                    mode: qLinear.mode
                )
            } else {
                let subW = contiguous(linear.weight[idx])
                let subB = linear.bias.map { contiguous($0[idx]) }
                MLX.eval([subW] + (subB.map { [$0] } ?? []))
                self.sparseProjection = .dense(subWeight: subW, subBias: subB)
            }
        }
    }

    /// Projects hidden states (`[..., hiddenSize]`) over the full vocabulary (`[..., vocabSize]`).
    public func fullLogits(_ hidden: MLXArray) -> MLXArray {
        switch fullProjection {
        case .linear(let linear):
            return linear(hidden)
        case .embedding(let embed):
            return embed.asLinear(hidden)
        }
    }

    /// Projects hidden states (`[..., hiddenSize]`) over `actionUnionIDs` (`[..., K]`).
    /// Falls back to full logits if no `actionUnionIDs` were registered.
    public func sparseActionLogits(_ hidden: MLXArray) -> (logits: MLXArray, isSparse: Bool) {
        guard let sparseProjection else {
            return (fullLogits(hidden), false)
        }
        switch sparseProjection {
        case .dense(let subWeight, let subBias):
            var out = matmul(hidden, subWeight.T)
            if let subBias {
                out = out + subBias
            }
            return (out, true)
        case .quantized(let subW, let subS, let subB, let subLB, let groupSize, let bits, let mode):
            var out = quantizedMM(
                hidden,
                subW,
                scales: subS,
                biases: subB,
                transpose: true,
                groupSize: groupSize,
                bits: bits,
                mode: mode
            )
            if let subLB {
                out = out + subLB
            }
            return (out, true)
        }
    }
}

public enum SparseHeadError: Error, LocalizedError, Sendable {
    case missingModule(String)

    public var errorDescription: String? {
        switch self {
        case .missingModule(let name):
            return "Unable to locate Qwen35 submodule '\(name)' for sparse action head"
        }
    }
}
