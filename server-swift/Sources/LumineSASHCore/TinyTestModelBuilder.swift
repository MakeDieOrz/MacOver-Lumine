// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import MLXVLM

/// Generates a minimal, architecturally faithful Qwen3.5-VL checkpoint (3 GDN + 1 Full Attention
/// layers + 2-layer ViT + ByteLevel BPE `tokenizer.json` + compiled `action_dfa.bin` +
/// `weights.sha256`) that runs real Metal GPU forward passes within < 20 MB on an 8 GB Mac.
public enum TinyTestModelBuilder {
    public struct Spec: Sendable {
        public let hiddenSize: Int
        public let hiddenLayers: Int
        public let attentionHeads: Int
        public let kvHeads: Int
        public let headDim: Int
        public let linearNumKeyHeads: Int
        public let linearNumValueHeads: Int
        public let linearKeyHeadDim: Int
        public let linearValueHeadDim: Int
        public let intermediateSize: Int
        public let visionDepth: Int
        public let visionHiddenSize: Int
        public let visionHeads: Int
        public let visionIntermediateSize: Int
        public let visionPositionEmbeddings: Int

        public static let tiny8GB = Spec(
            hiddenSize: 64,
            hiddenLayers: 4,
            attentionHeads: 2,
            kvHeads: 2,
            headDim: 32,
            linearNumKeyHeads: 2,
            linearNumValueHeads: 4,
            linearKeyHeadDim: 16,
            linearValueHeadDim: 16,
            intermediateSize: 128,
            visionDepth: 2,
            visionHiddenSize: 64,
            visionHeads: 2,
            visionIntermediateSize: 128,
            visionPositionEmbeddings: 256
        )
    }

    public static func generate(
        at outputDir: URL,
        spec: Spec = .tiny8GB
    ) throws -> VerifiedModelDirectory {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputDir.path) {
            try fm.removeItem(at: outputDir)
        }
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // 1. Build compact valid ByteLevel BPE tokenizer containing printable ASCII + Lumine2 special tokens.
        let tokenizerBuild = try buildTinyTokenizerJSON()
        try tokenizerBuild.jsonData.write(
            to: outputDir.appendingPathComponent("tokenizer.json"),
            options: .atomic
        )

        // Round vocabSize to a multiple of 64 for clean 4/6-bit group-64 quantization tests.
        let paddedVocab = ((tokenizerBuild.vocabSize + 63) / 64) * 64

        // 2. Write preprocessor_config.json matching HF Lumine2 schema (with smaller max_pixels for tiny ViT position embeds).
        let preprocObj: [String: Any] = [
            "patch_size": 16,
            "temporal_patch_size": 2,
            "merge_size": 2,
            "image_mean": [0.5, 0.5, 0.5],
            "image_std": [0.5, 0.5, 0.5],
            "min_pixels": 16 * 32 * 32,
            "max_pixels": 64 * 32 * 32,
            "processor_class": "Qwen3VLProcessor",
            "image_processor_type": "Qwen2VLImageProcessorFast",
        ]
        try JSONSerialization.data(withJSONObject: preprocObj, options: [.prettyPrinted, .sortedKeys])
            .write(to: outputDir.appendingPathComponent("preprocessor_config.json"), options: .atomic)

        // 3. Write config.json decodable directly by MLXVLM.Qwen35Configuration.
        let layerTypes: [String] = (0..<spec.hiddenLayers).map { idx in
            (idx + 1) % 4 == 0 ? "full_attention" : "linear_attention"
        }
        let configObj: [String: Any] = [
            "architectures": ["Qwen3_5ForConditionalGeneration"],
            "model_type": "qwen3_5",
            "dtype": "bfloat16",
            "hidden_size": spec.hiddenSize,
            "image_token_id": tokenizerBuild.imagePadID,
            "vision_start_token_id": tokenizerBuild.visionStartID,
            "vision_end_token_id": tokenizerBuild.visionEndID,
            "video_token_id": tokenizerBuild.videoPadID,
            "tie_word_embeddings": false,
            "lumine_tiny_test_vocab": true,
            "lumine_quant_profile": "bf16",
            "text_config": [
                "model_type": "qwen3_5_text",
                "hidden_size": spec.hiddenSize,
                "num_hidden_layers": spec.hiddenLayers,
                "intermediate_size": spec.intermediateSize,
                "num_attention_heads": spec.attentionHeads,
                "num_key_value_heads": spec.kvHeads,
                "head_dim": spec.headDim,
                "linear_num_key_heads": spec.linearNumKeyHeads,
                "linear_num_value_heads": spec.linearNumValueHeads,
                "linear_key_head_dim": spec.linearKeyHeadDim,
                "linear_value_head_dim": spec.linearValueHeadDim,
                "linear_conv_kernel_dim": 4,
                "rms_norm_eps": 1e-6,
                "vocab_size": paddedVocab,
                "partial_rotary_factor": 0.5,
                "full_attention_interval": 4,
                "layer_types": layerTypes,
                "max_position_embeddings": 4096,
                "tie_word_embeddings": false,
                "attention_bias": false,
                "rope_parameters": [
                    "mrope_interleaved": true,
                    "mrope_section": [3, 3, 2],
                    "partial_rotary_factor": 0.5,
                    "rope_theta": 10_000_000.0,
                    "rope_type": "default",
                ],
            ],
            "vision_config": [
                "model_type": "qwen3_5_vision",
                "depth": spec.visionDepth,
                "hidden_size": spec.visionHiddenSize,
                "intermediate_size": spec.visionIntermediateSize,
                "out_hidden_size": spec.hiddenSize,
                "num_heads": spec.visionHeads,
                "in_channels": 3,
                "patch_size": 16,
                "spatial_merge_size": 2,
                "temporal_patch_size": 2,
                "num_position_embeddings": spec.visionPositionEmbeddings,
                "hidden_act": "gelu_pytorch_tanh",
                "deepstack_visual_indexes": [],
            ],
        ]
        let configData = try JSONSerialization.data(withJSONObject: configObj, options: [.prettyPrinted, .sortedKeys])
        try configData.write(to: outputDir.appendingPathComponent("config.json"), options: .atomic)

        // 4. Instantiate live Qwen35 module and export clean BF16 safetensors weights.
        let qwenConfig = try JSONDecoder().decode(Qwen35Configuration.self, from: configData)
        let model = Qwen35(qwenConfig)
        let rawFlat = model.parameters().flattened()
        var bf16Arrays: [String: MLXArray] = [:]
        bf16Arrays.reserveCapacity(rawFlat.count)
        for (key, value) in rawFlat {
            let scaled: MLXArray
            if value.dtype == .float32 || value.dtype == .float16 || value.dtype == .bfloat16 {
                scaled = value.asType(.bfloat16)
            } else {
                scaled = value
            }
            bf16Arrays[key] = scaled
        }
        MLX.eval(Array(bf16Arrays.values))
        try MLX.save(
            arrays: bf16Arrays,
            metadata: ["format": "mlx"],
            url: outputDir.appendingPathComponent("model.safetensors")
        )

        // 5. Compile deterministic ActionDFA and write weights.sha256.
        let bpe = try QwenByteLevelBPE.load(from: tokenizerBuild.jsonData, configVocabSize: paddedVocab)
        let dfa = try CompiledActionDFA.compile(from: bpe, vocabSize: paddedVocab)
        try dfa.serialize().write(to: outputDir.appendingPathComponent("action_dfa.bin"), options: .atomic)
        _ = try WeightDirectoryVerifier.writeWeightsSHA256Manifest(in: outputDir)

        return try WeightDirectoryVerifier.verify(modelDirPath: outputDir.path)
    }

    private struct TinyTokenizerBuild {
        let jsonData: Data
        let vocabSize: Int
        let imagePadID: Int
        let videoPadID: Int
        let visionStartID: Int
        let visionEndID: Int
    }

    private static func buildTinyTokenizerJSON() throws -> TinyTokenizerBuild {
        // Exact GPT-2 ByteLevel alphabet for all 256 byte values so any UTF-8 text encodes cleanly.
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var extra = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + extra)
            extra += 1
        }
        var byteMap: [UInt8: String] = [:]
        for (b, c) in zip(bs, cs) {
            byteMap[UInt8(b)] = String(UnicodeScalar(c)!)
        }

        var vocab: [String: Int] = [:]
        var nextID = 0
        for b in 0..<256 {
            let key = byteMap[UInt8(b)]!
            vocab[key] = nextID
            nextID += 1
        }

        // Add common multi-byte action key tokens ("Shift", "Space", "<->", "0") merges for realistic trie testing.
        var merges: [String] = []
        func addMergeWord(_ word: String) {
            let bytes = Array(word.utf8)
            guard bytes.count >= 2 else { return }
            var cur = byteMap[bytes[0]]!
            for b in bytes.dropFirst() {
                let rhs = byteMap[b]!
                let merged = cur + rhs
                if vocab[merged] == nil {
                    merges.append("\(cur) \(rhs)")
                    vocab[merged] = nextID
                    nextID += 1
                }
                cur = merged
            }
        }
        for key in ["Shift", "Space", "Enter", "Esc", "Tab", "LB", "RB", "Ctrl", "Alt"] {
            addMergeWord(key)
        }

        let specialList = [
            "<|endoftext|>",
            SpecialTokens.imStart,
            SpecialTokens.imEnd,
            SpecialTokens.visionStart,
            SpecialTokens.visionEnd,
            SpecialTokens.imagePad,
            "<|video_pad|>",
            SpecialTokens.thinkStart,
            SpecialTokens.thinkEnd,
            SpecialTokens.actionStart,
            SpecialTokens.actionEnd,
            SpecialTokens.actionSep,
            SpecialTokens.thoughtStart,
            SpecialTokens.thoughtEnd,
        ]
        var addedTokens: [[String: Any]] = []
        var specialIDs: [String: Int] = [:]
        for tok in specialList {
            let id = nextID
            nextID += 1
            specialIDs[tok] = id
            addedTokens.append([
                "id": id,
                "content": tok,
                "lstrip": false,
                "normalized": false,
                "rstrip": false,
                "single_word": false,
                "special": true,
            ])
        }

        let root: [String: Any] = [
            "version": "1.0",
            "added_tokens": addedTokens,
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": merges,
            ],
            "decoder": [
                "type": "ByteLevel",
                "add_prefix_space": false,
                "trim_offsets": true,
                "use_regex": true,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        return TinyTokenizerBuild(
            jsonData: data,
            vocabSize: nextID,
            imagePadID: specialIDs[SpecialTokens.imagePad]!,
            videoPadID: specialIDs["<|video_pad|>"]!,
            visionStartID: specialIDs[SpecialTokens.visionStart]!,
            visionEndID: specialIDs[SpecialTokens.visionEnd]!
        )
    }
}
