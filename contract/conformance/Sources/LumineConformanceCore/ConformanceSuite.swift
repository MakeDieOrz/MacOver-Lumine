import Darwin
import Foundation

public struct ConformanceResult: Sendable {
    public let passed: Int
    public let failed: Int
    public let failures: [String]
}

public final class ConformanceSuite {
    public let contractDir: URL
    public let schemasDir: URL
    public let fixturesDir: URL
    public private(set) var schemas: [String: JSONValue] = [:]
    public private(set) var passed = 0
    public private(set) var failed = 0
    public private(set) var failures: [String] = []
    private let quiet: Bool

    public init(contractDir: URL, fixturesDir: URL? = nil, quiet: Bool = false) {
        self.contractDir = contractDir.standardizedFileURL
        self.schemasDir = self.contractDir.appendingPathComponent("schemas", isDirectory: true)
        self.fixturesDir = (fixturesDir ?? self.contractDir.appendingPathComponent("fixtures", isDirectory: true)).standardizedFileURL
        self.quiet = quiet
    }

    public var result: ConformanceResult {
        ConformanceResult(passed: passed, failed: failed, failures: failures)
    }

    private func log(_ msg: String) {
        if !quiet {
            print(msg)
            fflush(stdout)
        }
    }

    @discardableResult
    public func check(_ name: String, _ block: () throws -> Void) -> Bool {
        do {
            try block()
            passed += 1
            log("  [PASS] \(name)")
            return true
        } catch {
            failed += 1
            let msg = "\(name): \(error)"
            failures.append(msg)
            log("  [FAIL] \(msg)")
            return false
        }
    }

    private func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition {
            throw ConformanceError(message())
        }
    }

    private func requireSchema(_ instance: JSONValue, schemaName: String, label: String = "") throws {
        guard let schema = schemas[schemaName] else {
            throw ConformanceError("Schema not loaded: \(schemaName)")
        }
        let errs = JSONSchemaValidator.validate(instance, against: schema)
        if !errs.isEmpty {
            let prefix = label.isEmpty ? "" : "\(label): "
            throw ConformanceError("\(prefix)schema \(schemaName) failed:\n  - " + errs.joined(separator: "\n  - "))
        }
    }

    public func loadSchemas() throws {
        let expected = [
            "health-response.schema.json",
            "chat-completions-request.schema.json",
            "chat-completions-response.schema.json",
            "handshake-ready.schema.json",
            "stderr-event.schema.json",
            "manifest.schema.json",
            "index.schema.json",
            "signature-envelope.schema.json",
            "public-keys.schema.json",
            "recommend-quant-response.schema.json",
            "convert-weights-summary.schema.json",
        ]
        for fname in expected {
            let url = schemasDir.appendingPathComponent(fname)
            try require(FileManager.default.fileExists(atPath: url.path), "Missing schema file: \(url.path)")
            let data = try Data(contentsOf: url)
            let parsed = try JSONValue.parse(data: data)
            try require(
                parsed["$schema"]?.stringValue == "https://json-schema.org/draft/2020-12/schema",
                "\(fname) missing Draft 2020-12 $schema"
            )
            try require(
                !(parsed["$id"]?.stringValue ?? "").isEmpty,
                "\(fname) missing $id"
            )
            schemas[fname] = parsed
        }
    }

    private func sampleImageURI() -> String {
        let b64URL = fixturesDir.appendingPathComponent("sample_frame_1x1.b64")
        if let str = try? String(contentsOf: b64URL, encoding: .utf8) {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQcGgAAAFkAOHHE8n2AAAAAElFTkSuQmCC"
    }

    private func buildTurnRequest(
        systemPrompt: String,
        imageURI: String,
        actionOnly: Bool? = nil,
        includeReasoningContext: Bool? = nil
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "messages": .array([
                .object([
                    "role": .string("system"),
                    "content": .string(systemPrompt),
                ]),
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("image_url"),
                            "image_url": .object([
                                "url": .string(imageURI),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            "max_tokens": .integer(512),
        ]
        if let actionOnly = actionOnly {
            obj["action_only"] = .bool(actionOnly)
        }
        if let includeReasoningContext = includeReasoningContext {
            obj["include_reasoning_context"] = .bool(includeReasoningContext)
        }
        return .object(obj)
    }

    // MARK: - Stage 1: Offline Schema, OpenAPI & CC0 Fixture Validation

    public func runOfflineValidation() {
        log("=== Offline Schema, OpenAPI & CC0 Fixture Validation ===")

        check("Load JSON Schemas (Draft 2020-12)") {
            try self.loadSchemas()
        }
        guard !schemas.isEmpty else { return }

        check("Validate contract/openapi.yaml coverage") {
            let openAPIURL = self.contractDir.appendingPathComponent("openapi.yaml")
            try self.require(FileManager.default.fileExists(atPath: openAPIURL.path), "Missing contract/openapi.yaml")
            let text = try String(contentsOf: openAPIURL, encoding: .utf8)
            for token in [
                "openapi: 3.1.0",
                "/health:",
                "/reset:",
                "/v1/chat/completions:",
                "\"409\":",
                "action_only:",
                "include_reasoning_context:",
                "reasoning_context:",
                "image_ref",
                "STOP_IDS = [248078",
                "bearerAuth:",
            ] {
                try self.require(text.contains(token), "openapi.yaml missing required token '\(token)'")
            }
        }

        check("Validate contract/schemas/exit-codes.json") {
            let url = self.schemasDir.appendingPathComponent("exit-codes.json")
            try self.require(FileManager.default.fileExists(atPath: url.path), "Missing exit-codes.json")
            let data = try Data(contentsOf: url)
            let parsed = try JSONValue.parse(data: data)
            guard let codes = parsed["codes"]?.arrayValue else {
                throw ConformanceError("exit-codes.json missing 'codes' array")
            }
            var seen: Set<Int> = []
            for entry in codes {
                guard let code = entry["code"]?.intValue else {
                    throw ConformanceError("exit-codes.json entry missing integer code")
                }
                seen.insert(code)
                try self.require(!(entry["name"]?.stringValue ?? "").isEmpty, "Missing name for exit \(code)")
                try self.require(!(entry["description"]?.stringValue ?? "").isEmpty, "Missing description for exit \(code)")
            }
            try self.require(seen == Set([0, 2, 3, 4, 5, 6]), "Unexpected exit codes: \(seen.sorted())")
        }

        check("Verify CC0 fixture manifest SHA-256 integrity") {
            let manifestURL = self.fixturesDir.appendingPathComponent("manifest.json")
            try self.require(FileManager.default.fileExists(atPath: manifestURL.path), "Missing fixture manifest: \(manifestURL.path)")
            let manifest = try JSONValue.parse(data: Data(contentsOf: manifestURL))
            try self.require(manifest["license"]?.stringValue == "CC0-1.0", "Fixture manifest license must be CC0-1.0")
            guard let files = manifest["files"]?.arrayValue, files.count >= 10 else {
                throw ConformanceError("Fixture manifest has too few file entries")
            }

            var indexed: Set<String> = []
            let fm = FileManager.default
            for entry in files {
                guard let rel = entry["path"]?.stringValue,
                      let expectedSHA = entry["sha256"]?.stringValue,
                      let expectedSize = entry["size"]?.intValue
                else {
                    throw ConformanceError("Malformed fixture manifest entry: \(entry)")
                }
                indexed.insert(rel)
                let fURL = self.fixturesDir.appendingPathComponent(rel)
                let attrs = try fm.attributesOfItem(atPath: fURL.path)
                let fType = attrs[.type] as? FileAttributeType
                try self.require(fType == .typeRegular, "Fixture '\(rel)' must be a regular file (not symlink/dir)")
                let raw = try Data(contentsOf: fURL)
                let actualSHA = SHA256Digest.hex(of: raw)
                try self.require(actualSHA == expectedSHA, "SHA-256 mismatch on \(rel): expected \(expectedSHA), got \(actualSHA)")
                try self.require(raw.count == expectedSize, "Size mismatch on \(rel): expected \(expectedSize), got \(raw.count)")
            }
            try self.require(indexed.contains("LICENSE-CC0"), "LICENSE-CC0 must be indexed in manifest.json")

            var diskPaths: Set<String> = []
            if let enumerator = fm.enumerator(at: self.fixturesDir, includingPropertiesForKeys: [.isRegularFileKey]) {
                let basePrefix = self.fixturesDir.path.hasSuffix("/") ? self.fixturesDir.path : self.fixturesDir.path + "/"
                for case let itemURL as URL in enumerator {
                    let vals = try itemURL.resourceValues(forKeys: [.isRegularFileKey])
                    if vals.isRegularFile == true && itemURL.lastPathComponent != "manifest.json" {
                        let stdPath = itemURL.standardizedFileURL.path
                        if stdPath.hasPrefix(basePrefix) {
                            diskPaths.insert(String(stdPath.dropFirst(basePrefix.count)))
                        }
                    }
                }
            }
            let extra = diskPaths.subtracting(indexed).sorted()
            try self.require(extra.isEmpty, "Unindexed files in fixtures dir: \(extra)")
        }

        check("Validate health & completion response fixtures against schemas") {
            let hi = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("health_instant.json")))
            try self.requireSchema(hi, schemaName: "health-response.schema.json", label: "health_instant.json")
            try self.require(hi["reasoning"]?.boolValue == false, "health_instant must have reasoning=false")

            let hr = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("health_reasoning.json")))
            try self.requireSchema(hr, schemaName: "health-response.schema.json", label: "health_reasoning.json")
            try self.require(hr["reasoning"]?.boolValue == true, "health_reasoning must have reasoning=true")
            try self.require(hr["reasoning_history_rounds"]?.intValue != nil, "health_reasoning must include reasoning_history_rounds")

            if var hrBadObj = hr.objectValue {
                hrBadObj.removeValue(forKey: "reasoning_history_rounds")
                let errs = JSONSchemaValidator.validate(.object(hrBadObj), against: self.schemas["health-response.schema.json"]!)
                try self.require(!errs.isEmpty, "health-response.schema.json must reject reasoning=true without reasoning_history_rounds")
            }

            let ir = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("instant_turn_response.json")))
            try self.requireSchema(ir, schemaName: "chat-completions-response.schema.json", label: "instant_turn_response.json")
            let irContent = ir["choices"]?[0]?["message"]?["content"]?.stringValue ?? ""
            _ = try ActionGrammar.parseAndValidate(irContent, requireExactSixSlices: true, forbidThought: true)

            let rr = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("reasoning_turn_response.json")))
            try self.requireSchema(rr, schemaName: "chat-completions-response.schema.json", label: "reasoning_turn_response.json")
            let rrContent = rr["choices"]?[0]?["message"]?["content"]?.stringValue ?? ""
            let parsedRR = try ActionGrammar.parseAndValidate(rrContent, requireExactSixSlices: true, forbidThought: false)
            try self.require(!(parsedRR.thought ?? "").isEmpty, "reasoning_turn_response must include thought")
            let firstType = rr["reasoning_context"]?["history"]?[0]?[0]?["content"]?[0]?["type"]?.stringValue
            try self.require(firstType == "image_ref", "reasoning_turn_response history must use image_ref placeholder")
        }

        check("Validate instant_turns.json & reasoning_turns.json grammar + STOP_IDS") {
            for (fname, expectedReasoning) in [("instant_turns.json", false), ("reasoning_turns.json", true)] {
                let script = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent(fname)))
                try self.require(script["reasoning"]?.boolValue == expectedReasoning, "\(fname) reasoning flag mismatch")
                let stopIDs = (script["stop_ids"]?.arrayValue ?? []).compactMap { $0.intValue }
                try self.require(stopIDs == ActionGrammar.stopIDs, "\(fname) stop_ids must be [248078, 248046]")
                try self.require(script["obs_fps"]?.intValue == 5 && script["action_fps"]?.intValue == 30, "\(fname) FPS mismatch")
                try self.require(script["slices_per_turn"]?.intValue == 6, "\(fname) slices_per_turn must be 6")

                guard let turns = script["turns"]?.arrayValue, turns.count >= 2 else {
                    throw ConformanceError("\(fname) must contain at least 2 turns")
                }
                var seenStops: Set<Int> = []
                var sawThought = false
                for turn in turns {
                    let stopID = turn["stop_token_id"]?.intValue ?? -1
                    try self.require(ActionGrammar.stopIDs.contains(stopID), "\(fname) invalid stop_token_id \(stopID)")
                    seenStops.insert(stopID)

                    let content = turn["content"]?.stringValue ?? ""
                    let aoContent = turn["action_only_content"]?.stringValue ?? ""
                    let parsed = try ActionGrammar.parseAndValidate(content, requireExactSixSlices: true, forbidThought: !expectedReasoning)
                    if expectedReasoning && turn["has_thought"]?.boolValue == true {
                        try self.require(parsed.thought == turn["thought"]?.stringValue, "\(fname) thought text mismatch")
                        sawThought = true
                    }
                    let parsedAO = try ActionGrammar.parseAndValidate(aoContent, requireExactSixSlices: true, forbidThought: true)
                    let exp = turn["expected_slices"]
                    let expDx = exp?["dx"]?.intValue
                    let expDy = exp?["dy"]?.intValue
                    let expWheel = exp?["wheel"]?.intValue
                    let expKeys = (exp?["keys"]?.arrayValue ?? []).map { slice in
                        (slice.arrayValue ?? []).compactMap { $0.stringValue }
                    }
                    try self.require(parsed.dx == expDx && parsed.dy == expDy && parsed.wheel == expWheel, "\(fname) mouse mismatch")
                    try self.require(parsed.keySlices == expKeys, "\(fname) keys mismatch")
                    try self.require(
                        parsedAO.dx == parsed.dx && parsedAO.dy == parsed.dy && parsedAO.wheel == parsed.wheel && parsedAO.keySlices == parsed.keySlices,
                        "\(fname) action_only_content mismatch"
                    )
                }
                try self.require(seenStops == Set(ActionGrammar.stopIDs), "\(fname) must exercise both STOP_IDS")
                if expectedReasoning {
                    try self.require(sawThought, "reasoning_turns.json must include at least one thought turn")
                }
            }
        }

        check("Validate SASH request schema (positive + all negative cases)") {
            let validReq = self.buildTurnRequest(
                systemPrompt: "Synthetic SASH system prompt.\n<instruction>Walk forward</instruction>",
                imageURI: self.sampleImageURI(),
                actionOnly: false,
                includeReasoningContext: true
            )
            try self.requireSchema(validReq, schemaName: "chat-completions-request.schema.json", label: "valid SASH request")

            let inv = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("invalid_sash_requests.json")))
            guard let cases = inv["cases"]?.arrayValue, cases.count >= 6 else {
                throw ConformanceError("Expected >= 6 invalid SASH cases")
            }
            for item in cases {
                let name = item["name"]?.stringValue ?? "unnamed"
                guard let req = item["request"] else {
                    throw ConformanceError("Case '\(name)' missing request")
                }
                let errs = JSONSchemaValidator.validate(req, against: self.schemas["chat-completions-request.schema.json"]!)
                try self.require(!errs.isEmpty, "Invalid SASH case '\(name)' unexpectedly passed request schema")
            }
        }

        check("Validate handshake & stderr JSONL IPC fixtures") {
            for fname in ["handshake_tcp.json", "handshake_unix.json"] {
                let raw = try String(contentsOf: self.fixturesDir.appendingPathComponent(fname), encoding: .utf8)
                let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
                try self.require(lines.count == 1, "\(fname) must be strictly single-line JSON")
                let obj = try JSONValue.parse(string: String(lines[0]))
                try self.requireSchema(obj, schemaName: "handshake-ready.schema.json", label: fname)
            }

            let badBoth: JSONValue = .object([
                "ready": .bool(true), "port": .integer(8000), "unixSocket": .string("/tmp/a.sock"),
                "protocolVersion": .string("1.0"), "pid": .integer(10),
            ])
            let badNeither: JSONValue = .object([
                "ready": .bool(true), "port": .null, "unixSocket": .null,
                "protocolVersion": .string("1.0"), "pid": .integer(10),
            ])
            try self.require(!JSONSchemaValidator.validate(badBoth, against: self.schemas["handshake-ready.schema.json"]!).isEmpty, "Handshake schema must reject both port & unixSocket")
            try self.require(!JSONSchemaValidator.validate(badNeither, against: self.schemas["handshake-ready.schema.json"]!).isEmpty, "Handshake schema must reject neither port nor unixSocket")

            let jsonlRaw = try String(contentsOf: self.fixturesDir.appendingPathComponent("stderr_lifecycle.jsonl"), encoding: .utf8)
            let jsonlLines = jsonlRaw.split(separator: "\n", omittingEmptySubsequences: true)
            try self.require(jsonlLines.count >= 5, "stderr_lifecycle.jsonl must have >= 5 events")
            for (idx, line) in jsonlLines.enumerated() {
                let ev = try JSONValue.parse(string: String(line))
                try self.requireSchema(ev, schemaName: "stderr-event.schema.json", label: "stderr_lifecycle.jsonl:\(idx + 1)")
            }
        }

        check("Validate manifest.schema.json & index.schema.json (positive + negative)") {
            let shaA = String(repeating: "a", count: 64)
            let shaB = String(repeating: "b", count: 64)
            let shaC = String(repeating: "c", count: 64)
            let cdhashA = String(repeating: "1", count: 40)
            let revSHA = "64536d015fde3c5b519b05b314ada4c64beb646f"

            let sampleWeights: JSONValue = .array([
                .object([
                    "modelId": .string("LumineResearch/Lumine2"),
                    "revision": .string(revSHA),
                    "quant": .string("mixed_4_6"),
                    "minMemoryGB": .integer(24),
                    "actionDfaSha256": .string(shaC),
                    "shards": .array([
                        .object(["path": .string("config.json"), "sha256": .string(shaA), "size": .integer(2855)]),
                        .object(["path": .string("action_dfa.bin"), "sha256": .string(shaC), "size": .integer(65536)]),
                    ]),
                ]),
            ])

            let sampleManifest: JSONValue = .object([
                "id": .string("lumine"),
                "version": .string("0.2.0"),
                "protocolVersion": .string("1.0"),
                "minHostVersion": .string("1.2.2"),
                "arch": .string("arm64"),
                "keyId": .string("key-2026-01"),
                "metallibSha256": .string(shaA),
                "executables": .array([
                    .object(["path": .string("bin/macover-lumine-server"), "cdhash": .string(cdhashA)]),
                ]),
                "files": .array([
                    .object(["path": .string("bin/macover-lumine-server"), "sha256": .string(shaB), "size": .integer(12345), "mode": .string("0755")]),
                ]),
                "weights": sampleWeights,
            ])
            try self.requireSchema(sampleManifest, schemaName: "manifest.schema.json", label: "sample runtime+weights manifest")

            var mockDict = sampleManifest.objectValue!
            mockDict["id"] = .string("lumine-mock")
            mockDict["metallibSha256"] = .null
            mockDict.removeValue(forKey: "weights")
            try self.requireSchema(.object(mockDict), schemaName: "manifest.schema.json", label: "sample mock manifest")

            var badDict = mockDict
            badDict["executables"] = .array([.object(["path": .string("../escape"), "cdhash": .string("deadbeef")])])
            try self.require(
                !JSONSchemaValidator.validate(.object(badDict), against: self.schemas["manifest.schema.json"]!).isEmpty,
                "manifest.schema.json must reject path traversal & short cdhash"
            )

            let sampleIndex: JSONValue = .object([
                "schemaVersion": .string("1.0"),
                "id": .string("lumine"),
                "keyId": .string("key-2026-01"),
                "generatedAt": .string("2026-12-07T08:00:00Z"),
                "notAfter": .string("2027-06-07T08:00:00Z"),
                "latest": .string("0.2.0"),
                "versions": .array([
                    .object([
                        "version": .string("0.2.0"),
                        "protocolVersion": .string("1.0"),
                        "minHostVersion": .string("1.2.2"),
                        "arch": .string("arm64"),
                        "archiveUrl": .string("https://example.invalid/lumine-0.2.0-arm64.tar.gz"),
                        "archiveSha256": .string(shaA),
                        "archiveSize": .integer(1_048_576),
                        "manifestUrl": .string("https://example.invalid/manifest-0.2.0.json"),
                        "manifestSigUrl": .string("https://example.invalid/manifest-0.2.0.json.sig"),
                        "manifestSha256": .string(shaB),
                        "cdhashes": .array([.string(cdhashA)]),
                        "channel": .string("mock"),
                    ]),
                ]),
                "revoked": .object([
                    "versions": .array([.string("0.0.1")]),
                    "cdhashes": .array([.string(String(repeating: "0", count: 40))]),
                    "keyIds": .array([.string("key-2025-old")]),
                ]),
                "publicKeys": .array([
                    .object([
                        "keyId": .string("key-2026-01"),
                        "algorithm": .string("Ed25519"),
                        "role": .string("current"),
                        "publicKeyBase64": .string(String(repeating: "A", count: 43) + "="),
                    ]),
                    .object([
                        "keyId": .string("key-2026-02"),
                        "algorithm": .string("Ed25519"),
                        "role": .string("next"),
                        "publicKeyBase64": .string(String(repeating: "B", count: 43) + "="),
                    ]),
                ]),
                "weights": sampleWeights,
            ])
            try self.requireSchema(sampleIndex, schemaName: "index.schema.json", label: "sample release index")

            var badIndex = sampleIndex.objectValue!
            badIndex.removeValue(forKey: "notAfter")
            try self.require(
                !JSONSchemaValidator.validate(.object(badIndex), against: self.schemas["index.schema.json"]!).isEmpty,
                "index.schema.json must require notAfter"
            )
        }

        check("Validate signature-envelope.schema.json & public-keys.schema.json (positive + negative)") {
            let validSig: JSONValue = .object([
                "algorithm": .string("ed25519"),
                "keyId": .string("key-2026-01"),
                "signature": .string(String(repeating: "A", count: 86) + "=="),
            ])
            try self.requireSchema(validSig, schemaName: "signature-envelope.schema.json", label: "valid signature envelope")

            let badSig: JSONValue = .object([
                "algorithm": .string("rsa"),
                "keyId": .string("key-2026-01"),
                "signature": .string("short"),
            ])
            try self.require(
                !JSONSchemaValidator.validate(badSig, against: self.schemas["signature-envelope.schema.json"]!).isEmpty,
                "signature-envelope.schema.json must reject non-ed25519 / malformed signature"
            )

            let validKeys: JSONValue = .array([
                .object([
                    "keyId": .string("key-2026-01"),
                    "algorithm": .string("Ed25519"),
                    "role": .string("current"),
                    "publicKeyBase64": .string(String(repeating: "A", count: 43) + "="),
                ]),
                .object([
                    "keyId": .string("key-2026-02"),
                    "algorithm": .string("Ed25519"),
                    "role": .string("next"),
                    "publicKeyBase64": .string(String(repeating: "B", count: 43) + "="),
                    "notAfter": .string("2027-06-07T08:00:00Z"),
                ]),
            ])
            try self.requireSchema(validKeys, schemaName: "public-keys.schema.json", label: "valid dual public keys")
            try self.require(
                !JSONSchemaValidator.validate(.array([]), against: self.schemas["public-keys.schema.json"]!).isEmpty,
                "public-keys.schema.json must reject empty array"
            )
        }

        check("Validate recommend-quant-response.schema.json & convert-weights-summary.schema.json (positive + negative)") {
            let validRec: JSONValue = .object([
                "physicalMemoryGB": .integer(32),
                "recommendedQuant": .string("q6"),
                "supportedQuants": .array([.string("mixed_4_6"), .string("q6"), .string("q8"), .string("bf16")]),
                "zeroDerivativeDistribution": .bool(true),
            ])
            try self.requireSchema(validRec, schemaName: "recommend-quant-response.schema.json", label: "valid recommend-quant")

            let badRec: JSONValue = .object([
                "physicalMemoryGB": .integer(32),
                "recommendedQuant": .string("q6"),
                "supportedQuants": .array([.string("q6")]),
                "zeroDerivativeDistribution": .bool(false),
            ])
            try self.require(
                !JSONSchemaValidator.validate(badRec, against: self.schemas["recommend-quant-response.schema.json"]!).isEmpty,
                "recommend-quant-response.schema.json must require zeroDerivativeDistribution=true"
            )

            let validConv: JSONValue = .object([
                "outputDir": .string("/Users/test/ModelRoot/Lumine2-64536d01-q6"),
                "quant": .string("q6"),
                "shardCount": .integer(4),
                "tensorCount": .integer(512),
                "quantizedTensorCount": .integer(240),
                "outputBytes": .integer(8_500_000_000),
                "actionDfaSha256": .string(String(repeating: "a", count: 64)),
                "weightsSha256Path": .string("/Users/test/ModelRoot/Lumine2-64536d01-q6/weights.sha256"),
                "verifiedFileCount": .integer(11),
                "deletedSource": .bool(true),
            ])
            try self.requireSchema(validConv, schemaName: "convert-weights-summary.schema.json", label: "valid convert-weights summary")

            let badConv: JSONValue = .object([
                "outputDir": .string("/tmp/out"),
                "quant": .string("int2"),
                "shardCount": .integer(0),
                "tensorCount": .integer(1),
                "quantizedTensorCount": .integer(0),
                "outputBytes": .integer(10),
                "actionDfaSha256": .string("short"),
                "weightsSha256Path": .string("/tmp/out/weights.sha256"),
                "verifiedFileCount": .integer(1),
                "deletedSource": .bool(false),
            ])
            try self.require(
                !JSONSchemaValidator.validate(badConv, against: self.schemas["convert-weights-summary.schema.json"]!).isEmpty,
                "convert-weights-summary.schema.json must reject invalid quant/sha256/shardCount"
            )
        }
    }

    // MARK: - Stage 2: Live HTTP Wire v1 Suite

    private final class ResponseSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<HTTPWireResponse, Error>?
        func set(_ r: Result<HTTPWireResponse, Error>) {
            lock.lock()
            value = r
            lock.unlock()
        }
        func get() -> Result<HTTPWireResponse, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    public func runHTTPWireSuite(
        client: HTTPWireClient,
        label: String,
        expectAuth: Bool,
        expectReasoning: Bool?,
        expectConcurrency409: Bool,
        strictSASH400: Bool = true
    ) {
        log("=== Wire v1 HTTP Conformance (\(label)) ===")
        let imageURI = sampleImageURI()
        let sysPromptA = "Synthetic MacOver-Lumine Conformance System Prompt.\n<instruction>Move toward target marker A</instruction>"
        let sysPromptB = "Synthetic MacOver-Lumine Conformance System Prompt.\n<instruction>Move toward target marker B</instruction>"

        if expectAuth {
            check("[\(label)] Reject missing/wrong Bearer token with 401") {
                let turnBody = self.buildTurnRequest(systemPrompt: sysPromptA, imageURI: imageURI)
                for (method, path, body) in [
                    ("GET", "/health", nil as JSONValue?),
                    ("POST", "/reset", nil as JSONValue?),
                    ("POST", "/v1/chat/completions", turnBody as JSONValue?),
                ] {
                    let resp = try client.request(method: method, path: path, body: body, auth: .none)
                    try self.require(resp.statusCode == 401, "\(method) \(path) without Authorization expected 401, got \(resp.statusCode)")
                }
                let wrong = try client.request(method: "GET", path: "/health", auth: .rawHeader("Bearer wrong-token-value"))
                try self.require(wrong.statusCode == 401, "GET /health with wrong Bearer expected 401, got \(wrong.statusCode)")
            }
        }

        var serverReasoning = false

        check("[\(label)] GET /health schema & mode fields") {
            let resp = try client.request(method: "GET", path: "/health")
            try self.require(resp.statusCode == 200, "GET /health expected 200, got \(resp.statusCode) (\(resp.bodyString.prefix(200)))")
            guard let json = resp.json else {
                throw ConformanceError("GET /health did not return valid JSON")
            }
            try self.requireSchema(json, schemaName: "health-response.schema.json", label: "GET /health")
            serverReasoning = json["reasoning"]?.boolValue ?? false
            if let exp = expectReasoning {
                try self.require(serverReasoning == exp, "Expected reasoning=\(exp), got \(serverReasoning)")
            }
            if serverReasoning {
                try self.require((json["reasoning_history_rounds"]?.intValue ?? -1) >= 0, "Reasoning server must report reasoning_history_rounds")
            }
        }

        check("[\(label)] POST /reset clears session") {
            let resp = try client.request(method: "POST", path: "/reset")
            try self.require(resp.statusCode == 200, "POST /reset expected 200, got \(resp.statusCode) (\(resp.bodyString.prefix(200)))")
            try self.require(resp.json?["status"]?.stringValue == "ok", "Unexpected /reset body: \(resp.bodyString)")
        }

        check("[\(label)] Valid 2-message turns (+ reasoning_context.history image_ref)") {
            let req0 = self.buildTurnRequest(
                systemPrompt: sysPromptA,
                imageURI: imageURI,
                includeReasoningContext: serverReasoning ? true : nil
            )
            let r0 = try client.request(method: "POST", path: "/v1/chat/completions", body: req0)
            try self.require(r0.statusCode == 200, "Turn 0 expected 200, got \(r0.statusCode) (\(r0.bodyString.prefix(250)))")
            guard let j0 = r0.json else { throw ConformanceError("Turn 0 invalid JSON") }
            try self.requireSchema(j0, schemaName: "chat-completions-response.schema.json", label: "turn 0")
            let content0 = j0["choices"]?[0]?["message"]?["content"]?.stringValue ?? ""
            let parsed0 = try ActionGrammar.parseAndValidate(content0, requireExactSixSlices: true, forbidThought: !serverReasoning)
            if let stopID = j0["stop_token_id"]?.intValue {
                try self.require(ActionGrammar.stopIDs.contains(stopID), "Unexpected stop_token_id: \(stopID)")
            }
            if serverReasoning {
                try self.require(j0["reasoning_context"]?["history"]?.arrayValue != nil, "Reasoning turn 0 missing reasoning_context.history")
            }

            let req1 = self.buildTurnRequest(
                systemPrompt: sysPromptA,
                imageURI: imageURI,
                includeReasoningContext: serverReasoning ? true : nil
            )
            let r1 = try client.request(method: "POST", path: "/v1/chat/completions", body: req1)
            try self.require(r1.statusCode == 200, "Turn 1 expected 200, got \(r1.statusCode) (\(r1.bodyString.prefix(250)))")
            guard let j1 = r1.json else { throw ConformanceError("Turn 1 invalid JSON") }
            try self.requireSchema(j1, schemaName: "chat-completions-response.schema.json", label: "turn 1")
            let content1 = j1["choices"]?[0]?["message"]?["content"]?.stringValue ?? ""
            _ = try ActionGrammar.parseAndValidate(content1, requireExactSixSlices: true, forbidThought: !serverReasoning)

            if serverReasoning {
                guard let hist1 = j1["reasoning_context"]?["history"]?.arrayValue else {
                    throw ConformanceError("Reasoning turn 1 missing reasoning_context.history")
                }
                if !(parsed0.thought ?? "").isEmpty {
                    try self.require(hist1.count >= 1, "Expected >=1 reasoning episode in history after thought turn 0")
                    guard let pair = hist1[0].arrayValue, pair.count == 2 else {
                        throw ConformanceError("history[0] must be a 2-element [user, assistant] pair")
                    }
                    try self.require(pair[0]["role"]?.stringValue == "user", "history[0][0] must have role 'user'")
                    let parts = pair[0]["content"]?.arrayValue ?? []
                    try self.require(
                        parts.contains(where: { $0["type"]?.stringValue == "image_ref" }),
                        "Expected image_ref placeholder in reasoning_context.history, got \(parts)"
                    )
                    try self.require(
                        !parts.contains(where: {
                            $0["type"]?.stringValue == "image_url" && ($0["image_url"]?["url"]?.stringValue ?? "").contains("base64,")
                        }),
                        "Raw base64 image must not be echoed when include_reasoning_context_images is false"
                    )
                    try self.require(
                        pair[1]["role"]?.stringValue == "assistant" && pair[1]["content"]?.stringValue == content0,
                        "history[0][1] assistant content should match turn 0 reply"
                    )
                }
            }
        }

        check("[\(label)] system_prompt_changed triggers session reset") {
            let reqChanged = self.buildTurnRequest(
                systemPrompt: sysPromptB,
                imageURI: imageURI,
                includeReasoningContext: serverReasoning ? true : nil
            )
            let r = try client.request(method: "POST", path: "/v1/chat/completions", body: reqChanged)
            try self.require(r.statusCode == 200, "Changed prompt turn expected 200, got \(r.statusCode) (\(r.bodyString.prefix(250)))")
            guard let json = r.json else { throw ConformanceError("Changed prompt invalid JSON") }
            try self.requireSchema(json, schemaName: "chat-completions-response.schema.json", label: "changed prompt turn")
            if serverReasoning {
                guard let hist = json["reasoning_context"]?["history"]?.arrayValue else {
                    throw ConformanceError("Missing reasoning_context after prompt change")
                }
                try self.require(hist.isEmpty, "Expected reasoning_context.history == [] after system_prompt_changed reset, got \(hist)")
            }
            let h = try client.request(method: "GET", path: "/health")
            try self.require(h.statusCode == 200, "GET /health after prompt change failed")
            if let ep = h.json?["episode_turns"]?.intValue {
                try self.require(ep == 1, "Expected episode_turns==1 after system_prompt_changed reset, got \(ep)")
            }
            if let ct = h.json?["cached_turns"]?.intValue {
                try self.require(ct == 1, "Expected cached_turns==1 after system_prompt_changed reset, got \(ct)")
            }
        }

        if serverReasoning {
            check("[\(label)] action_only over non-empty reasoning history returns HTTP 409 (ActionOnlyViolation)") {
                let reqConflict = self.buildTurnRequest(systemPrompt: sysPromptB, imageURI: imageURI, actionOnly: true)
                let rConflict = try client.request(method: "POST", path: "/v1/chat/completions", body: reqConflict)
                try self.require(
                    rConflict.statusCode == 409,
                    "action_only=true with non-empty reasoning history expected HTTP 409, got \(rConflict.statusCode) (\(rConflict.bodyString.prefix(200)))"
                )
                if let j = rConflict.json {
                    try self.require(j["detail"] != nil || j["error"] != nil, "409 ActionOnlyViolation must include 'detail' or 'error': \(j)")
                }
            }
        }

        check("[\(label)] action_only suppresses thoughts and validates grammar") {
            let resetResp = try client.request(method: "POST", path: "/reset")
            try self.require(resetResp.statusCode == 200, "POST /reset before action_only expected 200, got \(resetResp.statusCode)")
            let req = self.buildTurnRequest(systemPrompt: sysPromptA, imageURI: imageURI, actionOnly: true)
            let r = try client.request(method: "POST", path: "/v1/chat/completions", body: req)
            try self.require(r.statusCode == 200, "action_only turn expected 200, got \(r.statusCode) (\(r.bodyString.prefix(250)))")
            guard let json = r.json else { throw ConformanceError("action_only invalid JSON") }
            try self.requireSchema(json, schemaName: "chat-completions-response.schema.json", label: "action_only turn")
            let content = json["choices"]?[0]?["message"]?["content"]?.stringValue ?? ""
            _ = try ActionGrammar.parseAndValidate(content, requireExactSixSlices: true, forbidThought: true)
            if let dp = json["decoder_policy"] {
                try self.require(dp["action_only_effective"]?.boolValue == true, "decoder_policy not effective")
            }
        }

        if strictSASH400 {
            check("[\(label)] Reject invalid SASH requests with HTTP 400") {
                let inv = try JSONValue.parse(data: Data(contentsOf: self.fixturesDir.appendingPathComponent("invalid_sash_requests.json")))
                guard let cases = inv["cases"]?.arrayValue else {
                    throw ConformanceError("invalid_sash_requests.json missing cases")
                }
                for item in cases {
                    let name = item["name"]?.stringValue ?? "unnamed"
                    let expectedStatus = item["expected_status"]?.intValue ?? 400
                    guard let req = item["request"] else { continue }
                    let r = try client.request(method: "POST", path: "/v1/chat/completions", body: req)
                    try self.require(
                        r.statusCode == expectedStatus,
                        "Case '\(name)' expected HTTP \(expectedStatus), got \(r.statusCode) (\(r.bodyString.prefix(200)))"
                    )
                    if let j = r.json {
                        try self.require(j["detail"] != nil || j["error"] != nil, "Case '\(name)' error JSON should contain 'detail' or 'error': \(j)")
                    }
                }
            }
        }

        if expectConcurrency409 {
            check("[\(label)] Single concurrency slot rejects parallel request with HTTP 409") {
                let resetResp = try client.request(method: "POST", path: "/reset")
                try self.require(resetResp.statusCode == 200, "POST /reset before 409 test failed")
                let req = self.buildTurnRequest(systemPrompt: sysPromptA, imageURI: imageURI)
                let slotA = ResponseSlot()
                let started = DispatchSemaphore(value: 0)
                let doneA = DispatchSemaphore(value: 0)

                DispatchQueue.global(qos: .userInitiated).async {
                    started.signal()
                    do {
                        let r = try client.request(method: "POST", path: "/v1/chat/completions", body: req)
                        slotA.set(.success(r))
                    } catch {
                        slotA.set(.failure(error))
                    }
                    doneA.signal()
                }

                _ = started.wait(timeout: .now() + 2.0)
                Thread.sleep(forTimeInterval: 0.08)

                let respB = try client.request(method: "POST", path: "/v1/chat/completions", body: req)
                guard doneA.wait(timeout: .now() + 10.0) == .success, let resA = slotA.get() else {
                    throw ConformanceError("Concurrent request A did not finish in time")
                }
                let respA = try resA.get()
                let statuses = [respA.statusCode, respB.statusCode].sorted()
                try self.require(
                    statuses == [200, 409],
                    "Expected one 200 and one 409 for concurrent requests, got A=\(respA.statusCode) B=\(respB.statusCode)"
                )
                let resp409 = respB.statusCode == 409 ? respB : respA
                try self.require(
                    resp409.json?["detail"] != nil || resp409.json?["error"] != nil,
                    "409 response must be JSON with 'detail' or 'error', got \(resp409.bodyString)"
                )
            }
        }
    }

    // MARK: - Stage 3: Subprocess IPC & Lifecycle Suite (--server-bin)

    private func verifyShutdownIPC(
        managed: ManagedServerProcess,
        requiredEvents: [String]
    ) throws {
        let (exitCode, stdoutLines, stderrLines) = try managed.closeStdinAndWait(timeoutSeconds: 5.0)
        try require(exitCode == 0, "Expected exit code 0 on stdin EOF, got \(exitCode) (stderr=\(stderrLines.suffix(10)))")
        try require(
            stdoutLines.count == 1,
            "stdout must contain strictly 1 handshake line and nothing else, got \(stdoutLines.count) lines: \(stdoutLines)"
        )
        try require(!stdoutLines[0].contains(managed.token), "SECURITY VIOLATION: Bearer token leaked in stdout!")
        try require(!stderrLines.isEmpty, "Expected structured JSONL events on stderr, got none")

        var seenEvents: Set<String> = []
        for (idx, line) in stderrLines.enumerated() {
            try require(!line.contains(managed.token), "SECURITY VIOLATION: Bearer token leaked in stderr line \(idx + 1)!")
            let ev: JSONValue
            do {
                ev = try JSONValue.parse(string: line)
            } catch {
                throw ConformanceError("stderr line \(idx + 1) is not valid JSON (\(error)): \(line)")
            }
            try requireSchema(ev, schemaName: "stderr-event.schema.json", label: "stderr line \(idx + 1)")
            if let evName = ev["event"]?.stringValue {
                seenEvents.insert(evName)
            }
        }

        for reqEv in requiredEvents {
            try require(
                seenEvents.contains(reqEv),
                "Expected stderr JSONL event '\(reqEv)' not observed (seen=\(seenEvents.sorted()))"
            )
        }
    }

    public func runServerBinarySuite(serverBinaryPath: String, concurrencyDelayMs: Int = 350) {
        log("=== Subprocess IPC & Lifecycle Conformance (\(serverBinaryPath)) ===")

        guard FileManager.default.isExecutableFile(atPath: serverBinaryPath) else {
            check("[IPC] Locate executable server binary") {
                throw ConformanceError("Executable server binary not found: \(serverBinaryPath)")
            }
            return
        }

        // 1. Unknown CLI flag -> exit code 2
        check("[IPC] Unknown CLI flag exits with code 2") {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: serverBinaryPath)
            proc.arguments = ["--nonexistent-conformance-flag-xyz"]
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            let outCollector = PipeLineCollector()
            let errCollector = PipeLineCollector()
            outCollector.startReading(handle: outPipe.fileHandleForReading, skipEmpty: true)
            errCollector.startReading(handle: errPipe.fileHandleForReading, skipEmpty: true)
            try proc.run()
            try? inPipe.fileHandleForWriting.close()
            try self.require(ManagedServerProcess.waitWithTimeout(proc, seconds: 5.0), "Unknown-flag invocation hung")
            outCollector.waitForEOF(timeoutSeconds: 2.0)
            errCollector.waitForEOF(timeoutSeconds: 2.0)
            let errLines = errCollector.lines()
            try self.require(
                proc.terminationStatus == 2,
                "Unknown CLI flag must exit with code 2 (ML-ADR-0003), got \(proc.terminationStatus) (stderr=\(errLines))"
            )
            try self.require(outCollector.lines().isEmpty, "Invalid-args failure must not print to stdout: \(outCollector.lines())")
            for (idx, ln) in errLines.enumerated() {
                let ev: JSONValue
                do {
                    ev = try JSONValue.parse(string: ln)
                } catch {
                    throw ConformanceError("invalid-args stderr line \(idx + 1) is not valid JSON (\(error)): \(ln)")
                }
                try self.requireSchema(ev, schemaName: "stderr-event.schema.json", label: "invalid-args stderr:\(idx + 1)")
            }
        }

        // 2. TCP 127.0.0.1:0 — Instant mode
        let tokenTCP = TempSocketHelper.randomBearerToken(prefix: "ml-tok-tcp-")
        let tcpArgs = [
            "--port", "0",
            "--reasoning", "false",
            "--idle-reset-secs", "3600",
            "--fixtures-dir", fixturesDir.path,
        ]
        var managedTCP: ManagedServerProcess?
        defer { managedTCP?.forceTerminateIfRunning() }

        let tcpStarted = check("[IPC/TCP] Spawn, stdin Bearer token, single-line stdout handshake") {
            let m = try ManagedServerProcess.spawnAndHandshake(
                binaryPath: serverBinaryPath,
                arguments: tcpArgs,
                token: tokenTCP,
                handshakeSchema: self.schemas["handshake-ready.schema.json"]!
            )
            try self.require(
                m.handshake["port"]?.intValue != nil && m.handshake["unixSocket"]?.isNull == true,
                "TCP mode handshake must have integer port and null unixSocket: \(m.handshake)"
            )
            managedTCP = m
        }

        if tcpStarted, let m = managedTCP, let port = m.handshake["port"]?.intValue {
            let tcpClient = HTTPWireClient(transport: .tcp(host: "127.0.0.1", port: port, basePath: ""), token: tokenTCP)
            runHTTPWireSuite(
                client: tcpClient,
                label: "TCP Instant",
                expectAuth: true,
                expectReasoning: false,
                expectConcurrency409: false,
                strictSASH400: true
            )
            check("[IPC/TCP] stdin EOF -> exit 0, stderr JSONL valid, zero token leakage") {
                try self.verifyShutdownIPC(
                    managed: m,
                    requiredEvents: ["ready", "system_prompt_changed", "reset", "shutdown"]
                )
            }
            managedTCP = nil
        }

        // 3. Unix Domain Socket (short /tmp/ml-sock-XXXXXXXX/s.sock) — Reasoning mode + 409 slot test
        do {
            let (sockDir, sockPath) = try TempSocketHelper.makeShortSocketPath()
            defer { try? FileManager.default.removeItem(at: sockDir) }

            let tokenUDS = TempSocketHelper.randomBearerToken(prefix: "ml-tok-uds-")
            var udsArgs = [
                "--unix-socket", sockPath,
                "--reasoning", "true",
                "--idle-reset-secs", "3600",
                "--fixtures-dir", fixturesDir.path,
            ]
            if concurrencyDelayMs > 0 {
                udsArgs.append(contentsOf: ["--simulate-delay-ms", String(concurrencyDelayMs)])
            }

            var managedUDS: ManagedServerProcess?
            defer { managedUDS?.forceTerminateIfRunning() }

            let udsStarted = check("[IPC/UDS] Spawn on 0700 Unix Domain Socket + stdout handshake") {
                let m = try ManagedServerProcess.spawnAndHandshake(
                    binaryPath: serverBinaryPath,
                    arguments: udsArgs,
                    token: tokenUDS,
                    handshakeSchema: self.schemas["handshake-ready.schema.json"]!
                )
                guard m.handshake["port"]?.isNull == true, let hsSock = m.handshake["unixSocket"]?.stringValue else {
                    throw ConformanceError("UDS mode handshake must have null port and non-empty unixSocket: \(m.handshake)")
                }
                let expectedReal = URL(fileURLWithPath: sockPath).resolvingSymlinksInPath().path
                let actualReal = URL(fileURLWithPath: hsSock).resolvingSymlinksInPath().path
                try self.require(actualReal == expectedReal, "Handshake unixSocket '\(hsSock)' != requested '\(sockPath)'")
                try self.require(FileManager.default.fileExists(atPath: sockPath), "Unix socket file not created at \(sockPath)")
                managedUDS = m
            }

            if udsStarted, let m = managedUDS {
                let udsClient = HTTPWireClient(transport: .unixSocket(path: sockPath), token: tokenUDS)
                runHTTPWireSuite(
                    client: udsClient,
                    label: "UDS Reasoning",
                    expectAuth: true,
                    expectReasoning: true,
                    expectConcurrency409: concurrencyDelayMs > 0,
                    strictSASH400: true
                )
                check("[IPC/UDS] stdin EOF -> exit 0, socket cleanup, stderr JSONL valid, zero token leakage") {
                    try self.verifyShutdownIPC(
                        managed: m,
                        requiredEvents: ["ready", "system_prompt_changed", "reset", "shutdown"]
                    )
                    try self.require(
                        !FileManager.default.fileExists(atPath: sockPath),
                        "Unix Domain Socket file should be unlinked on clean exit: \(sockPath)"
                    )
                }
                managedUDS = nil
            }
        } catch {
            check("[IPC/UDS] Setup short 0700 temp socket dir") {
                throw error
            }
        }
    }
}

// MARK: - CLI Entry Point

public enum ConformanceCLI {
    public static func discoverContractDir(explicit: String?, fixturesDir: String?) -> URL {
        let fm = FileManager.default
        if let explicit = explicit {
            return URL(fileURLWithPath: explicit, isDirectory: true).standardizedFileURL
        }
        if let fixturesDir = fixturesDir {
            let candidate = URL(fileURLWithPath: fixturesDir, isDirectory: true).standardizedFileURL.deletingLastPathComponent()
            if fm.fileExists(atPath: candidate.appendingPathComponent("schemas").path) {
                return candidate
            }
        }
        let cwdContract = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true).appendingPathComponent("contract", isDirectory: true)
        if fm.fileExists(atPath: cwdContract.appendingPathComponent("schemas").path) {
            return cwdContract
        }
        // Fallback relative to package source location: .../contract/conformance/Sources/...
        let srcURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LumineConformanceCore
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // conformance
            .deletingLastPathComponent() // contract
        return srcURL.standardizedFileURL
    }

    public static func run(arguments: [String]) -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)

        var validateOnly = false
        var serverBin: String?
        var baseURL: String?
        var contractDirArg: String?
        var fixturesDirArg: String?
        var token: String?
        var concurrencyDelayMs = 350
        var skipStrictSASH400 = false

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "-h", "--help":
                printUsage()
                return 0
            case "--validate-schemas-only":
                validateOnly = true
                i += 1
            case "--skip-strict-sash-400":
                skipStrictSASH400 = true
                i += 1
            case "--server-bin":
                guard i + 1 < arguments.count else { fputs("ERROR: --server-bin requires a path\n", stderr); return 2 }
                serverBin = arguments[i + 1]
                i += 2
            case "--base-url":
                guard i + 1 < arguments.count else { fputs("ERROR: --base-url requires a URL\n", stderr); return 2 }
                baseURL = arguments[i + 1]
                i += 2
            case "--contract-dir":
                guard i + 1 < arguments.count else { fputs("ERROR: --contract-dir requires a path\n", stderr); return 2 }
                contractDirArg = arguments[i + 1]
                i += 2
            case "--fixtures-dir":
                guard i + 1 < arguments.count else { fputs("ERROR: --fixtures-dir requires a path\n", stderr); return 2 }
                fixturesDirArg = arguments[i + 1]
                i += 2
            case "--token":
                guard i + 1 < arguments.count else { fputs("ERROR: --token requires a value\n", stderr); return 2 }
                token = arguments[i + 1]
                i += 2
            case "--concurrency-delay-ms":
                guard i + 1 < arguments.count, let ms = Int(arguments[i + 1]), ms >= 0 else {
                    fputs("ERROR: --concurrency-delay-ms requires a non-negative integer\n", stderr)
                    return 2
                }
                concurrencyDelayMs = ms
                i += 2
            default:
                fputs("ERROR: Unknown argument: \(arg)\n", stderr)
                printUsage()
                return 2
            }
        }

        let modeCount = (validateOnly ? 1 : 0) + (serverBin != nil ? 1 : 0) + (baseURL != nil ? 1 : 0)
        if modeCount != 1 {
            fputs("ERROR: Specify exactly one of --validate-schemas-only, --server-bin <path>, or --base-url <url>\n", stderr)
            printUsage()
            return 2
        }

        let contractURL = discoverContractDir(explicit: contractDirArg, fixturesDir: fixturesDirArg)
        let fixturesURL = fixturesDirArg.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        let suite = ConformanceSuite(contractDir: contractURL, fixturesDir: fixturesURL)

        suite.runOfflineValidation()

        if let bin = serverBin {
            let resolvedBin = URL(fileURLWithPath: bin).standardizedFileURL.path
            suite.runServerBinarySuite(serverBinaryPath: resolvedBin, concurrencyDelayMs: concurrencyDelayMs)
        } else if let urlStr = baseURL {
            do {
                let client = try HTTPWireClient.fromBaseURL(urlStr, token: token)
                suite.runHTTPWireSuite(
                    client: client,
                    label: "Base URL (\(urlStr))",
                    expectAuth: token != nil,
                    expectReasoning: nil,
                    expectConcurrency409: false,
                    strictSASH400: !skipStrictSASH400
                )
            } catch {
                suite.check("Initialize --base-url client") { throw error }
            }
        }

        let res = suite.result
        print("\nSummary: \(res.passed) passed, \(res.failed) failed")
        if res.failed > 0 {
            print("Failures:")
            for f in res.failures {
                print("  - \(f)")
            }
            return 1
        }
        return 0
    }

    private static func printUsage() {
        let usage = """
        Usage: lumine-conformance <mode> [options]

        Modes (pick exactly one):
          --validate-schemas-only            Offline OpenAPI, JSON Schema, exit-codes, and CC0 fixture validation
          --server-bin <path>                Full subprocess IPC + TCP + Unix Domain Socket Wire v1 conformance
          --base-url <url>                   HTTP Wire v1 conformance against an already-running server

        Options:
          --contract-dir <path>              Path to contract/ directory (auto-discovered if omitted)
          --fixtures-dir <path>              Path to CC0 fixtures directory (default: <contract-dir>/fixtures)
          --token <bearer>                   Bearer token for --base-url mode
          --concurrency-delay-ms <int>       Passed to --simulate-delay-ms in UDS 409 test (default: 350; 0 disables)
          --skip-strict-sash-400             Skip strict 400 checks in --base-url mode
        """
        print(usage)
    }
}
