// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM
import Testing
@testable import LumineSASHCore

@Suite("SlideableMRoPEKVCache, MaterializedMambaCache & SparseActionLMHead Tests")
struct SlideableMRoPEAndMambaTests {
    private func configureTestDevice() {
        if HardwareAndSecurityGuards.hasMetalGPUDevice() {
            Memory.cacheLimit = HardwareAndSecurityGuards.gpuCacheLimitBytes
        }
    }

    @Test("FP32 inverse M-RoPE spinBack after eviction matches direct encoding at shifted positions")
    func slideableMRoPESpinBackParity() throws {
        configureTestDevice()
        let rotaryDim = 16
        let headDim = 32
        let kvHeads = 2
        let ropeTheta: Float = 10_000_000.0

        func encodeRoPE(seqLen: Int, startPos: Int, baseKeys: MLXArray) -> MLXArray {
            let positions = MLXArray(Array(startPos..<(startPos + seqLen)).map { Int32($0) }).asType(.float32)
            let exponents = MLXArray(stride(from: 0, to: rotaryDim, by: 2)).asType(.float32) / Float(rotaryDim)
            let invFreq = Float32(1.0) / pow(MLXArray(ropeTheta).asType(.float32), exponents)
            let angles = positions[0..., .newAxis] * invFreq[.newAxis, 0...]
            let emb = concatenated([angles, angles], axis: -1)
            let cosV = cos(emb)[.newAxis, .newAxis, 0..., 0...]
            let sinV = sin(emb)[.newAxis, .newAxis, 0..., 0...]

            let kRot = baseKeys[.ellipsis, ..<rotaryDim].asType(.float32)
            let half = rotaryDim / 2
            let kHalf = concatenated([-kRot[.ellipsis, half..<rotaryDim], kRot[.ellipsis, ..<half]], axis: -1)
            let rotOut = ((kRot * cosV) + (kHalf * sinV)).asType(baseKeys.dtype)
            return concatenated([rotOut, baseKeys[.ellipsis, rotaryDim...]], axis: -1)
        }

        // Prefix [0..<4], evicted image block [4..<20] spanning only 5 M-RoPE positions, kept suffix [20..<28].
        let prefixLen = 4
        let evictedKV = 16
        let evictedRope = 5
        let suffixLen = 8
        let totalLen = prefixLen + evictedKV + suffixLen

        let rawPrefix = MLXRandom.normal([1, kvHeads, prefixLen, headDim], dtype: .bfloat16)
        let rawEvicted = MLXRandom.normal([1, kvHeads, evictedKV, headDim], dtype: .bfloat16)
        let rawSuffix = MLXRandom.normal([1, kvHeads, suffixLen, headDim], dtype: .bfloat16)

        let ropedPrefix = encodeRoPE(seqLen: prefixLen, startPos: 0, baseKeys: rawPrefix)
        let ropedEvicted = encodeRoPE(seqLen: evictedKV, startPos: prefixLen, baseKeys: rawEvicted)
        // Suffix was originally encoded at M-RoPE position = prefixLen + evictedRope.
        let ropedSuffixOrig = encodeRoPE(seqLen: suffixLen, startPos: prefixLen + evictedRope, baseKeys: rawSuffix)
        let fullKeys = concatenated([ropedPrefix, ropedEvicted, ropedSuffixOrig], axis: 2)
        let fullVals = MLXRandom.normal([1, kvHeads, totalLen, headDim], dtype: .bfloat16)

        let cache = SlideableMRoPEKVCache(rotaryDim: rotaryDim, ropeTheta: ropeTheta)
        _ = cache.update(keys: fullKeys, values: fullVals)
        #expect(cache.offset == totalLen)

        let ok = cache.evictSpan(offset: prefixLen, evictCount: evictedKV, ropeShift: evictedRope)
        #expect(ok)
        #expect(cache.offset == prefixLen + suffixLen)

        // Expected suffix keys encoded directly at shifted position `prefixLen`!
        let expectedSuffix = encodeRoPE(seqLen: suffixLen, startPos: prefixLen, baseKeys: rawSuffix)
        let expectedKeys = concatenated([ropedPrefix, expectedSuffix], axis: 2)
        let actualKeys = cache.state[0]

        let diff = abs(actualKeys.asType(.float32) - expectedKeys.asType(.float32)).max().item(Float.self)
        MLX.eval(actualKeys)
        let hasNaN = isNaN(actualKeys).any().item(Bool.self)
        #expect(!hasNaN)
        // BF16 has ~7 bits mantissa (~0.01 at magnitude 1-3)
        #expect(diff < 0.05)
    }

    @Test("MambaCache checkpoint isolates deep copy from subsequent cache updates")
    func mambaCheckpointIsolation() {
        configureTestDevice()
        let cache = MambaCache()
        let c0 = MLXArray(Array(repeating: Float32(1.0), count: 12), [1, 3, 4]).asType(.bfloat16)
        let r0 = MLXArray(Array(repeating: Float32(2.0), count: 16), [1, 2, 4, 2]).asType(.bfloat16)
        cache[0] = c0
        cache[1] = r0
        cache.offset = 5

        let checkpoint = cache.captureMaterializedCheckpoint()

        // Mutate live cache forward
        cache[0] = MLXArray.zeros([1, 3, 4], dtype: .bfloat16)
        cache[1] = MLXArray.zeros([1, 2, 4, 2], dtype: .bfloat16)
        cache.offset = 12
        #expect(cache.offset == 12)

        cache.restore(from: checkpoint)
        #expect(cache.offset == 5)
        let diffC = abs(cache[0]!.asType(.float32) - c0.asType(.float32)).max().item(Float.self)
        let diffR = abs(cache[1]!.asType(.float32) - r0.asType(.float32)).max().item(Float.self)
        #expect(diffC == 0.0)
        #expect(diffR == 0.0)
    }

    @Test("SparseActionLMHead matches full Linear and QuantizedLinear rows bit-closely")
    func sparseActionHeadParity() {
        configureTestDevice()
        let tinyText = Qwen35Configuration.TextConfiguration(fromTinySpecForTesting: true)
        let dummyModel = Qwen35Language.Model(tinyText)

        let hidden = MLXRandom.normal([1, 64], dtype: .float32)
        let linear = Linear(64, 128, bias: false)
        let unionIDs: [Int32] = [3, 17, 42, 63, 99, 120]

        let denseHead = SparseActionLMHead(linear: linear, actionUnionIDs: unionIDs, dummyModel: dummyModel)
        let fullOut = denseHead.fullLogits(hidden)
        let (sparseOut, isSparse) = denseHead.sparseActionLogits(hidden)
        #expect(isSparse)
        let expectedSlice = fullOut[0..., MLXArray(unionIDs)]
        let maxDiffDense = abs(sparseOut - expectedSlice).max().item(Float.self)
        #expect(maxDiffDense < 1e-4)

        let qLinear = QuantizedLinear(linear, groupSize: 64, bits: 6)
        let qHead = SparseActionLMHead(linear: qLinear, actionUnionIDs: unionIDs, dummyModel: dummyModel)
        let qFullOut = qHead.fullLogits(hidden)
        let (qSparseOut, qIsSparse) = qHead.sparseActionLogits(hidden)
        #expect(qIsSparse)
        let qExpectedSlice = qFullOut[0..., MLXArray(unionIDs)]
        let maxDiffQuant = abs(qSparseOut - qExpectedSlice).max().item(Float.self)
        #expect(maxDiffQuant < 1e-4)
    }
}

private extension Qwen35Configuration.TextConfiguration {
    init(fromTinySpecForTesting _: Bool) {
        let json = """
        {
            "model_type": "qwen3_5_text",
            "hidden_size": 64,
            "num_hidden_layers": 2,
            "intermediate_size": 64,
            "num_attention_heads": 2,
            "num_key_value_heads": 2,
            "head_dim": 32,
            "vocab_size": 128
        }
        """
        self = try! JSONDecoder().decode(Qwen35Configuration.TextConfiguration.self, from: Data(json.utf8))
    }
}
