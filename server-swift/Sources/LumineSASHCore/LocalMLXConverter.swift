// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM

/// Pure-Swift shard-by-shard streaming weight converter (`ML-ADR-0006` / `ML-ADR-0008`).
///
/// Converts a HuggingFace BF16/FP16 `Lumine2` / `Qwen3.5-VL` directory into an MLX-ready
/// checkpoint on disk reading only **one `.safetensors` shard at a time** (with header-only
/// pre-scan so peak RAM stays ~2–4 GB even for 9.65B shards), keeping `vision_tower` in BF16,
/// protecting `lm_head` + GDN projections (`in_proj_qkv`, `in_proj_z`, `in_proj_a`, `in_proj_b`,
/// `out_proj`), compiling `action_dfa.bin`, writing `weights.sha256`, and verifying the output.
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

        /// Automatically selects the highest-fidelity MLX profile suited for the host RAM tier:
        /// - >= 48 GiB (e.g. 64 GB Mac): `q8`
        /// - >= 30 GiB (e.g. 32–36 GB Mac): `q6`
        /// - < 30 GiB (e.g. 24 GB Mac): `mixed_4_6`
        public static func recommended(
            physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
        ) -> QuantProfile {
            let gib = UInt64(1024 * 1024 * 1024)
            if physicalMemoryBytes >= 48 * gib {
                return .q8
            } else if physicalMemoryBytes >= 30 * gib {
                return .q6
            } else {
                return .mixed46
            }
        }

        public static func resolve(
            _ raw: String,
            physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
        ) throws -> QuantProfile {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "auto" {
                return recommended(physicalMemoryBytes: physicalMemoryBytes)
            }
            guard let profile = QuantProfile(rawValue: normalized) else {
                throw ConverterError.unsupportedQuantProfile(raw)
            }
            return profile
        }
    }

    public enum SourceCleanupMode: String, Sendable {
        case none
        case afterVerify
        case perShard
    }

    public struct SourceShardSpec: Codable, Sendable, Equatable {
        public let path: String
        public let sha256: String
        public let size: UInt64

        public init(path: String, sha256: String, size: UInt64) {
            self.path = path
            self.sha256 = sha256
            self.size = size
        }
    }

    public struct SourceManifestEntry: Codable, Sendable, Equatable {
        public let modelId: String
        public let sourceRepo: String?
        public let revision: String
        public let quant: String?
        public let dirName: String?
        public let minMemoryGB: Int?
        public let actionDfaSha256: String?
        public let shards: [SourceShardSpec]

        public init(
            modelId: String,
            sourceRepo: String? = nil,
            revision: String,
            quant: String? = nil,
            dirName: String? = nil,
            minMemoryGB: Int? = nil,
            actionDfaSha256: String? = nil,
            shards: [SourceShardSpec]
        ) {
            self.modelId = modelId
            self.sourceRepo = sourceRepo
            self.revision = revision
            self.quant = quant
            self.dirName = dirName
            self.minMemoryGB = minMemoryGB
            self.actionDfaSha256 = actionDfaSha256
            self.shards = shards
        }
    }

    private struct IndexWeightsWrapper: Codable {
        let weights: [SourceManifestEntry]?
    }

    public struct ConversionResult: Sendable {
        public let outputDir: URL
        public let shardCount: Int
        public let tensorCount: Int
        public let quantizedTensorCount: Int
        public let outputBytes: Int64
        public let quantProfile: QuantProfile
        public let actionDFAURL: URL
        public let actionDFASHA256: String
        public let weightsSHA256URL: URL
        public let verifiedFileCount: Int
        public let deletedSource: Bool
    }

    public enum ConverterError: Error, LocalizedError, Sendable {
        case missingSourceFile(String)
        case invalidConfig(String)
        case unsupportedQuantProfile(String)
        case sourceVerificationFailed(String)
        case unsafeCleanupPath(String)
        case actionDFADigestMismatch(expected: String, actual: String)

        public var errorDescription: String? {
            switch self {
            case .missingSourceFile(let f):
                return "Source checkpoint missing required file: \(f)"
            case .invalidConfig(let msg):
                return "Invalid checkpoint config.json: \(msg)"
            case .unsupportedQuantProfile(let p):
                return "Unsupported quant profile '\(p)' (expected auto, mixed_4_6, q6, q8, bf16)"
            case .sourceVerificationFailed(let msg):
                return "Source checkpoint verification failed: \(msg)"
            case .unsafeCleanupPath(let msg):
                return "Refusing unsafe source cleanup path: \(msg)"
            case .actionDFADigestMismatch(let expected, let actual):
                return "Compiled action_dfa.bin SHA-256 mismatch: expected \(expected), got \(actual)"
            }
        }
    }

    /// Key suffixes whose linear projections retain 6-bit precision under `mixed_4_6`.
    private static let highPrecisionSuffixes: [String] = [
        "lm_head",
        "linear_attn.in_proj_qkv",
        "linear_attn.in_proj_z",
        "linear_attn.in_proj_a",
        "linear_attn.in_proj_b",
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

    public static func verifySourceManifest(
        manifestURL: URL,
        modelID: String?,
        sourceDir: URL
    ) throws -> SourceManifestEntry {
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw ConverterError.sourceVerificationFailed("Failed to read source manifest '\(manifestURL.path)': \(error.localizedDescription)")
        }

        let decoder = JSONDecoder()
        let entries: [SourceManifestEntry]
        if let arr = try? decoder.decode([SourceManifestEntry].self, from: data) {
            entries = arr
        } else if let wrapper = try? decoder.decode(IndexWeightsWrapper.self, from: data),
                  let w = wrapper.weights {
            entries = w
        } else if let single = try? decoder.decode(SourceManifestEntry.self, from: data) {
            entries = [single]
        } else {
            throw ConverterError.sourceVerificationFailed("Manifest '\(manifestURL.path)' is not a valid weights manifest or index.json")
        }

        guard !entries.isEmpty else {
            throw ConverterError.sourceVerificationFailed("Manifest '\(manifestURL.path)' contains no weight entries")
        }

        let selected: SourceManifestEntry
        if let modelID, !modelID.isEmpty {
            if let exact = entries.first(where: { $0.modelId == modelID }) {
                selected = exact
            } else if let ci = entries.first(where: { $0.modelId.caseInsensitiveCompare(modelID) == .orderedSame }) {
                selected = ci
            } else {
                throw ConverterError.sourceVerificationFailed("Model ID '\(modelID)' not found in '\(manifestURL.path)'")
            }
        } else if entries.count == 1 {
            selected = entries[0]
        } else {
            throw ConverterError.sourceVerificationFailed("Multiple model entries in '\(manifestURL.path)'; specify --model-id")
        }

        let cleanSourceRoot = sourceDir.standardizedFileURL.resolvingSymlinksInPath().path
        for shard in selected.shards {
            let cleanRel = try sanitizeRelativePath(shard.path)
            let fileURL = sourceDir.appendingPathComponent(cleanRel).standardizedFileURL
            let resolvedPath = fileURL.resolvingSymlinksInPath().path
            guard resolvedPath == cleanSourceRoot + "/" + cleanRel || resolvedPath.hasPrefix(cleanSourceRoot + "/") else {
                throw ConverterError.sourceVerificationFailed("Shard path escapes source directory: '\(shard.path)'")
            }

            var st = stat()
            guard Darwin.lstat(fileURL.path, &st) == 0 else {
                throw ConverterError.sourceVerificationFailed("Missing source file '\(cleanRel)'")
            }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw ConverterError.sourceVerificationFailed("Symlink rejected in source directory: '\(cleanRel)'")
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw ConverterError.sourceVerificationFailed("Non-regular file in source directory: '\(cleanRel)'")
            }
            let actualSize = UInt64(max(0, st.st_size))
            guard actualSize == shard.size else {
                throw ConverterError.sourceVerificationFailed(
                    "Size mismatch for '\(cleanRel)': expected \(shard.size), got \(actualSize)"
                )
            }

            let actualSHA = try WeightDirectoryVerifier.computeSHA256NoFollow(fileURL: fileURL)
            let expectedSHA = shard.sha256.lowercased()
            guard actualSHA == expectedSHA else {
                throw ConverterError.sourceVerificationFailed(
                    "SHA-256 mismatch for '\(cleanRel)': expected \(expectedSHA), got \(actualSHA)"
                )
            }
        }
        return selected
    }

    public static func convert(
        sourceDir: URL,
        outputDir: URL,
        quantProfileRaw: String = "auto",
        groupSize: Int = 64,
        sourceManifestURL: URL? = nil,
        modelID: String? = nil,
        deleteSourceMode: SourceCleanupMode = .none,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        progressHandler: (@Sendable (Int, Int, String) -> Void)? = nil
    ) throws -> ConversionResult {
        let quantProfile = try QuantProfile.resolve(quantProfileRaw, physicalMemoryBytes: physicalMemoryBytes)

        if deleteSourceMode != .none {
            let srcResolved = sourceDir.standardizedFileURL.resolvingSymlinksInPath().path
            let dstResolved = outputDir.standardizedFileURL.resolvingSymlinksInPath().path
            if srcResolved == dstResolved ||
                dstResolved.hasPrefix(srcResolved + "/") ||
                srcResolved.hasPrefix(dstResolved + "/") {
                throw ConverterError.unsafeCleanupPath(
                    "source ('\(srcResolved)') and output ('\(dstResolved)') must be distinct non-nested directories when deleting source"
                )
            }
        }

        let fm = FileManager.default
        var verifiedEntry: SourceManifestEntry?
        if let sourceManifestURL {
            verifiedEntry = try verifySourceManifest(
                manifestURL: sourceManifestURL,
                modelID: modelID,
                sourceDir: sourceDir
            )
        }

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

        // Header-only pre-scan (<1 ms, <100 KB RAM) to detect conv1d / MLX conventions.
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

            if deleteSourceMode == .perShard {
                try fm.removeItem(at: shardURL)
            }
        }

        // Copy sidecar tokenizer / processor / chat template files.
        for fileName in [
            "tokenizer.json",
            "tokenizer_config.json",
            "preprocessor_config.json",
            "processor_config.json",
            "generation_config.json",
            "chat_template.jinja",
        ] {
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
        if let verifiedEntry {
            configJSON["lumine_source_model"] = verifiedEntry.modelId
            configJSON["lumine_source_revision"] = verifiedEntry.revision
        }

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

        let actionDFASHA256 = try WeightDirectoryVerifier.computeSHA256NoFollow(fileURL: dfaURL)
        if let expectedDFA = verifiedEntry?.actionDfaSha256?.lowercased(),
           expectedDFA != actionDFASHA256 {
            throw ConverterError.actionDFADigestMismatch(expected: expectedDFA, actual: actionDFASHA256)
        }

        let shaURL = try WeightDirectoryVerifier.writeWeightsSHA256Manifest(in: outputDir)
        let verifiedOut = try WeightDirectoryVerifier.verify(modelDirPath: outputDir.path)

        var deletedSource = false
        if deleteSourceMode == .afterVerify || deleteSourceMode == .perShard {
            try fm.removeItem(at: sourceDir)
            deletedSource = true
        }

        return ConversionResult(
            outputDir: outputDir,
            shardCount: sourceShards.count,
            tensorCount: totalTensors,
            quantizedTensorCount: totalQuantized,
            outputBytes: totalBytes,
            quantProfile: quantProfile,
            actionDFAURL: dfaURL,
            actionDFASHA256: actionDFASHA256,
            weightsSHA256URL: shaURL,
            verifiedFileCount: verifiedOut.verifiedFileCount,
            deletedSource: deletedSource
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

    /// Reads ONLY the 8-byte length prefix + JSON header of each `.safetensors` file (zero tensor allocation).
    private static func detectCheckpointConventions(shards: [URL]) -> (isMLX: Bool, shiftNorms: Bool) {
        var formatIsMLX = false
        var hasUnsanitizedConv1d = false
        for url in shards {
            guard let header = readSafetensorsHeader(url: url) else {
                continue
            }
            if let meta = header["__metadata__"] as? [String: Any],
               let fmt = meta["format"] as? String,
               fmt.lowercased() == "mlx" {
                formatIsMLX = true
            }
            for (k, rawVal) in header where k != "__metadata__" && k.contains("conv1d.weight") {
                if let info = rawVal as? [String: Any],
                   let shape = info["shape"] as? [Int],
                   shape.last != 1 {
                    hasUnsanitizedConv1d = true
                }
                break
            }
            if formatIsMLX || hasUnsanitizedConv1d {
                break
            }
        }
        return (formatIsMLX, !formatIsMLX && hasUnsanitizedConv1d)
    }

    private static func readSafetensorsHeader(url: URL) -> [String: Any]? {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? fh.close() }
        guard let lenData = try? fh.read(upToCount: 8), lenData.count == 8 else {
            return nil
        }
        var headerLen: UInt64 = 0
        for i in 0..<8 {
            headerLen |= UInt64(lenData[i]) << UInt64(i * 8)
        }
        guard headerLen > 0, headerLen <= 64 * 1024 * 1024 else {
            return nil
        }
        guard let headerData = try? fh.read(upToCount: Int(headerLen)),
              headerData.count == Int(headerLen),
              let json = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func sanitizeRelativePath(_ rel: String) throws -> String {
        let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw ConverterError.sourceVerificationFailed("Unsafe shard path '\(rel)'")
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("") || segments.contains(".") || segments.contains("..") {
            throw ConverterError.sourceVerificationFailed("Unsafe shard path segments in '\(rel)'")
        }
        return trimmed
    }
}
