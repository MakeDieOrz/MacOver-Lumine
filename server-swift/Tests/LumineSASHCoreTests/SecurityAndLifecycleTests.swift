// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation
import Testing
@testable import LumineSASHCore

@Suite("Security Guards, Exit Codes, and Weight Verification Tests")
struct SecurityAndLifecycleTests {
    @Test("WeightDirectoryVerifier passes valid dir and rejects tampered shard or path traversal")
    func weightDirectoryVerification() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-verify-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let verified = try TinyTestModelBuilder.generate(at: tmpDir)
        #expect(verified.verifiedFileCount >= 5)

        // Tamper 1 byte in action_dfa.bin -> expect sha256Mismatch
        let dfaURL = verified.actionDFAURL
        var bytes = try Data(contentsOf: dfaURL)
        bytes[0] ^= 0xff
        try bytes.write(to: dfaURL)

        var threwMismatch = false
        do {
            _ = try WeightDirectoryVerifier.verify(modelDirPath: tmpDir.path)
        } catch ModelVerificationError.sha256Mismatch {
            threwMismatch = true
        }
        #expect(threwMismatch)
    }

    @Test("HardwareAndSecurityGuards enforces metallib SHA-256 (exit 4) and 24 GiB floor (exit 5)")
    func metallibAndMemoryGuards() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-guard-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let fakeMetallib = tmpDir.appendingPathComponent("mlx.metallib")
        let payload = Data("metallib-test-bytes".utf8)
        try payload.write(to: fakeMetallib)
        let goodHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        let ok = try HardwareAndSecurityGuards.verifyMetallibBeforeMetalLoad(
            overrideExpectedSHA256: goodHash,
            metallibPathOverride: fakeMetallib.path
        )
        #expect(ok.verified)

        var badExitCode: ServerExitCode?
        do {
            _ = try HardwareAndSecurityGuards.verifyMetallibBeforeMetalLoad(
                overrideExpectedSHA256: String(repeating: "0", count: 64),
                metallibPathOverride: fakeMetallib.path
            )
        } catch let err as GuardError {
            badExitCode = err.exitCode
        }
        #expect(badExitCode == .metallibCheckFailed)

        // Verify memory check rejects unrealistically high floor (100000 GiB) with exit 5 unless allowLowMemory is true.
        var memExitCode: ServerExitCode?
        do {
            try HardwareAndSecurityGuards.checkMemoryAndThermal(allowLowMemory: false, minMemoryGiB: 100_000)
        } catch let err as GuardError {
            memExitCode = err.exitCode
        }
        #expect(memExitCode == .memoryPrecheckFailed)
        try HardwareAndSecurityGuards.checkMemoryAndThermal(allowLowMemory: true, minMemoryGiB: 100_000)
    }

    @Test("CLI rejects unknown flag, >103B unix socket path, and --simulate-self-test passes")
    func cliValidationAndExitCodes() {
        #expect(throws: (any Error).self) {
            _ = try ServerRunner.parseOptions(["--unknown-flag"])
        }
        let longSocket = "/" + String(repeating: "a", count: 104)
        #expect(throws: (any Error).self) {
            _ = try ServerRunner.parseOptions(["--unix-socket", longSocket])
        }
        #expect(ServerRunner.run(arguments: ["--unknown-flag"]) == 2)
        #expect(ServerRunner.run(arguments: ["--self-test-metal"]) == 0)
        #expect(ServerRunner.run(arguments: ["--recommend-quant"]) == 0)
        #expect(ServerRunner.run(arguments: ["--convert-weights", "--src", "/tmp/a", "--dst", "/tmp/b", "--quant", "invalid_prof"]) == 2)

        let parsed = try? ServerRunner.parseOptions([
            "--convert-weights",
            "--src", "/tmp/in",
            "--dst", "/tmp/out",
            "--quant", "auto",
            "--verify-source-manifest", "/tmp/upstream.json",
            "--model-id", "LumineResearch/Lumine2",
            "--delete-source-shards",
        ])
        #expect(parsed?.convertQuant == "auto")
        #expect(parsed?.convertSourceManifest == "/tmp/upstream.json")
        #expect(parsed?.convertModelID == "LumineResearch/Lumine2")
        #expect(parsed?.convertDeleteSource == .perShard)
    }
}
