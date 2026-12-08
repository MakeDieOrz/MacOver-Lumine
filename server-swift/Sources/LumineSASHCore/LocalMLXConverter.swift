// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM

/// Pure-Swift shard-by-shard streaming weight converter (`ML-ADR-0008` local conversion path).
///
/// Converts a HuggingFace BF16/FP16 `Lumine2` / `Qwen3.5-VL` directory into an MLX-ready
/// checkpoint on disk reading only **one `.safetensors` shard at a time** so peak RAM stays bounded
/// (~2–4 GB for 9B shards), while keeping `vision_tower` in BF16 and supporting `mixed_4_6`
/// (6-bit for `lm_head` + GDN key projections, 4-bit affine group-64 elsewhere), `q6`, and `q8`.
///
/// Note: For maximum combat accuracy on 24 GB Macs, cloud AWQ-calibrated `mixed_4_6`
/// (`tools/offline-convert/convert_awq_mixed_4_6.py`) remains recommended; this local converter
/// applies clean RTN group-64 quantization so users can convert raw HF weights offline without Python.
public enum LocalMLXConverter {
    public enum QuantProfile: String, Sendable, CaseIterable {
        case mixed46 = "mixed_4_6"
        case q6 = "q6"
        case q8 = "q8"
        case bf16 = "bf16"

        public var defaultBits: Int? {
            switch self {
            case .mixed46: return 4
            case .q6: return 6
            case .q8: return 8
            case .bf16: return nil
            }
        }
    }

    public struct ConversionResult: Sendable {
        public let outputDir: URL
        public let shardCount: Int
        public let tensorCount: Int
        public let quantizedTensorCount: Int
        public let quantProfile: QuantProfile
        public let actionDFAURL: URL
        public let weightsSHA256URL: URL
    }

    public enum ConverterError: Error, LocalizedError, Sendable {
        case missingSourceFile(String)
        case invalidConfig(String)
        case unsupportedQuantProfile(String)

        public var errorDescription: String? {
            switch self {
            case .missingSourceFile(let f): return "Source checkpoint missing required file: \(f)"
            case .invalidConfig(let msg): return "Invalid checkpoint config.json: \(msg)"
            case .unsupportedQuantProfile(let p): return "Unsupported quant profile '\(p)' (expected mixed_4_6, q6, q8, bf16)"
            }
        }
    }

    /// Key suffixes whose linear projections retain 6-bit precision under `mixed_4_6`.
    private static let highPrecisionSuffixes: [String] = [
        "lm_head",
        "linear_attn.in_proj_qkv",
        "linear_attn.in_proj_z",
        "linear_attn.out_proj",
    ]

    private static let normSuffixes: [String] = [
        ".input_layernorm.weight",
        ".post_attention_layernorm.weight",
        "model.norm.weight",
        ".q_norm.weight",
        ".k_norm.weight",
    ]

    private static let droppedPrefixes: [String] = [
        "mtp.",
        "language_model.mtp.",
    ]

    public static func convert(
        sourceDir: URL,
        outputDir: URL,
        quantProfileRaw: String = "mixed_4_6",
        groupSize: Int = 64,
        progressHandler: (@Sendable (Int, Int, String) -> Void)? = nil
    ) throws -> ConversionResult {
        guard let quantProfile = QuantProfile(rawValue: quantProfileRaw) else {
            throw ConverterError.unsupportedQuantProfile(quantProfileRaw)
        }

        let fm = FileManager.default
        let configURL = sourceDir.appendingPathComponent("config.json")
        let tokenizerURL = sourceDir.appendingPathComponent("tokenizer.json")
        let preprocURL = sourceDir.appendingPathComponent("preprocessor_config.json")
        for req in [configURL, tokenizerURL, preprocURL] {
            guard fm.fileExists(atPath: req.path) else {
                throw ConverterError.missingSourceFile(req.lastPathComponent)
            }
        }

        let configData = try Data(contentsOf: configURL)
        guard var configJSON = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
            throw ConverterError.invalidConfig("config.json must be a JSON object")
        }
        let visionInChannels = ((configJSON["vision_config"] as? [String: Any])?["in_channels"] as? Int) ?? 3
        let tiedWordEmbeddings = (configJSON["tie_word_embeddings"] as? Bool)
            ?? ((configJSON["text_config"] as? [String: Any])?["tie_word_embeddings"] as? Bool)
            ?? false

        let topItems = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let sourceShards = topItems
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !sourceShards.isEmpty else {
            throw ConverterError.missingSourceFile("*.safetensors")
        }

        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Inspect all shards first to detect whether conv1d weights are still un-sanitized HF PyTorch layout.
        let (sourceIsAlreadyMLX, shouldShiftNorms) = detectCheckpointConventions(shards: sourceShards)

        var weightMap: [String: String] = [:]
        var layerQuantOverrides: [String: [String: Any]] = [:]
        var visionModulePaths: Set<String> = []
        var skippedModulePaths: Set<String> = []
        var totalTensors = 0
        var totalQuantized = 0
        var totalBytes: Int64 = 0

        for (shardIdx, shardURL) in sourceShards.enumerated() {
            progressHandler?(shardIdx + 1, sourceShards.count, shardURL.lastPathComponent)
            let rawWeights = try MLX.loadArrays(url: shardURL)
            var outWeights: [String: MLXArray] = [:]

            for (rawKey, rawTensor) in rawWeights {
                if droppedPrefixes.contains(where: { rawKey.hasPrefix($0) }) {
                    continue
                }
                if rawKey.contains("position_ids") {
                    continue
                }
                let mappedKey = remapKey(rawKey, tiedWordEmbeddings: tiedWordEmbeddings)
                if tiedWordEmbeddings && mappedKey == "language_model.lm_head.weight" {
                    continue
                }

                var tensor = rawTensor
                if !sourceIsAlreadyMLX {
                    if mappedKey.contains("conv1d.weight") && tensor.dim(-1) != 1 && tensor.ndim == 3 {
                        tensor = tensor.movedAxis(source: 2, destination: 1)
                    }
                    if shouldShiftNorms &&
                        normSuffixes.contains(where: { mappedKey.hasSuffix($0) }) &&
                        tensor.ndim == 1 {
                        tensor = tensor + MLXArray(1, dtype: tensor.dtype)
                    }
                    if mappedKey.contains("patch_embed.proj.weight") &&
                        tensor.ndim == 5 && tensor.dim(-1) != visionInChannels {
                        tensor = tensor.transposed(0, 2, 3, 4, 1)
                    }
                }

                // Determine whether this tensor is a quantizable 2D language weight matrix.
                let isQuantizableCandidate =
                    mappedKey.hasSuffix(".weight") &&
                    tensor.ndim == 2 &&
                    !mappedKey.hasPrefix("vision_tower.") &&
                    !normSuffixes.contains(where: { mappedKey.hasSuffix($0) }) &&
                    quantProfile != .bf16

                if mappedKey.hasPrefix("vision_tower.") && mappedKey.hasSuffix(".weight") && tensor.ndim == 2 {
                    let modPath = String(mappedKey.dropLast(".weight".count))
                    visionModulePaths.insert(modPath)
                }

                if isQuantizableCandidate, let targetBits = bitsForWeight(key: mappedKey, profile: quantProfile) {
                    let modulePath = String(mappedKey.dropLast(".weight".count))
                    let inFeatures = tensor.dim(-1)
                    if inFeatures >= groupSize && inFeatures % groupSize == 0 {
                        let workTensor = tensor.dtype == .float32 ? tensor.asType(.bfloat16) : tensor
                        let (qWeight, scales, biases) = MLX.quantized(
                            workTensor,
                            groupSize: groupSize,
                            bits: targetBits,
                            mode: .affine
                        )
                        var toEval = [qWeight, scales]
                        if let biases { toEval.append(biases) }
                        MLX.eval(toEval)
                        let wKey = "\(modulePath).weight"
                        let sKey = "\(modulePath).scales"
                        let bKey = "\(modulePath).biases"
                        outWeights[wKey] = qWeight
                        outWeights[sKey] = scales
                        weightMap[wKey] = shardURL.lastPathComponent
                        weightMap[sKey] = shardURL.lastPathComponent
                        if let biases {
                            outWeights[bKey] = biases
                            weightMap[bKey] = shardURL.lastPathComponent
                            totalTensors += 3
                        } else {
                            totalTensors += 2
                        }
                        totalQuantized += 1
                        totalBytes += Int64(qWeight.nbytes + scales.nbytes + (biases?.nbytes ?? 0))
                        if targetBits != quantProfile.defaultBits {
                            layerQuantOverrides[modulePath] = [
                                "group_size": groupSize,
                                "bits": targetBits,
                            ]
                        }
                        continue
                    } else {
                        skippedModulePaths.insert(modulePath)
                    }
                }

                if !sourceIsAlreadyMLX && mappedKey.hasPrefix("vision_tower.") && tensor.dtype == .float32 {
                    tensor = tensor.asType(.bfloat16)
                }
                MLX.eval(tensor)
                outWeights[mappedKey] = tensor
                weightMap[mappedKey] = shardURL.lastPathComponent
                totalTensors += 1
                totalBytes += Int64(tensor.nbytes)
            }

            let dstShardURL = outputDir.appendingPathComponent(shardURL.lastPathComponent)
            try MLX.save(arrays: outWeights, metadata: ["format": "mlx"], url: dstShardURL)
            Memory.clearCache()
        }

        // Copy sidecar tokenizer / processor files.
        for fileName in ["tokenizer.json", "tokenizer_config.json", "preprocessor_config.json", "generation_config.json"] {
            let src = sourceDir.appendingPathComponent(fileName)
            let dst = outputDir.appendingPathComponent(fileName)
            if fm.fileExists(atPath: src.path) {
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
            }
        }

        // Write quantization block compatible with MLXLMCommon.BaseConfiguration.
        if let defaultBits = quantProfile.defaultBits {
            var quantDict: [String: Any] = [
                "group_size": groupSize,
                "bits": defaultBits,
            ]
            for path in visionModulePaths {
                quantDict[path] = false
            }
            for path in skippedModulePaths {
                quantDict[path] = false
            }
            for (path, spec) in layerQuantOverrides {
                quantDict[path] = spec
            }
            configJSON["quantization"] = quantDict
        } else {
            configJSON.removeValue(forKey: "quantization")
        }
        configJSON["lumine_quant_profile"] = quantProfile.rawValue

        let updatedConfigData = try JSONSerialization.data(
            withJSONObject: configJSON,
            options: [.prettyPrinted, .sortedKeys]
        )
        try updatedConfigData.write(to: outputDir.appendingPathComponent("config.json"), options: .atomic)

        if sourceShards.count > 1 {
            let indexObj: [String: Any] = [
                "metadata": ["total_size": totalBytes],
                "weight_map": weightMap,
            ]
            let indexData = try JSONSerialization.data(
                withJSONObject: indexObj,
                options: [.prettyPrinted, .sortedKeys]
            )
            try indexData.write(
                to: outputDir.appendingPathComponent("model.safetensors.index.json"),
                options: .atomic
            )
        }

        // Compile action_dfa.bin directly from tokenizer.json using Pure-Swift ActionDFA compiler.
        let vocabSize = ((configJSON["text_config"] as? [String: Any])?["vocab_size"] as? Int)
            ?? (configJSON["vocab_size"] as? Int)
        let tokenizer = try QwenByteLevelBPE.load(from: outputDir.appendingPathComponent("tokenizer.json"), configVocabSize: vocabSize)
        let dfa = try CompiledActionDFA.compile(from: tokenizer, vocabSize: tokenizer.vocabSize)
        let dfaURL = outputDir.appendingPathComponent("action_dfa.bin")
        try dfa.serialize().write(to: dfaURL, options: .atomic)

        let shaURL = try WeightDirectoryVerifier.writeWeightsSHA256Manifest(in: outputDir)
        return ConversionResult(
            outputDir: outputDir,
            shardCount: sourceShards.count,
            tensorCount: totalTensors,
            quantizedTensorCount: totalQuantized,
            quantProfile: quantProfile,
            actionDFAURL: dfaURL,
            weightsSHA256URL: shaURL
        )
    }

    private static func bitsForWeight(key: String, profile: QuantProfile) -> Int? {
        switch profile {
        case .bf16:
            return nil
        case .q6:
            return 6
        case .q8:
            return 8
        case .mixed46:
            let modulePath = String(key.dropLast(".weight".count))
            if highPrecisionSuffixes.contains(where: { modulePath.hasSuffix($0) }) {
                return 6
            }
            return 4
        }
    }

    private static func remapKey(_ key: String, tiedWordEmbeddings: Bool) -> String {
        var k = key
        if k.hasPrefix("model.visual.") {
            k = "vision_tower." + k.dropFirst("model.visual.".count)
        } else if k.hasPrefix("visual.") {
            k = "vision_tower." + k.dropFirst("visual.".count)
        } else if k.hasPrefix("model.language_model.") {
            k = "language_model.model." + k.dropFirst("model.language_model.".count)
        } else if k.hasPrefix("model.") && !k.hasPrefix("model.visual.") && !k.hasPrefix("model.language_model.") {
            k = "language_model." + k
        } else if k.hasPrefix("lm_head.") && !tiedWordEmbeddings {
            k = "language_model." + k
        }
        return k
    }

    private static func detectCheckpointConventions(shards: [URL]) -> (isMLX: Bool, shiftNorms: Bool) {
        var formatIsMLX = false
        var hasUnsanitizedConv1d = false
        for url in shards {
            if let (arrays, meta) = try? MLX.loadArraysAndMetadata(url: url) {
                if meta["format"]?.lowercased() == "mlx" {
                    formatIsMLX = true
                }
                for (k, v) in arrays where k.contains("conv1d.weight") {
                    if v.dim(-1) != 1 {
                        hasUnsanitizedConv1d = true
                    }
                    break
                }
                if formatIsMLX || hasUnsanitizedConv1d {
                    break
                }
            }
        }
        return (formatIsMLX, !formatIsMLX && hasUnsanitizedConv1d)
    }
}
