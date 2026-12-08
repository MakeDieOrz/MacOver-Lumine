// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import LumineSASHCore

@Suite("SASH Engine & Local Converter Real-MLX Integration Tests")
struct SASHEngineIntegrationTests {
    private func makeTestPNGDataURL(width: Int = 64, height: Int = 64, seedByte: UInt8 = 100) throws -> String {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4] = seedByte
            rgba[i * 4 + 1] = UInt8((i + Int(seedByte)) & 0xff)
            rgba[i * 4 + 2] = 64
            rgba[i * 4 + 3] = 255
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = CGDataProvider(data: Data(rgba) as CFData)!
        let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let data = CFDataCreateMutable(nil, 0)!
        let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return "data:image/png;base64," + (data as Data).base64EncodedString()
    }

    @Test("Tiny Qwen3.5-VL runs multi-turn SASH, sliding eviction, action_only 409, reset, and mixed_4_6 conversion")
    func endToEndTinyModelAndConverter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ml-sash-e2e-\(UUID().uuidString)")
        let bf16Dir = root.appendingPathComponent("tiny-bf16")
        let q46Dir = root.appendingPathComponent("tiny-mixed_4_6")
        defer { try? FileManager.default.removeItem(at: root) }

        let verified = try TinyTestModelBuilder.generate(at: bf16Dir)
        let imgA = try makeTestPNGDataURL(seedByte: 40)
        let imgB = try makeTestPNGDataURL(seedByte: 180)
        let sysPrompt = "You are testing MacOver-Lumine.<instruction>Hold W</instruction>"

        // Run Instant-mode engine with tiny window (action_window_frames = 2) to exercise sliding eviction.
        let engine = try SASHEngine(
            verifiedDir: verified,
            config: SASHEngine.Configuration(
                reasoning: false,
                actionWindowFrames: 2,
                maxLen: 2048,
                prefillChunkSize: 64
            )
        )

        let turn1 = try engine.runChatCompletion(
            systemPrompt: sysPrompt,
            imageDataURL: imgA,
            maxTokens: 16,
            temperature: 0.0,
            actionOnly: true
        )
        #expect(turn1.replyText.hasPrefix(SpecialTokens.actionStart))
        #expect(turn1.decoderPolicy != nil)
        #expect(engine.healthSnapshot().cachedTurns == 1)

        let turn2 = try engine.runChatCompletion(
            systemPrompt: sysPrompt,
            imageDataURL: imgB,
            maxTokens: 16,
            temperature: 0.0,
            actionOnly: true
        )
        #expect(turn2.replyText.hasPrefix(SpecialTokens.actionStart))
        #expect(engine.healthSnapshot().cachedTurns == 2)

        // Turn 3 must trigger sliding eviction of turn 1 while preserving system prefix.
        let turn3 = try engine.runChatCompletion(
            systemPrompt: sysPrompt,
            imageDataURL: imgA,
            maxTokens: 16,
            temperature: 0.0,
            actionOnly: true
        )
        #expect(turn3.evictedTurns == 1)
        #expect(engine.healthSnapshot().cachedTurns == 2)

        // Changing system prompt triggers system_prompt_changed full wipe.
        let turn4 = try engine.runChatCompletion(
            systemPrompt: "Changed system prompt<instruction>Stop</instruction>",
            imageDataURL: imgB,
            maxTokens: 16,
            temperature: 0.0,
            actionOnly: false
        )
        #expect(turn4.resetTrigger == "system_prompt_changed")
        #expect(engine.healthSnapshot().cachedTurns == 1)

        engine.reset()
        #expect(engine.healthSnapshot().cachedTurns == 0)
        #expect(engine.healthSnapshot().reqPos == 0)

        // Convert BF16 tiny checkpoint to mixed_4_6 via Pure-Swift LocalMLXConverter and run quantized inference!
        let convResult = try LocalMLXConverter.convert(
            sourceDir: bf16Dir,
            outputDir: q46Dir,
            quantProfileRaw: "mixed_4_6"
        )
        #expect(convResult.quantizedTensorCount > 0)
        let verifiedQuant = try WeightDirectoryVerifier.verify(modelDirPath: q46Dir.path)
        #expect(verifiedQuant.quantLabel == "mixed_4_6")

        let quantEngine = try SASHEngine(
            verifiedDir: verifiedQuant,
            config: SASHEngine.Configuration(reasoning: true, actionWindowFrames: 4, prefillChunkSize: 64)
        )
        let qTurn = try quantEngine.runChatCompletion(
            systemPrompt: sysPrompt,
            imageDataURL: imgA,
            maxTokens: 12,
            temperature: 0.0,
            actionOnly: true,
            includeReasoningContext: true
        )
        #expect(qTurn.replyText.hasPrefix(SpecialTokens.actionStart))
        #expect(qTurn.reasoningContext != nil)
    }

    @Test("RAM-tier auto resolution and q6 / q8 / bf16 local conversions")
    func ramTierAutoResolutionAndQuantProfiles() throws {
        let gib = UInt64(1024 * 1024 * 1024)
        #expect(try LocalMLXConverter.QuantProfile.resolve("auto", physicalMemoryBytes: 64 * gib) == .q8)
        #expect(try LocalMLXConverter.QuantProfile.resolve("auto", physicalMemoryBytes: 32 * gib) == .q6)
        #expect(try LocalMLXConverter.QuantProfile.resolve("auto", physicalMemoryBytes: 24 * gib) == .mixed46)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ml-quant-tiers-\(UUID().uuidString)")
        let srcDir = root.appendingPathComponent("tiny-src")
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try TinyTestModelBuilder.generate(at: srcDir)
        let img = try makeTestPNGDataURL(seedByte: 77)
        let sysPrompt = "RAM tier check.<instruction>Move</instruction>"

        for (rawProfile, expectedLabel, simRAM) in [
            ("auto", "q6", 32 * gib),
            ("q8", "q8", 64 * gib),
            ("bf16", "bf16", 64 * gib),
        ] {
            let dstDir = root.appendingPathComponent("out-\(expectedLabel)")
            let res = try LocalMLXConverter.convert(
                sourceDir: srcDir,
                outputDir: dstDir,
                quantProfileRaw: rawProfile,
                physicalMemoryBytes: simRAM
            )
            #expect(res.quantProfile.rawValue == expectedLabel)
            #expect(res.verifiedFileCount >= 5)

            let verified = try WeightDirectoryVerifier.verify(modelDirPath: dstDir.path)
            #expect(verified.quantLabel == expectedLabel)

            let engine = try SASHEngine(
                verifiedDir: verified,
                config: SASHEngine.Configuration(reasoning: false, actionWindowFrames: 2, prefillChunkSize: 64)
            )
            let turn = try engine.runChatCompletion(
                systemPrompt: sysPrompt,
                imageDataURL: img,
                maxTokens: 8,
                temperature: 0.0,
                actionOnly: true
            )
            #expect(turn.replyText.hasPrefix(SpecialTokens.actionStart))
        }
    }

    @Test("Source manifest verification, tamper rejection, and safe source cleanup")
    func sourceManifestVerificationAndSafeCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ml-src-cleanup-\(UUID().uuidString)")
        let srcAfter = root.appendingPathComponent("src-after")
        let dstAfter = root.appendingPathComponent("dst-after")
        let srcPerShard = root.appendingPathComponent("src-pershard")
        let dstPerShard = root.appendingPathComponent("dst-pershard")
        let srcTampered = root.appendingPathComponent("src-tampered")
        let dstTampered = root.appendingPathComponent("dst-tampered")
        let manifestURL = root.appendingPathComponent("source-manifest.json")
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try TinyTestModelBuilder.generate(at: srcAfter)
        try FileManager.default.copyItem(at: srcAfter, to: srcPerShard)
        try FileManager.default.copyItem(at: srcAfter, to: srcTampered)
        let shardURL = srcAfter.appendingPathComponent("model.safetensors")
        let shardHash = try WeightDirectoryVerifier.computeSHA256NoFollow(fileURL: shardURL)
        let shardSize = (try FileManager.default.attributesOfItem(atPath: shardURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let dfaHash = try WeightDirectoryVerifier.computeSHA256NoFollow(fileURL: srcAfter.appendingPathComponent("action_dfa.bin"))

        let manifestEntry = [
            LocalMLXConverter.SourceManifestEntry(
                modelId: "LumineResearch/TinyTest",
                revision: String(repeating: "a", count: 40),
                quant: "bf16",
                actionDfaSha256: dfaHash,
                shards: [
                    LocalMLXConverter.SourceShardSpec(path: "model.safetensors", sha256: shardHash, size: shardSize)
                ]
            )
        ]
        try JSONEncoder().encode(manifestEntry).write(to: manifestURL)

        // Unsafe same-directory cleanup must fail fast before mutating files.
        #expect(throws: LocalMLXConverter.ConverterError.self) {
            _ = try LocalMLXConverter.convert(
                sourceDir: srcAfter,
                outputDir: srcAfter,
                quantProfileRaw: "q6",
                deleteSourceMode: .afterVerify
            )
        }
        #expect(throws: LocalMLXConverter.ConverterError.self) {
            _ = try LocalMLXConverter.convert(
                sourceDir: srcAfter,
                outputDir: srcAfter.appendingPathComponent("nested-dst"),
                quantProfileRaw: "q6",
                deleteSourceMode: .perShard
            )
        }

        // Valid verified conversion + afterVerify deletes source cleanly.
        let afterRes = try LocalMLXConverter.convert(
            sourceDir: srcAfter,
            outputDir: dstAfter,
            quantProfileRaw: "q6",
            sourceManifestURL: manifestURL,
            modelID: "LumineResearch/TinyTest",
            deleteSourceMode: .afterVerify
        )
        #expect(afterRes.deletedSource)
        #expect(!FileManager.default.fileExists(atPath: srcAfter.path))
        let verifiedOut = try WeightDirectoryVerifier.verify(modelDirPath: dstAfter.path)
        #expect(verifiedOut.quantLabel == "q6")

        // Verify perShard cleanup on identical validated copy.
        let perShardRes = try LocalMLXConverter.convert(
            sourceDir: srcPerShard,
            outputDir: dstPerShard,
            quantProfileRaw: "q8",
            sourceManifestURL: manifestURL,
            modelID: "LumineResearch/TinyTest",
            deleteSourceMode: .perShard
        )
        #expect(perShardRes.deletedSource)
        #expect(!FileManager.default.fileExists(atPath: srcPerShard.path))
        #expect(try WeightDirectoryVerifier.verify(modelDirPath: dstPerShard.path).quantLabel == "q8")

        // Tamper 1 byte in source shard -> sourceVerificationFailed before conversion.
        let tamperedShard = srcTampered.appendingPathComponent("model.safetensors")
        var data = try Data(contentsOf: tamperedShard)
        data[data.count - 1] ^= 0xff
        try data.write(to: tamperedShard)

        #expect(throws: LocalMLXConverter.ConverterError.self) {
            _ = try LocalMLXConverter.convert(
                sourceDir: srcTampered,
                outputDir: dstTampered,
                quantProfileRaw: "q6",
                sourceManifestURL: manifestURL,
                modelID: "LumineResearch/TinyTest"
            )
        }
        #expect(!FileManager.default.fileExists(atPath: dstTampered.path))
    }
}
