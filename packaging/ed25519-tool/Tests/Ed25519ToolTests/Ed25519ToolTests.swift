// Apache-2.0 — Swift Testing unit tests for Ed25519ToolCore (ML-ADR-0004).

import Darwin
import Ed25519ToolCore
import Foundation
import Testing

@Suite("Ed25519ToolCore Tests")
struct Ed25519ToolTests {
    private func makeTempDir() throws -> URL {
        let dirName = "ml-ed25519-test-\(UUID().uuidString.prefix(8))"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(dirName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("keygen, sign, and dual-key [current, next] verify")
    func keygenSignAndDualKeyVerify() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let keysDir = tempRoot.appendingPathComponent("keys")
        let current = try Ed25519Operations.keygen(outDir: keysDir, keyId: "key-2026-01")
        let next = try Ed25519Operations.keygen(outDir: keysDir, keyId: "key-2026-07")

        // Verify private key permissions are strictly 0600.
        var st = stat()
        #expect(lstat(current.privateKeyPath, &st) == 0)
        #expect((st.st_mode & 0o7777) == 0o600)

        let dualKeys = [
            PublicKeyEntry(keyId: "key-2026-01", role: "current", publicKeyBase64: current.publicKeyBase64),
            PublicKeyEntry(keyId: "key-2026-07", role: "next", publicKeyBase64: next.publicKeyBase64),
        ]
        let dualKeysURL = tempRoot.appendingPathComponent("public-keys.json")
        try JSONEncoder().encode(dualKeys).write(to: dualKeysURL)

        let payloadURL = tempRoot.appendingPathComponent("payload.json")
        try Data("{\"hello\":\"lumine\"}\n".utf8).write(to: payloadURL)

        let sigCurrentURL = tempRoot.appendingPathComponent("payload.current.sig")
        _ = try Ed25519Operations.sign(
            privateKeyURL: URL(fileURLWithPath: current.privateKeyPath),
            inputURL: payloadURL,
            outputURL: sigCurrentURL
        )
        let verifiedCurrent = try Ed25519Operations.verify(
            publicKeysURL: dualKeysURL,
            inputURL: payloadURL,
            sigURL: sigCurrentURL
        )
        #expect(verifiedCurrent.valid)
        #expect(verifiedCurrent.keyId == "key-2026-01")
        #expect(verifiedCurrent.role == "current")

        let sigNextURL = tempRoot.appendingPathComponent("payload.next.sig")
        _ = try Ed25519Operations.sign(
            privateKeyURL: URL(fileURLWithPath: next.privateKeyPath),
            inputURL: payloadURL,
            outputURL: sigNextURL
        )
        let verifiedNext = try Ed25519Operations.verify(
            publicKeysURL: dualKeysURL,
            inputURL: payloadURL,
            sigURL: sigNextURL
        )
        #expect(verifiedNext.valid)
        #expect(verifiedNext.keyId == "key-2026-07")
        #expect(verifiedNext.role == "next")

        // Tamper payload -> must fail with signatureVerificationFailed.
        try Data("{\"hello\":\"tampered\"}\n".utf8).write(to: payloadURL)
        do {
            _ = try Ed25519Operations.verify(
                publicKeysURL: dualKeysURL,
                inputURL: payloadURL,
                sigURL: sigCurrentURL
            )
            Issue.record("Expected signatureVerificationFailed on tampered payload")
        } catch Ed25519ToolError.signatureVerificationFailed {
            // Expected.
        }

        // Wrong public key -> must fail with unknownKeyId.
        let other = try Ed25519Operations.keygen(outDir: keysDir, keyId: "key-rogue")
        do {
            _ = try Ed25519Operations.verify(
                publicKeysURL: URL(fileURLWithPath: other.publicKeysPath),
                inputURL: payloadURL,
                sigURL: sigCurrentURL
            )
            Issue.record("Expected unknownKeyId for untrusted key")
        } catch Ed25519ToolError.unknownKeyId {
            // Expected.
        }
    }

    @Test("parse codesign -dvvv output for CDHash and runtime flag")
    func parseCodesignOutput() throws {
        let sampleRuntime = """
        Executable=/tmp/macover-lumine-server
        Format=Mach-O thin (arm64)
        CodeDirectory v=20500 size=333 flags=0x10002(adhoc,runtime) hashes=4+2 location=embedded
        CandidateCDHash sha256=7d1623590b0ddfdeeb810465deb0e8766826cf4b
        CDHash=7d1623590b0ddfdeeb810465deb0e8766826cf4b
        Signature=adhoc
        """
        let parsed = try #require(CodesignVerifier.parseCodesignOutput(sampleRuntime))
        #expect(parsed.cdhash == "7d1623590b0ddfdeeb810465deb0e8766826cf4b")
        #expect(parsed.hasHardenedRuntime == true)

        let sampleNoRuntime = """
        CodeDirectory v=20400 size=231 flags=0x2(adhoc) hashes=2+2 location=embedded
        CDHash=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
        """
        let parsedNoRuntime = try #require(CodesignVerifier.parseCodesignOutput(sampleNoRuntime))
        #expect(parsedNoRuntime.cdhash == "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        #expect(parsedNoRuntime.hasHardenedRuntime == false)
    }

    @Test("verify-bundle end-to-end pass and tamper/revocation/expiry rejections")
    func verifyBundleLifecycleAndTamperRejection() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fixture = try makeSignedBundleFixture(tempRoot: tempRoot, withMetallib: true)

        // 1. Clean pass (with dual-key rotation: index signed by current, manifest signed by next).
        let ok = try Ed25519Operations.verifyBundle(
            VerifyBundleOptions(
                indexURL: fixture.indexURL,
                indexSigURL: fixture.indexSigURL,
                manifestURL: fixture.manifestURL,
                manifestSigURL: fixture.manifestSigURL,
                publicKeysURL: fixture.publicKeysURL,
                bundleDirURL: fixture.bundleDir,
                nowISO8601: "2026-12-07T00:00:00Z"
            )
        )
        #expect(ok.valid)
        #expect(ok.version == "0.2.0")
        #expect(ok.indexKeyId == "key-current")
        #expect(ok.manifestKeyId == "key-next")
        #expect(ok.verifiedFiles == 2)

        // 2. Expired notAfter rejected.
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: fixture.indexURL,
                    indexSigURL: fixture.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2028-01-01T00:00:00Z"
                )
            )
            Issue.record("Expected expiredIndex")
        } catch Ed25519ToolError.expiredIndex {
            // Expected.
        }

        // 3. Revoked version rejected.
        let revokedVerIndex = try rewriteAndSignIndex(
            tempRoot: tempRoot,
            fixture: fixture,
            revoked: IndexRevocation(versions: ["0.2.0"])
        )
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: revokedVerIndex.indexURL,
                    indexSigURL: revokedVerIndex.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected revoked(version)")
        } catch Ed25519ToolError.revoked(let kind, _) {
            #expect(kind == "version")
        }

        // 4. Revoked cdhash rejected.
        let revokedCDHashIndex = try rewriteAndSignIndex(
            tempRoot: tempRoot,
            fixture: fixture,
            revoked: IndexRevocation(cdhashes: [fixture.cdhash])
        )
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: revokedCDHashIndex.indexURL,
                    indexSigURL: revokedCDHashIndex.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected revoked(cdhash)")
        } catch Ed25519ToolError.revoked(let kind, _) {
            #expect(kind == "cdhash")
        }

        // 5. Revoked keyId rejected.
        let revokedKeyIndex = try rewriteAndSignIndex(
            tempRoot: tempRoot,
            fixture: fixture,
            revoked: IndexRevocation(keyIds: ["key-next"])
        )
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: revokedKeyIndex.indexURL,
                    indexSigURL: revokedKeyIndex.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected revoked(keyId)")
        } catch Ed25519ToolError.revoked(let kind, _) {
            #expect(kind == "keyId")
        }

        // 6. Extra untracked file rejected.
        let extraFile = fixture.bundleDir.appendingPathComponent("bin/sneaky.txt")
        try Data("rogue".utf8).write(to: extraFile)
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: fixture.indexURL,
                    indexSigURL: fixture.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected untrackedFile")
        } catch Ed25519ToolError.untrackedFile {
            // Expected.
        }
        try FileManager.default.removeItem(at: extraFile)

        // 7. Symlink inside bundle-dir rejected.
        let symlinkPath = fixture.bundleDir.appendingPathComponent("bin/link")
        try FileManager.default.createSymbolicLink(atPath: symlinkPath.path, withDestinationPath: "/etc/hosts")
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: fixture.indexURL,
                    indexSigURL: fixture.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected symlinkDetected")
        } catch Ed25519ToolError.symlinkDetected {
            // Expected.
        }
        try FileManager.default.removeItem(at: symlinkPath)

        // 8. Tampered binary bytes rejected (same size -> SHA-256 mismatch).
        let binaryURL = fixture.bundleDir.appendingPathComponent("bin/macover-lumine-server")
        var binData = try Data(contentsOf: binaryURL)
        binData[binData.count - 1] ^= 0xFF
        try binData.write(to: binaryURL)
        do {
            _ = try Ed25519Operations.verifyBundle(
                VerifyBundleOptions(
                    indexURL: fixture.indexURL,
                    indexSigURL: fixture.indexSigURL,
                    manifestURL: fixture.manifestURL,
                    manifestSigURL: fixture.manifestSigURL,
                    publicKeysURL: fixture.publicKeysURL,
                    bundleDirURL: fixture.bundleDir,
                    nowISO8601: "2026-12-07T00:00:00Z"
                )
            )
            Issue.record("Expected fileHashMismatch")
        } catch Ed25519ToolError.fileHashMismatch {
            // Expected.
        }
    }

    private struct BundleFixture {
        let bundleDir: URL
        let indexURL: URL
        let indexSigURL: URL
        let manifestURL: URL
        let manifestSigURL: URL
        let publicKeysURL: URL
        let currentKey: KeygenResult
        let nextKey: KeygenResult
        let cdhash: String
    }

    private func makeSignedBundleFixture(tempRoot: URL, withMetallib: Bool) throws -> BundleFixture {
        let keysDir = tempRoot.appendingPathComponent("fixture-keys")
        let currentKey = try Ed25519Operations.keygen(outDir: keysDir, keyId: "key-current")
        let nextKey = try Ed25519Operations.keygen(outDir: keysDir, keyId: "key-next")

        let dualKeys = [
            PublicKeyEntry(keyId: "key-current", role: "current", publicKeyBase64: currentKey.publicKeyBase64),
            PublicKeyEntry(keyId: "key-next", role: "next", publicKeyBase64: nextKey.publicKeyBase64),
        ]
        let publicKeysURL = tempRoot.appendingPathComponent("trusted-keys.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(dualKeys).write(to: publicKeysURL)

        let bundleDir = tempRoot.appendingPathComponent("versions/0.2.0")
        let binDir = bundleDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let swiftSrc = tempRoot.appendingPathComponent("stub.swift")
        try Data("print(\"lumine-stub\")\n".utf8).write(to: swiftSrc)

        let binaryURL = binDir.appendingPathComponent("macover-lumine-server")
        try runCommand("/usr/bin/swiftc", ["-O", swiftSrc.path, "-o", binaryURL.path])
        try runCommand("/usr/bin/codesign", ["-s", "-", "--options", "runtime", "--force", binaryURL.path])
        #expect(chmod(binaryURL.path, 0o755) == 0)

        let csInfo = try CodesignVerifier.verifyAndInspect(executableURL: binaryURL)
        let binHash = try SecureFS.sha256Hex(ofFileAt: binaryURL)

        var files = [
            ManifestFile(path: "bin/macover-lumine-server", sha256: binHash.sha256, size: binHash.size, mode: "0755")
        ]
        var metallibSha: String? = nil
        if withMetallib {
            let metallibURL = binDir.appendingPathComponent("mlx.metallib")
            try SecureFS.writeFile(data: Data("MTLB-dummy-fixture".utf8), to: metallibURL, mode: 0o644)
            let mHash = try SecureFS.sha256Hex(ofFileAt: metallibURL)
            metallibSha = mHash.sha256
            files.append(
                ManifestFile(path: "bin/mlx.metallib", sha256: mHash.sha256, size: mHash.size, mode: "0644")
            )
        }

        let manifest = RuntimeManifest(
            schemaVersion: "1.0",
            id: "lumine",
            version: "0.2.0",
            protocolVersion: "1.0",
            minHostVersion: "1.2.2",
            arch: "arm64",
            keyId: "key-next",
            metallibSha256: metallibSha,
            createdAt: "2026-12-07T00:00:00Z",
            executables: [ManifestExecutable(path: "bin/macover-lumine-server", cdhash: csInfo.cdhash)],
            files: files
        )
        let manifestURL = tempRoot.appendingPathComponent("manifest.json")
        let manifestSigURL = tempRoot.appendingPathComponent("manifest.json.sig")
        try encoder.encode(manifest).write(to: manifestURL)
        _ = try Ed25519Operations.sign(
            privateKeyURL: URL(fileURLWithPath: nextKey.privateKeyPath),
            inputURL: manifestURL,
            outputURL: manifestSigURL
        )

        let index = RuntimeIndex(
            schemaVersion: "1.0",
            id: "lumine",
            keyId: "key-current",
            generatedAt: "2026-12-07T00:00:00Z",
            notAfter: "2027-12-07T00:00:00Z",
            latest: "0.2.0",
            versions: [
                IndexVersionEntry(
                    version: "0.2.0",
                    protocolVersion: "1.0",
                    minHostVersion: "1.2.2",
                    arch: "arm64",
                    archiveUrl: "https://example.invalid/lumine-0.2.0-arm64.tar.gz",
                    archiveSha256: String(repeating: "0", count: 64),
                    archiveSize: 12345,
                    manifestUrl: "https://example.invalid/manifest-0.2.0.json",
                    manifestSigUrl: "https://example.invalid/manifest-0.2.0.json.sig",
                    manifestSha256: try SecureFS.sha256Hex(ofFileAt: manifestURL).sha256,
                    cdhashes: [csInfo.cdhash],
                    publishedAt: "2026-12-07T00:00:00Z",
                    channel: "stable"
                )
            ],
            revoked: IndexRevocation(),
            publicKeys: dualKeys
        )
        let indexURL = tempRoot.appendingPathComponent("index.json")
        let indexSigURL = tempRoot.appendingPathComponent("index.json.sig")
        try encoder.encode(index).write(to: indexURL)
        _ = try Ed25519Operations.sign(
            privateKeyURL: URL(fileURLWithPath: currentKey.privateKeyPath),
            inputURL: indexURL,
            outputURL: indexSigURL
        )

        return BundleFixture(
            bundleDir: bundleDir,
            indexURL: indexURL,
            indexSigURL: indexSigURL,
            manifestURL: manifestURL,
            manifestSigURL: manifestSigURL,
            publicKeysURL: publicKeysURL,
            currentKey: currentKey,
            nextKey: nextKey,
            cdhash: csInfo.cdhash
        )
    }

    private func rewriteAndSignIndex(
        tempRoot: URL,
        fixture: BundleFixture,
        revoked: IndexRevocation
    ) throws -> (indexURL: URL, indexSigURL: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let index = RuntimeIndex(
            schemaVersion: "1.0",
            id: "lumine",
            keyId: "key-current",
            generatedAt: "2026-12-07T00:00:00Z",
            notAfter: "2027-12-07T00:00:00Z",
            latest: "0.2.0",
            versions: [
                IndexVersionEntry(
                    version: "0.2.0",
                    protocolVersion: "1.0",
                    minHostVersion: "1.2.2",
                    arch: "arm64",
                    archiveUrl: "https://example.invalid/lumine-0.2.0-arm64.tar.gz",
                    archiveSha256: String(repeating: "0", count: 64),
                    archiveSize: 12345,
                    manifestUrl: "https://example.invalid/manifest-0.2.0.json",
                    manifestSigUrl: "https://example.invalid/manifest-0.2.0.json.sig",
                    manifestSha256: try SecureFS.sha256Hex(ofFileAt: fixture.manifestURL).sha256,
                    cdhashes: [fixture.cdhash],
                    publishedAt: "2026-12-07T00:00:00Z",
                    channel: "stable"
                )
            ],
            revoked: revoked
        )
        let unique = UUID().uuidString.prefix(8)
        let idxURL = tempRoot.appendingPathComponent("index-\(unique).json")
        let sigURL = tempRoot.appendingPathComponent("index-\(unique).json.sig")
        try encoder.encode(index).write(to: idxURL)
        _ = try Ed25519Operations.sign(
            privateKeyURL: URL(fileURLWithPath: fixture.currentKey.privateKeyPath),
            inputURL: idxURL,
            outputURL: sigURL
        )
        return (idxURL, sigURL)
    }

    private func runCommand(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "Command failed: \(path) \(args.joined(separator: " "))")
    }
}
