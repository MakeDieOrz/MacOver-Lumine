// Apache-2.0 — Core Ed25519 keygen, sign, verify, and bundle verification operations (ML-ADR-0004).

import CryptoKit
import Foundation

public enum Ed25519ToolError: Error, LocalizedError, Sendable {
    case invalidArguments(String)
    case ioError(String)
    case invalidKey(String)
    case invalidSignature(String)
    case unknownKeyId(String)
    case signatureVerificationFailed(String)
    case keyIdMismatch(String)
    case expiredIndex(notAfter: String, now: String)
    case invalidTimestamp(String)
    case revoked(kind: String, value: String)
    case invalidBundlePath(String)
    case symlinkDetected(String)
    case unsupportedFileType(String)
    case untrackedFile(String)
    case untrackedDirectory(String)
    case missingFile(String)
    case fileSizeMismatch(path: String, expected: UInt64, actual: UInt64)
    case fileModeMismatch(path: String, expected: String, actual: String)
    case fileHashMismatch(path: String, expected: String, actual: String)
    case metallibMismatch(String)
    case codesignVerificationFailed(path: String, detail: String)
    case cdhashMismatch(path: String, expected: String, actual: String)
    case versionNotListedInIndex(String)
    case manifestValidationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let msg):
            return "Invalid arguments: \(msg)"
        case .ioError(let msg):
            return "I/O error: \(msg)"
        case .invalidKey(let msg):
            return "Invalid key: \(msg)"
        case .invalidSignature(let msg):
            return "Invalid signature: \(msg)"
        case .unknownKeyId(let keyId):
            return "Unknown keyId '\(keyId)' (not present in trusted public keys)."
        case .signatureVerificationFailed(let msg):
            return "Ed25519 signature verification failed: \(msg)"
        case .keyIdMismatch(let msg):
            return "Key ID mismatch: \(msg)"
        case .expiredIndex(let notAfter, let now):
            return "Index expired: notAfter '\(notAfter)' <= now '\(now)'."
        case .invalidTimestamp(let ts):
            return "Invalid ISO-8601 timestamp: '\(ts)'."
        case .revoked(let kind, let value):
            return "Revoked \(kind): '\(value)'."
        case .invalidBundlePath(let msg):
            return "Invalid bundle path: \(msg)"
        case .symlinkDetected(let path):
            return "Symlink rejected inside bundle: '\(path)'."
        case .unsupportedFileType(let path):
            return "Unsupported non-regular file inside bundle: '\(path)'."
        case .untrackedFile(let path):
            return "Extra untracked file inside bundle: '\(path)'."
        case .untrackedDirectory(let path):
            return "Extra untracked directory inside bundle: '\(path)'."
        case .missingFile(let path):
            return "Manifest file missing from bundle: '\(path)'."
        case .fileSizeMismatch(let path, let expected, let actual):
            return "Size mismatch for '\(path)': expected \(expected), got \(actual)."
        case .fileModeMismatch(let path, let expected, let actual):
            return "Mode mismatch for '\(path)': expected \(expected), got \(actual)."
        case .fileHashMismatch(let path, let expected, let actual):
            return "SHA-256 mismatch for '\(path)': expected \(expected), got \(actual)."
        case .metallibMismatch(let msg):
            return "metallib verification failed: \(msg)"
        case .codesignVerificationFailed(let path, let detail):
            return "codesign verification failed for '\(path)': \(detail)"
        case .cdhashMismatch(let path, let expected, let actual):
            return "CDHash mismatch for '\(path)': expected \(expected), got \(actual)."
        case .versionNotListedInIndex(let version):
            return "Manifest version '\(version)' is not listed in index.json."
        case .manifestValidationFailed(let msg):
            return "Manifest validation failed: \(msg)"
        }
    }
}

public struct VerifyBundleOptions: Sendable {
    public let indexURL: URL
    public let indexSigURL: URL
    public let manifestURL: URL
    public let manifestSigURL: URL
    public let publicKeysURL: URL
    public let bundleDirURL: URL
    public let nowISO8601: String?
    public let requireHardenedRuntime: Bool

    public init(
        indexURL: URL,
        indexSigURL: URL,
        manifestURL: URL,
        manifestSigURL: URL,
        publicKeysURL: URL,
        bundleDirURL: URL,
        nowISO8601: String? = nil,
        requireHardenedRuntime: Bool = true
    ) {
        self.indexURL = indexURL
        self.indexSigURL = indexSigURL
        self.manifestURL = manifestURL
        self.manifestSigURL = manifestSigURL
        self.publicKeysURL = publicKeysURL
        self.bundleDirURL = bundleDirURL
        self.nowISO8601 = nowISO8601
        self.requireHardenedRuntime = requireHardenedRuntime
    }
}

public enum Ed25519Operations {
    private static func makePrettyEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func validateKeyId(_ keyId: String) throws {
        guard !keyId.isEmpty else {
            throw Ed25519ToolError.invalidArguments("--key-id must not be empty.")
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard keyId.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              keyId != ".", keyId != "..", !keyId.contains("..") else {
            throw Ed25519ToolError.invalidArguments("Invalid --key-id '\(keyId)': allowed characters are [A-Za-z0-9._-].")
        }
    }

    public static func keygen(outDir: URL, keyId: String) throws -> KeygenResult {
        try validateKeyId(keyId)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey

        let privateRecord = PrivateKeyFile(
            keyId: keyId,
            algorithm: "ed25519",
            privateKeyBase64: privateKey.rawRepresentation.base64EncodedString()
        )
        let publicRecord = PublicKeyEntry(
            keyId: keyId,
            algorithm: "Ed25519",
            role: "current",
            publicKeyBase64: publicKey.rawRepresentation.base64EncodedString()
        )

        let encoder = makePrettyEncoder()
        var privateBytes = try encoder.encode(privateRecord)
        privateBytes.append(0x0A)
        var publicBytes = try encoder.encode(publicRecord)
        publicBytes.append(0x0A)
        var publicKeysArrayBytes = try encoder.encode([publicRecord])
        publicKeysArrayBytes.append(0x0A)

        let privateURL = outDir.appendingPathComponent("\(keyId).private.json")
        let publicURL = outDir.appendingPathComponent("\(keyId).public.json")
        let publicKeysURL = outDir.appendingPathComponent("\(keyId).public-keys.json")

        try SecureFS.writeFile(data: privateBytes, to: privateURL, mode: 0o600)
        try SecureFS.writeFile(data: publicBytes, to: publicURL, mode: 0o644)
        try SecureFS.writeFile(data: publicKeysArrayBytes, to: publicKeysURL, mode: 0o644)

        return KeygenResult(
            keyId: keyId,
            privateKeyPath: privateURL.path,
            publicKeyPath: publicURL.path,
            publicKeysPath: publicKeysURL.path,
            publicKeyBase64: publicRecord.publicKeyBase64
        )
    }

    public static func sign(privateKeyURL: URL, inputURL: URL, outputURL: URL) throws -> SignatureEnvelope {
        let keyData: Data
        do {
            keyData = try Data(contentsOf: privateKeyURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read private key '\(privateKeyURL.path)': \(error.localizedDescription)")
        }

        let keyRecord: PrivateKeyFile
        do {
            keyRecord = try JSONDecoder().decode(PrivateKeyFile.self, from: keyData)
        } catch {
            throw Ed25519ToolError.invalidKey("Failed to decode private key JSON: \(error.localizedDescription)")
        }

        guard keyRecord.algorithm.lowercased() == "ed25519" else {
            throw Ed25519ToolError.invalidKey("Unsupported algorithm '\(keyRecord.algorithm)'.")
        }
        try validateKeyId(keyRecord.keyId)

        guard let rawKey = Data(base64Encoded: keyRecord.privateKeyBase64), rawKey.count == 32 else {
            throw Ed25519ToolError.invalidKey("Private key must decode to 32 raw bytes.")
        }

        let privateKey: Curve25519.Signing.PrivateKey
        do {
            privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawKey)
        } catch {
            throw Ed25519ToolError.invalidKey("Invalid Ed25519 private key: \(error.localizedDescription)")
        }

        let inputData: Data
        do {
            inputData = try Data(contentsOf: inputURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read input '\(inputURL.path)': \(error.localizedDescription)")
        }

        let signatureBytes: Data
        do {
            signatureBytes = try privateKey.signature(for: inputData)
        } catch {
            throw Ed25519ToolError.invalidSignature("Failed to compute Ed25519 signature: \(error.localizedDescription)")
        }

        let envelope = SignatureEnvelope(
            algorithm: "ed25519",
            keyId: keyRecord.keyId,
            signature: signatureBytes.base64EncodedString()
        )

        var encoded = try makePrettyEncoder().encode(envelope)
        encoded.append(0x0A)
        try SecureFS.writeFile(data: encoded, to: outputURL, mode: 0o644)
        return envelope
    }

    public static func loadPublicKeys(from url: URL) throws -> [String: (entry: PublicKeyEntry, key: Curve25519.Signing.PublicKey)] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read public keys '\(url.path)': \(error.localizedDescription)")
        }

        let entries: [PublicKeyEntry]
        do {
            entries = try JSONDecoder().decode([PublicKeyEntry].self, from: data)
        } catch {
            throw Ed25519ToolError.invalidKey("Failed to decode public keys JSON array: \(error.localizedDescription)")
        }

        guard !entries.isEmpty else {
            throw Ed25519ToolError.invalidKey("Public keys JSON array must not be empty.")
        }

        var map: [String: (entry: PublicKeyEntry, key: Curve25519.Signing.PublicKey)] = [:]
        for entry in entries {
            try validateKeyId(entry.keyId)
            if let alg = entry.algorithm, alg.lowercased() != "ed25519" {
                throw Ed25519ToolError.invalidKey("Unsupported algorithm '\(alg)' for keyId '\(entry.keyId)'.")
            }
            if map[entry.keyId] != nil {
                throw Ed25519ToolError.invalidKey("Duplicate keyId '\(entry.keyId)' in public keys array.")
            }
            guard let raw = Data(base64Encoded: entry.publicKeyBase64), raw.count == 32 else {
                throw Ed25519ToolError.invalidKey("Public key for '\(entry.keyId)' must decode to 32 raw bytes.")
            }
            do {
                let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
                map[entry.keyId] = (entry, key)
            } catch {
                throw Ed25519ToolError.invalidKey("Invalid Ed25519 public key for '\(entry.keyId)': \(error.localizedDescription)")
            }
        }
        return map
    }

    public static func verify(publicKeysURL: URL, inputURL: URL, sigURL: URL) throws -> VerifiedSignature {
        let keys = try loadPublicKeys(from: publicKeysURL)
        let inputData: Data
        do {
            inputData = try Data(contentsOf: inputURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read input '\(inputURL.path)': \(error.localizedDescription)")
        }
        return try verifyData(inputData, sigURL: sigURL, trustedKeys: keys, label: inputURL.lastPathComponent)
    }

    private static func verifyData(
        _ inputData: Data,
        sigURL: URL,
        trustedKeys: [String: (entry: PublicKeyEntry, key: Curve25519.Signing.PublicKey)],
        label: String
    ) throws -> VerifiedSignature {
        let sigData: Data
        do {
            sigData = try Data(contentsOf: sigURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read signature '\(sigURL.path)': \(error.localizedDescription)")
        }

        let envelope: SignatureEnvelope
        do {
            envelope = try JSONDecoder().decode(SignatureEnvelope.self, from: sigData)
        } catch {
            throw Ed25519ToolError.invalidSignature("Failed to decode signature JSON '\(sigURL.path)': \(error.localizedDescription)")
        }

        guard envelope.algorithm.lowercased() == "ed25519" else {
            throw Ed25519ToolError.invalidSignature("Unsupported signature algorithm '\(envelope.algorithm)'.")
        }

        guard let keyPair = trustedKeys[envelope.keyId] else {
            throw Ed25519ToolError.unknownKeyId(envelope.keyId)
        }

        guard let sigBytes = Data(base64Encoded: envelope.signature), sigBytes.count == 64 else {
            throw Ed25519ToolError.invalidSignature("Signature in '\(sigURL.path)' must decode to 64 raw bytes.")
        }

        guard keyPair.key.isValidSignature(sigBytes, for: inputData) else {
            throw Ed25519ToolError.signatureVerificationFailed("Signature mismatch for '\(label)' using keyId '\(envelope.keyId)'.")
        }

        return VerifiedSignature(valid: true, keyId: envelope.keyId, role: keyPair.entry.role)
    }

    public static func verifyBundle(_ options: VerifyBundleOptions) throws -> BundleVerificationResult {
        let trustedKeys = try loadPublicKeys(from: options.publicKeysURL)

        let indexData: Data
        do {
            indexData = try Data(contentsOf: options.indexURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read index '\(options.indexURL.path)': \(error.localizedDescription)")
        }

        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: options.manifestURL)
        } catch {
            throw Ed25519ToolError.ioError("Failed to read manifest '\(options.manifestURL.path)': \(error.localizedDescription)")
        }

        // 1. Verify Ed25519 signatures on index.json and manifest.json before trusting any fields.
        let indexSig = try verifyData(indexData, sigURL: options.indexSigURL, trustedKeys: trustedKeys, label: "index.json")
        let manifestSig = try verifyData(manifestData, sigURL: options.manifestSigURL, trustedKeys: trustedKeys, label: "manifest.json")

        let index: RuntimeIndex
        do {
            index = try JSONDecoder().decode(RuntimeIndex.self, from: indexData)
        } catch {
            throw Ed25519ToolError.manifestValidationFailed("Failed to decode index.json: \(error.localizedDescription)")
        }

        let manifest: RuntimeManifest
        do {
            manifest = try JSONDecoder().decode(RuntimeManifest.self, from: manifestData)
        } catch {
            throw Ed25519ToolError.manifestValidationFailed("Failed to decode manifest.json: \(error.localizedDescription)")
        }

        // 2. Check keyId binding and module id consistency.
        if let declaredIndexKeyId = index.keyId, declaredIndexKeyId != indexSig.keyId {
            throw Ed25519ToolError.keyIdMismatch(
                "index.json declares keyId '\(declaredIndexKeyId)' but signature used '\(indexSig.keyId)'."
            )
        }
        if manifest.keyId != manifestSig.keyId {
            throw Ed25519ToolError.keyIdMismatch(
                "manifest.json declares keyId '\(manifest.keyId)' but signature used '\(manifestSig.keyId)'."
            )
        }
        if let indexId = index.id, indexId != manifest.id {
            throw Ed25519ToolError.manifestValidationFailed(
                "index.json id '\(indexId)' does not match manifest.json id '\(manifest.id)'."
            )
        }

        // 3. Verify index.json notAfter expiry.
        let notAfterDate = try parseISO8601(index.notAfter)
        let nowDate: Date
        let nowString: String
        if let explicitNow = options.nowISO8601 {
            nowDate = try parseISO8601(explicitNow)
            nowString = explicitNow
        } else {
            nowDate = Date()
            nowString = formatISO8601(nowDate)
        }
        if nowDate >= notAfterDate {
            throw Ed25519ToolError.expiredIndex(notAfter: index.notAfter, now: nowString)
        }

        // 4. Check revocations by keyId, version, and cdhash.
        let revokedKeyIds = Set(index.revoked.keyIds)
        if revokedKeyIds.contains(indexSig.keyId) {
            throw Ed25519ToolError.revoked(kind: "keyId", value: indexSig.keyId)
        }
        if revokedKeyIds.contains(manifestSig.keyId) {
            throw Ed25519ToolError.revoked(kind: "keyId", value: manifestSig.keyId)
        }
        if revokedKeyIds.contains(manifest.keyId) {
            throw Ed25519ToolError.revoked(kind: "keyId", value: manifest.keyId)
        }

        let revokedVersions = Set(index.revoked.versions)
        if revokedVersions.contains(manifest.version) {
            throw Ed25519ToolError.revoked(kind: "version", value: manifest.version)
        }

        let revokedCDHashes = Set(index.revoked.cdhashes.map { $0.lowercased() })
        guard !manifest.files.isEmpty else {
            throw Ed25519ToolError.manifestValidationFailed("manifest.json must list at least one file.")
        }
        guard !manifest.executables.isEmpty else {
            throw Ed25519ToolError.manifestValidationFailed("manifest.json must list at least one executable.")
        }

        let filePaths = Set(manifest.files.map(\.path))
        var seenExecPaths: Set<String> = []
        for exe in manifest.executables {
            _ = try SecureFS.validateRelativePath(exe.path)
            if !seenExecPaths.insert(exe.path).inserted {
                throw Ed25519ToolError.manifestValidationFailed("Duplicate executable entry '\(exe.path)'.")
            }
            guard filePaths.contains(exe.path) else {
                throw Ed25519ToolError.manifestValidationFailed("Executable '\(exe.path)' is not listed in manifest.files.")
            }
            guard SecureFS.isValidHex(exe.cdhash, length: 40) || SecureFS.isValidHex(exe.cdhash, length: 64) else {
                throw Ed25519ToolError.manifestValidationFailed("Invalid cdhash hex for '\(exe.path)': '\(exe.cdhash)'.")
            }
            if revokedCDHashes.contains(exe.cdhash.lowercased()) {
                throw Ed25519ToolError.revoked(kind: "cdhash", value: exe.cdhash.lowercased())
            }
        }

        // 5. Verify manifest.version is listed in index.versions and metadata agrees.
        guard let listedVersion = index.versions.first(where: { $0.version == manifest.version }) else {
            throw Ed25519ToolError.versionNotListedInIndex(manifest.version)
        }
        if let idxArch = listedVersion.arch, idxArch != manifest.arch {
            throw Ed25519ToolError.manifestValidationFailed(
                "index.json arch '\(idxArch)' disagrees with manifest.json arch '\(manifest.arch)'."
            )
        }
        if let idxProto = listedVersion.protocolVersion, idxProto != manifest.protocolVersion {
            throw Ed25519ToolError.manifestValidationFailed(
                "index.json protocolVersion '\(idxProto)' disagrees with manifest.json '\(manifest.protocolVersion)'."
            )
        }
        if let expectedManifestSha = listedVersion.manifestSha256 {
            guard SecureFS.isValidHex(expectedManifestSha, length: 64) else {
                throw Ed25519ToolError.manifestValidationFailed(
                    "Invalid manifestSha256 '\(expectedManifestSha)' in index.json."
                )
            }
            let actualManifestSha = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()
            if actualManifestSha != expectedManifestSha.lowercased() {
                throw Ed25519ToolError.fileHashMismatch(
                    path: "manifest.json",
                    expected: expectedManifestSha.lowercased(),
                    actual: actualManifestSha
                )
            }
        }
        if let idxCDHashes = listedVersion.cdhashes {
            let allowedCDHashes = Set(idxCDHashes.map { $0.lowercased() })
            for exe in manifest.executables {
                if !allowedCDHashes.contains(exe.cdhash.lowercased()) {
                    throw Ed25519ToolError.cdhashMismatch(
                        path: exe.path,
                        expected: idxCDHashes.joined(separator: ","),
                        actual: exe.cdhash.lowercased()
                    )
                }
            }
        }

        // 6. Strictly verify bundle-dir tree with O_NOFOLLOW (no symlinks, no untracked files/dirs, SHA-256 + size + mode).
        let verifiedFiles = try SecureFS.verifyBundleTree(
            bundleDir: options.bundleDirURL,
            expectedFiles: manifest.files
        )

        // 7. If metallibSha256 is declared, verify the matching .metallib file inside bundle-dir.
        if let expectedMetallib = manifest.metallibSha256, !expectedMetallib.isEmpty {
            guard SecureFS.isValidHex(expectedMetallib, length: 64) else {
                throw Ed25519ToolError.metallibMismatch("Invalid metallibSha256 hex '\(expectedMetallib)'.")
            }
            let metallibFiles = verifiedFiles.values.filter { $0.path.hasSuffix(".metallib") }
            guard let matched = metallibFiles.first(where: { $0.sha256 == expectedMetallib.lowercased() }) else {
                throw Ed25519ToolError.metallibMismatch(
                    "No verified .metallib file in bundle matches manifest metallibSha256 '\(expectedMetallib.lowercased())'."
                )
            }
            _ = matched
        }

        // 8. Verify codesign integrity, Hardened Runtime flag, and exact CDHash of every listed executable.
        var verifiedExecutables: [ManifestExecutable] = []
        for exe in manifest.executables {
            let execURL = options.bundleDirURL.appendingPathComponent(exe.path)
            let info = try CodesignVerifier.verifyAndInspect(executableURL: execURL)
            if options.requireHardenedRuntime && !info.hasHardenedRuntime {
                throw Ed25519ToolError.codesignVerificationFailed(
                    path: exe.path,
                    detail: "Executable was not signed with --options runtime (Hardened Runtime)."
                )
            }
            if info.cdhash.lowercased() != exe.cdhash.lowercased() {
                throw Ed25519ToolError.cdhashMismatch(
                    path: exe.path,
                    expected: exe.cdhash.lowercased(),
                    actual: info.cdhash.lowercased()
                )
            }
            if revokedCDHashes.contains(info.cdhash.lowercased()) {
                throw Ed25519ToolError.revoked(kind: "cdhash", value: info.cdhash.lowercased())
            }
            verifiedExecutables.append(ManifestExecutable(path: exe.path, cdhash: info.cdhash.lowercased()))
        }

        return BundleVerificationResult(
            valid: true,
            id: manifest.id,
            version: manifest.version,
            indexKeyId: indexSig.keyId,
            manifestKeyId: manifestSig.keyId,
            verifiedFiles: verifiedFiles.count,
            verifiedExecutables: verifiedExecutables
        )
    }

    public static func parseISO8601(_ string: String) throws -> Date {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: string) {
            return date
        }

        throw Ed25519ToolError.invalidTimestamp(string)
    }

    public static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
