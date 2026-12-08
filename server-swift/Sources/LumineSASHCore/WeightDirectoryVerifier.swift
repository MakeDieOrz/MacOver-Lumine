// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CryptoKit
import Darwin
import Foundation

public struct VerifiedModelDirectory: Sendable {
    public let rootURL: URL
    public let configURL: URL
    public let tokenizerURL: URL
    public let preprocessorURL: URL
    public let actionDFAURL: URL
    public let weightsSHA256URL: URL?
    public let safetensorURLs: [URL]
    public let verifiedFileCount: Int
    public let modelSlug: String
    public let quantLabel: String?
}

public enum ModelVerificationError: Error, LocalizedError, Sendable {
    case directoryNotFound(String)
    case missingRequiredFile(String)
    case unsafePath(String)
    case symlinkRejected(String)
    case sha256FormatError(String)
    case sha256Mismatch(path: String, expected: String, actual: String)

    public var errorDescription: String? {
        switch self {
        case .directoryNotFound(let p):
            return "Model directory not found or not a directory: \(p)"
        case .missingRequiredFile(let f):
            return "Missing required file in model directory: \(f)"
        case .unsafePath(let p):
            return "Unsafe relative path in weights.sha256: \(p)"
        case .symlinkRejected(let p):
            return "Symlink rejected in model directory: \(p)"
        case .sha256FormatError(let line):
            return "Malformed line in weights.sha256: \(line)"
        case .sha256Mismatch(let path, let expected, let actual):
            return "Weight SHA-256 mismatch for '\(path)': expected \(expected), got \(actual)"
        }
    }
}

/// Validates `--model-dir` structure (`config.json`, `tokenizer.json`, `preprocessor_config.json`,
/// `*.safetensors`, `action_dfa.bin`, and `weights.sha256` per ML-ADR-0006 / ML-ADR-0010, exit code `3`).
public enum WeightDirectoryVerifier {
    public static func verify(modelDirPath: String) throws -> VerifiedModelDirectory {
        let rootURL = URL(fileURLWithPath: modelDirPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ModelVerificationError.directoryNotFound(rootURL.path)
        }

        let requiredSingle = [
            "config.json",
            "tokenizer.json",
            "preprocessor_config.json",
            "action_dfa.bin",
        ]
        for rel in requiredSingle {
            let fileURL = rootURL.appendingPathComponent(rel)
            try ensureRegularFileNoSymlink(fileURL)
        }

        let topItems = try FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let safetensors = topItems
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !safetensors.isEmpty else {
            throw ModelVerificationError.missingRequiredFile("*.safetensors")
        }
        for stURL in safetensors {
            try ensureRegularFileNoSymlink(stURL)
        }

        let weightsSHAURL = rootURL.appendingPathComponent("weights.sha256")
        var verifiedCount = 0
        var hasManifestSHA = false
        if FileManager.default.fileExists(atPath: weightsSHAURL.path) {
            try ensureRegularFileNoSymlink(weightsSHAURL)
            hasManifestSHA = true
            let content = try String(contentsOf: weightsSHAURL, encoding: .utf8)
            for rawLine in content.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let (expectedHash, relPath) = try parseSHA256Line(trimmed)
                let cleanRel = try sanitizeRelativePath(relPath)
                let targetURL = rootURL.appendingPathComponent(cleanRel)
                let actualHash = try computeSHA256NoFollow(fileURL: targetURL)
                guard actualHash == expectedHash else {
                    throw ModelVerificationError.sha256Mismatch(
                        path: cleanRel,
                        expected: expectedHash,
                        actual: actualHash
                    )
                }
                verifiedCount += 1
            }
        }

        // Read optional quant label from config.json.
        var quantLabel: String?
        if let cfgData = try? Data(contentsOf: rootURL.appendingPathComponent("config.json")),
           let cfg = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] {
            if let qProfile = cfg["lumine_quant_profile"] as? String {
                quantLabel = qProfile
            } else if let quant = cfg["quantization"] as? [String: Any],
                      let bits = quant["bits"] as? Int {
                quantLabel = bits == 4 ? "mixed_4_6" : "q\(bits)"
            } else if let dtype = cfg["dtype"] as? String {
                quantLabel = dtype == "bfloat16" ? "bf16" : dtype
            }
        }

        return VerifiedModelDirectory(
            rootURL: rootURL,
            configURL: rootURL.appendingPathComponent("config.json"),
            tokenizerURL: rootURL.appendingPathComponent("tokenizer.json"),
            preprocessorURL: rootURL.appendingPathComponent("preprocessor_config.json"),
            actionDFAURL: rootURL.appendingPathComponent("action_dfa.bin"),
            weightsSHA256URL: hasManifestSHA ? weightsSHAURL : nil,
            safetensorURLs: safetensors,
            verifiedFileCount: verifiedCount,
            modelSlug: rootURL.lastPathComponent,
            quantLabel: quantLabel
        )
    }

    public static func writeWeightsSHA256Manifest(in rootURL: URL) throws -> URL {
        let items = try FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        let sortedFiles = items
            .filter { url in
                let name = url.lastPathComponent
                guard name != "weights.sha256" else { return false }
                let rv = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return rv?.isRegularFile == true && rv?.isSymbolicLink != true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var lines: [String] = []
        lines.reserveCapacity(sortedFiles.count)
        for fileURL in sortedFiles {
            let digest = try computeSHA256NoFollow(fileURL: fileURL)
            lines.append("\(digest)  \(fileURL.lastPathComponent)")
        }
        let manifestURL = rootURL.appendingPathComponent("weights.sha256")
        let body = lines.joined(separator: "\n") + "\n"
        try body.write(to: manifestURL, atomically: true, encoding: .utf8)
        return manifestURL
    }

    public static func computeSHA256NoFollow(fileURL: URL) throws -> String {
        do {
            return try HardwareAndSecurityGuards.sha256RegularFileNoFollow(atPath: fileURL.path)
        } catch GuardError.metallibSymlinkRejected(let p) {
            throw ModelVerificationError.symlinkRejected(p)
        } catch {
            throw ModelVerificationError.missingRequiredFile(fileURL.lastPathComponent)
        }
    }

    private static func ensureRegularFileNoSymlink(_ url: URL) throws {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw ModelVerificationError.missingRequiredFile(url.lastPathComponent)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw ModelVerificationError.symlinkRejected(url.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw ModelVerificationError.missingRequiredFile(url.lastPathComponent)
        }
    }

    private static func parseSHA256Line(_ line: String) throws -> (hash: String, path: String) {
        // Supports standard `shasum -a 256` format: `<64hex>  <path>` or `<64hex> *<path>` or `<64hex> <path>`.
        guard line.count >= 66 else {
            throw ModelVerificationError.sha256FormatError(line)
        }
        let idx64 = line.index(line.startIndex, offsetBy: 64)
        let hashPart = String(line[..<idx64]).lowercased()
        guard hashPart.unicodeScalars.allSatisfy({
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }) else {
            throw ModelVerificationError.sha256FormatError(line)
        }
        var rest = String(line[idx64...])
        guard rest.hasPrefix(" ") || rest.hasPrefix("\t") else {
            throw ModelVerificationError.sha256FormatError(line)
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("*") {
            rest.removeFirst()
        }
        guard !rest.isEmpty else {
            throw ModelVerificationError.sha256FormatError(line)
        }
        return (hashPart, rest)
    }

    private static func sanitizeRelativePath(_ rel: String) throws -> String {
        let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw ModelVerificationError.unsafePath(rel)
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("") || segments.contains(".") || segments.contains("..") {
            throw ModelVerificationError.unsafePath(rel)
        }
        return trimmed
    }
}
