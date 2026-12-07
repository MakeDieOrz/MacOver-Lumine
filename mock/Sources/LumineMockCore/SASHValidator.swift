// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation

/// Validated SASH `/v1/chat/completions` request adhering strictly to ML-ADR-0002.
public struct ValidatedChatRequest: Sendable, Equatable {
    public let systemPrompt: String
    public let systemPromptBytes: Data
    public let systemPromptSHA256: String
    public let userImageByteCount: Int
    public let actionOnlyRequested: Bool
    public let includeReasoningContext: Bool
    public let maxTokens: Int
    public let model: String?

    public init(
        systemPrompt: String,
        systemPromptBytes: Data,
        systemPromptSHA256: String,
        userImageByteCount: Int,
        actionOnlyRequested: Bool,
        includeReasoningContext: Bool,
        maxTokens: Int,
        model: String?
    ) {
        self.systemPrompt = systemPrompt
        self.systemPromptBytes = systemPromptBytes
        self.systemPromptSHA256 = systemPromptSHA256
        self.userImageByteCount = userImageByteCount
        self.actionOnlyRequested = actionOnlyRequested
        self.includeReasoningContext = includeReasoningContext
        self.maxTokens = maxTokens
        self.model = model
    }
}

public enum SASHValidationError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidJSON(String)
    case missingMessages
    case invalidMessageCount(Int)
    case invalidSystemRole(String)
    case invalidSystemContent(String)
    case invalidUserRole(String)
    case invalidUserContent(String)
    case userTextNotAllowed
    case invalidImageCount(Int)
    case invalidParameter(String)

    public var code: String {
        switch self {
        case .invalidJSON: return "invalid_json"
        case .missingMessages: return "missing_messages"
        case .invalidMessageCount: return "sash_invalid_message_count"
        case .invalidSystemRole: return "sash_invalid_system_role"
        case .invalidSystemContent: return "sash_invalid_system_content"
        case .invalidUserRole: return "sash_invalid_user_role"
        case .invalidUserContent: return "sash_invalid_user_content"
        case .userTextNotAllowed: return "sash_user_text_forbidden"
        case .invalidImageCount: return "sash_invalid_image_count"
        case .invalidParameter: return "invalid_parameter"
        }
    }

    public var description: String {
        switch self {
        case .invalidJSON(let detail):
            return "Request body is not valid JSON object: \(detail)"
        case .missingMessages:
            return "Request must include a 'messages' array"
        case .invalidMessageCount(let count):
            return "SASH invariant violation: 'messages' must contain exactly 2 messages [system, user], got \(count)"
        case .invalidSystemRole(let role):
            return "SASH invariant violation: messages[0].role must be 'system', got '\(role)'"
        case .invalidSystemContent(let reason):
            return "SASH invariant violation: messages[0].content invalid (\(reason))"
        case .invalidUserRole(let role):
            return "SASH invariant violation: messages[1].role must be 'user', got '\(role)'"
        case .invalidUserContent(let reason):
            return "SASH invariant violation: messages[1].content invalid (\(reason))"
        case .userTextNotAllowed:
            return "SASH invariant violation: user message must be image-only with zero non-empty text"
        case .invalidImageCount(let count):
            return "SASH invariant violation: user message must contain exactly 1 image_url part, got \(count)"
        case .invalidParameter(let detail):
            return "Invalid request parameter: \(detail)"
        }
    }
}

/// Validates SASH wire requests per ML-ADR-0002 (pure Foundation, zero external dependencies).
public enum SASHValidator {
    public static func validate(bodyData: Data) throws -> ValidatedChatRequest {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: bodyData, options: [])
        } catch {
            throw SASHValidationError.invalidJSON(error.localizedDescription)
        }

        guard let root = parsed as? [String: Any] else {
            throw SASHValidationError.invalidJSON("top-level JSON value must be an object")
        }

        guard let messages = root["messages"] as? [[String: Any]] else {
            throw SASHValidationError.missingMessages
        }

        guard messages.count == 2 else {
            throw SASHValidationError.invalidMessageCount(messages.count)
        }

        // Validate messages[0]: system
        let sysMsg = messages[0]
        let sysRole = (sysMsg["role"] as? String) ?? ""
        guard sysRole == "system" else {
            throw SASHValidationError.invalidSystemRole(sysRole)
        }
        guard let systemPrompt = sysMsg["content"] as? String else {
            throw SASHValidationError.invalidSystemContent("must be a UTF-8 string")
        }
        guard !systemPrompt.isEmpty else {
            throw SASHValidationError.invalidSystemContent("must not be empty")
        }
        let systemBytes = Data(systemPrompt.utf8)
        let systemDigest = PureSHA256.hex(systemBytes)

        // Validate messages[1]: user (image-only, zero non-empty text)
        let userMsg = messages[1]
        let userRole = (userMsg["role"] as? String) ?? ""
        guard userRole == "user" else {
            throw SASHValidationError.invalidUserRole(userRole)
        }

        if userMsg["content"] is String {
            throw SASHValidationError.userTextNotAllowed
        }
        guard let parts = userMsg["content"] as? [[String: Any]] else {
            throw SASHValidationError.invalidUserContent("must be an array of content parts containing exactly one image_url")
        }

        var imageCount = 0
        var imageBytes = 0
        for part in parts {
            guard let partType = part["type"] as? String else {
                throw SASHValidationError.invalidUserContent("content part missing 'type'")
            }
            switch partType {
            case "image_url":
                let urlString: String?
                if let nested = part["image_url"] as? [String: Any] {
                    urlString = nested["url"] as? String
                } else if let direct = part["image_url"] as? String {
                    urlString = direct
                } else {
                    urlString = nil
                }
                guard let url = urlString, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SASHValidationError.invalidUserContent("image_url must contain a non-empty 'url' string")
                }
                imageCount += 1
                imageBytes = computeImageURLBytes(url)

            case "text":
                guard let text = part["text"] as? String else {
                    throw SASHValidationError.userTextNotAllowed
                }
                if !text.isEmpty {
                    throw SASHValidationError.userTextNotAllowed
                }

            default:
                throw SASHValidationError.invalidUserContent("unsupported user content part type '\(partType)'")
            }
        }

        guard imageCount == 1 else {
            throw SASHValidationError.invalidImageCount(imageCount)
        }

        // Validate optional boolean parameters (distinguish Bool from Int in NSNumber)
        let actionOnlyRequested = try parseOptionalBool(root["action_only"], name: "action_only") ?? false
        let includeReasoningContext = try parseOptionalBool(root["include_reasoning_context"], name: "include_reasoning_context") ?? false

        if let streamVal = root["stream"] {
            let streamBool = try parseOptionalBool(streamVal, name: "stream") ?? false
            if streamBool {
                throw SASHValidationError.invalidParameter("stream=true is not supported by the deterministic mock server")
            }
        }

        let rawMaxTokens = root["max_completion_tokens"] ?? root["max_tokens"]
        let maxTokens: Int
        if let rawMaxTokens, !(rawMaxTokens is NSNull) {
            if isJSONBool(rawMaxTokens) {
                throw SASHValidationError.invalidParameter("max_tokens must be a positive integer, not boolean")
            }
            if let num = rawMaxTokens as? NSNumber {
                let dVal = num.doubleValue
                let iVal = num.intValue
                guard dVal == Double(iVal), iVal >= 1 else {
                    throw SASHValidationError.invalidParameter("max_tokens must be an integer >= 1")
                }
                maxTokens = iVal
            } else {
                throw SASHValidationError.invalidParameter("max_tokens must be a positive integer")
            }
        } else {
            maxTokens = 512
        }

        let model: String?
        if let rawModel = root["model"], !(rawModel is NSNull) {
            guard let m = rawModel as? String else {
                throw SASHValidationError.invalidParameter("model must be a string")
            }
            model = m
        } else {
            model = nil
        }

        return ValidatedChatRequest(
            systemPrompt: systemPrompt,
            systemPromptBytes: systemBytes,
            systemPromptSHA256: systemDigest,
            userImageByteCount: imageBytes,
            actionOnlyRequested: actionOnlyRequested,
            includeReasoningContext: includeReasoningContext,
            maxTokens: maxTokens,
            model: model
        )
    }

    /// Computes image byte size matching upstream `sash/server.py` `_image_url_bytes`.
    public static func computeImageURLBytes(_ url: String) -> Int {
        if let range = url.range(of: ";base64,") {
            let b64 = url[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            let n = b64.utf8.count
            let pad: Int
            if b64.hasSuffix("==") {
                pad = 2
            } else if b64.hasSuffix("=") {
                pad = 1
            } else {
                pad = 0
            }
            return max(0, (n * 3) / 4 - pad)
        }
        return url.utf8.count
    }

    private static func isJSONBool(_ value: Any) -> Bool {
        guard let num = value as? NSNumber else { return false }
        return CFGetTypeID(num) == CFBooleanGetTypeID()
    }

    private static func parseOptionalBool(_ value: Any?, name: String) throws -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        guard isJSONBool(value), let b = value as? Bool else {
            throw SASHValidationError.invalidParameter("\(name) must be a boolean")
        }
        return b
    }
}

/// Pure-Swift FIPS 180-4 SHA-256 implementation (Foundation-only, zero external dependencies).
public enum PureSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hex(_ data: Data) -> String {
        let digest = hash(Array(data))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func hash(_ message: [UInt8]) -> [UInt8] {
        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        var padded = message
        let bitLen = UInt64(message.count) &* 8
        padded.append(0x80)
        while (padded.count % 64) != 56 {
            padded.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8((bitLen >> UInt64(shift)) & 0xff))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: padded.count, by: 64) {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(padded[b]) << 24)
                    | (UInt32(padded[b + 1]) << 16)
                    | (UInt32(padded[b + 2]) << 8)
                    | UInt32(padded[b + 3])
            }
            for i in 16..<64 {
                let s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
            for i in 0..<64 {
                let s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g; g = f; f = e
                e = d &+ temp1
                d = c; c = b; b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d
            h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h
        }

        var out: [UInt8] = []
        out.reserveCapacity(32)
        for v in [h0, h1, h2, h3, h4, h5, h6, h7] {
            out.append(UInt8((v >> 24) & 0xff))
            out.append(UInt8((v >> 16) & 0xff))
            out.append(UInt8((v >> 8) & 0xff))
            out.append(UInt8(v & 0xff))
        }
        return out
    }

    @inline(__always)
    private static func ror(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }
}
