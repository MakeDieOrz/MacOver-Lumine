// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon

/// Explicit materialized deep-copy checkpointing for GDN `MambaCache` layers (`ML-ADR-0005`).
///
/// Using upstream `MambaCache` directly ensures `Qwen35Language.Model` preserves its
/// `CompiledDecodeSegment` fast path, while `captureMaterializedCheckpoint()` ensures reasoning
/// checkpoints own independent evaluated Metal buffers instead of lazy slices.
public struct MaterializedMambaCheckpoint: @unchecked Sendable {
    public let convState: MLXArray?
    public let recState: MLXArray?
    public let offset: Int

    public init(convState: MLXArray?, recState: MLXArray?, offset: Int) {
        self.convState = convState
        self.recState = recState
        self.offset = offset
    }
}

public extension MambaCache {
    /// Deep-materializes `convState` (`self[0]`) and `recState` (`self[1]`) using `contiguous()` +
    /// additive identity copy + `MLX.eval()` so subsequent cache updates cannot alias or pin prior graphs.
    func captureMaterializedCheckpoint() -> MaterializedMambaCheckpoint {
        let convCopy = self[0].map { Self.materializeIndependentCopy($0) }
        let recCopy = self[1].map { Self.materializeIndependentCopy($0) }
        var toEval: [MLXArray] = []
        if let convCopy { toEval.append(convCopy) }
        if let recCopy { toEval.append(recCopy) }
        if !toEval.isEmpty {
            MLX.eval(toEval)
        }
        return MaterializedMambaCheckpoint(convState: convCopy, recState: recCopy, offset: offset)
    }

    /// Restores cache state from a previously captured materialized checkpoint.
    func restore(from checkpoint: MaterializedMambaCheckpoint) {
        let convCopy = checkpoint.convState.map { Self.materializeIndependentCopy($0) }
        let recCopy = checkpoint.recState.map { Self.materializeIndependentCopy($0) }
        var toEval: [MLXArray] = []
        if let convCopy { toEval.append(convCopy) }
        if let recCopy { toEval.append(recCopy) }
        if !toEval.isEmpty {
            MLX.eval(toEval)
        }
        self[0] = convCopy
        self[1] = recCopy
        self.offset = checkpoint.offset
    }

    private static func materializeIndependentCopy(_ array: MLXArray) -> MLXArray {
        let zero = MLXArray(0, dtype: array.dtype)
        return contiguous(array + zero)
    }
}
