// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon

/// BF16 full-attention KV cache (`BaseKVCache` subclass backed by `KVCacheSimple` so
/// `Qwen35Language` takes its plain `CompiledDecodeSegment` route) supporting prefix-preserving
/// span eviction with FP32 inverse M-RoPE `spinBack` over the first `rotaryDim` (64) dimensions
/// (`ML-ADR-0005`).
///
/// KV quantization is deliberately forbidden on these 8 full-attention layers.
public final class SlideableMRoPEKVCache: BaseKVCache {
    public let rotaryDim: Int
    public let ropeTheta: Float
    private let inner = KVCacheSimple()

    public init(rotaryDim: Int = 64, ropeTheta: Float = 10_000_000.0) {
        precondition(rotaryDim > 0 && rotaryDim % 2 == 0, "rotaryDim must be positive and even")
        self.rotaryDim = rotaryDim
        self.ropeTheta = ropeTheta
        super.init()
    }

    public override func innerState() -> [MLXArray] {
        inner.innerState()
    }

    public override func update(keys: MLXArray, values: MLXArray) -> (MLXArray, MLXArray) {
        let out = inner.update(keys: keys, values: values)
        self.offset = inner.offset
        return out
    }

    public override var state: [MLXArray] {
        get { inner.state }
        set {
            inner.state = newValue
            self.offset = inner.offset
        }
    }

    public override func currentKeyValues() -> (keys: MLXArray, values: MLXArray)? {
        inner.currentKeyValues()
    }

    public override var isTrimmable: Bool { inner.isTrimmable }

    public override func trim(_ n: Int) -> Int {
        let trimmed = inner.trim(n)
        self.offset = inner.offset
        return trimmed
    }

    public override func makeMask(
        n: Int, windowSize: Int?, returnArray: Bool
    ) -> MLXFast.ScaledDotProductAttentionMaskMode {
        inner.makeMask(n: n, windowSize: windowSize, returnArray: returnArray)
    }

    public override func copy() -> any KVCache {
        let cloned = SlideableMRoPEKVCache(rotaryDim: rotaryDim, ropeTheta: ropeTheta)
        let current = state
        if current.count == 2 {
            let kCopy = contiguous(current[0].asType(current[0].dtype))
            let vCopy = contiguous(current[1].asType(current[1].dtype))
            MLX.eval(kCopy, vCopy)
            cloned.state = [kCopy, vCopy]
        }
        return cloned
    }

    /// Computes `(cos, sin)` factors for inverse M-RoPE rotation `R(-ropeShift)` purely in FP32.
    public static func spinBackFactors(
        ropeShift: Int,
        rotaryDim: Int,
        ropeTheta: Float
    ) -> (cos: MLXArray, sin: MLXArray) {
        let exponents = MLXArray(stride(from: 0, to: rotaryDim, by: 2)).asType(.float32) / Float(rotaryDim)
        let invFreq = Float32(1.0) / pow(MLXArray(ropeTheta).asType(.float32), exponents)
        let angle = MLXArray(Float32(ropeShift)) * invFreq
        let fullAngle = concatenated([angle, angle], axis: -1)
        return (cos(fullAngle), sin(fullAngle))
    }

    /// Evicts `[offset, offset + evictCount)` tokens while preserving `[0, offset)` prefix,
    /// shifting surviving `[offset + evictCount, seq)` left and inversely rotating surviving Keys
    /// by `ropeShift` M-RoPE positions in FP32 before restoring original KV dtype.
    @discardableResult
    public func evictSpan(offset: Int, evictCount: Int, ropeShift: Int) -> Bool {
        let seq = self.offset
        guard offset >= 0, evictCount >= 0, offset + evictCount <= seq, ropeShift >= 0 else {
            return false
        }
        let current = state
        guard current.count == 2 else {
            return offset == 0 && evictCount == 0 && ropeShift == 0
        }

        let keys = current[0] // [B, KVHeads, S, D]
        let values = current[1]
        let newSeq = seq - evictCount
        if newSeq == 0 {
            _ = self.trim(seq)
            return true
        }

        var partsK: [MLXArray] = []
        var partsV: [MLXArray] = []
        if offset > 0 {
            partsK.append(keys[.ellipsis, ..<offset, 0...])
            partsV.append(values[.ellipsis, ..<offset, 0...])
        }

        let tailStart = offset + evictCount
        if tailStart < seq {
            var tailK = keys[.ellipsis, tailStart..<seq, 0...]
            let tailV = values[.ellipsis, tailStart..<seq, 0...]
            if ropeShift > 0 {
                tailK = Self.applyInverseRotationFP32(
                    keys: tailK,
                    ropeShift: ropeShift,
                    rotaryDim: rotaryDim,
                    ropeTheta: ropeTheta
                )
            }
            partsK.append(tailK)
            partsV.append(tailV)
        }

        let newKeys = contiguous(partsK.count == 1 ? partsK[0] : concatenated(partsK, axis: 2))
        let newValues = contiguous(partsV.count == 1 ? partsV[0] : concatenated(partsV, axis: 2))
        MLX.eval(newKeys, newValues)
        self.state = [newKeys, newValues]
        return true
    }

    /// Inverse RoPE rotation `R(-δ)` in FP32 over `[..., ..<rotaryDim]`, leaving `[rotaryDim...]` untouched.
    public static func applyInverseRotationFP32(
        keys: MLXArray,
        ropeShift: Int,
        rotaryDim: Int,
        ropeTheta: Float
    ) -> MLXArray {
        guard ropeShift != 0 else { return keys }
        let originalDType = keys.dtype
        let (cosC, sinC) = spinBackFactors(ropeShift: ropeShift, rotaryDim: rotaryDim, ropeTheta: ropeTheta)
        let cosView = cosC[.newAxis, .newAxis, .newAxis, 0...]
        let sinView = sinC[.newAxis, .newAxis, .newAxis, 0...]

        let headDim = keys.dim(-1)
        let activeRotary = min(rotaryDim, headDim)
        let half = activeRotary / 2

        let kRotFP32 = keys[.ellipsis, ..<activeRotary].asType(.float32)
        let kLeft = kRotFP32[.ellipsis, ..<half]
        let kRight = kRotFP32[.ellipsis, half..<activeRotary]
        let kHalfRotated = concatenated([-kRight, kLeft], axis: -1)
        let rotated = ((kRotFP32 * cosView) - (kHalfRotated * sinView)).asType(originalDType)

        if activeRotary < headDim {
            return concatenated([rotated, keys[.ellipsis, activeRotary...]], axis: -1)
        }
        return rotated
    }
}
