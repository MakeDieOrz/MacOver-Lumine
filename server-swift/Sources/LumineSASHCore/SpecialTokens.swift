// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation

/// Special tokens and decoding stop/boundary constants matching LumineResearch/Lumine2 (`server/sash/special_tokens.py`).
public enum SpecialTokens {
    public static let imStart = "<|im_start|>"
    public static let imEnd = "<|im_end|>"
    public static let visionStart = "<|vision_start|>"
    public static let visionEnd = "<|vision_end|>"
    public static let imagePad = "<|image_pad|>"
    public static let thinkStart = "<think>"
    public static let thinkEnd = "</think>"
    public static let actionStart = "<|action_start|>"
    public static let actionEnd = "<|action_end|>"
    public static let actionSep = "<|action_sep|>"
    public static let thoughtStart = "<|thought_start|>"
    public static let thoughtEnd = "<|thought_end|>"

    public static let newlineID: Int32 = 198
    public static let imEndID: Int32 = 248_046
    public static let visionStartID: Int32 = 248_053
    public static let visionEndID: Int32 = 248_054
    public static let imagePadID: Int32 = 248_056
    public static let thinkStartID: Int32 = 248_068
    public static let thinkEndID: Int32 = 248_069
    public static let actionStartID: Int32 = 248_077
    public static let actionEndID: Int32 = 248_078
    public static let thoughtStartID: Int32 = 248_080
    public static let thoughtEndID: Int32 = 248_081

    /// Reasoning phase: `<|thought_start|>` opens it; any of these closes it.
    public static let phaseCloseIDs: [Int32] = [
        thoughtEndID,
        actionStartID,
        actionEndID,
        imEndID,
    ]

    /// STOP_IDS = [248078, 248046] (`<|action_end|>`, `<|im_end|>`). Never use config.json's eos_token_id=248044.
    public static let stopIDs: [Int32] = [
        actionEndID,
        imEndID,
    ]

    /// Tokens forbidden when `action_only=true` (SASH `action_only_v1`).
    public static let actionOnlyForbiddenMarkers: [String] = [
        thinkStart,
        thinkEnd,
        thoughtStart,
        thoughtEnd,
    ]

    public static let actionOnlyForbiddenIDs: [Int32] = [
        thinkStartID,
        thinkEndID,
        thoughtStartID,
        thoughtEndID,
    ]

    public static let canonicalMarkers: [String] = [
        actionStart,
        actionEnd,
        actionSep,
        thoughtStart,
        thoughtEnd,
        imEnd,
    ]
}

/// Resolved per-checkpoint token IDs. On full Lumine2/Qwen3.5 checkpoints these match `SpecialTokens.*ID` verbatim.
public struct ResolvedTokenIDs: Sendable, Equatable {
    public let imStart: Int32
    public let imEnd: Int32
    public let visionStart: Int32
    public let visionEnd: Int32
    public let imagePad: Int32
    public let thinkStart: Int32
    public let thinkEnd: Int32
    public let actionStart: Int32
    public let actionEnd: Int32
    public let actionSep: Int32
    public let thoughtStart: Int32
    public let thoughtEnd: Int32
    public let newline: Int32
    public let stopIDs: Set<Int32>
    public let actionOnlyForbiddenIDs: Set<Int32>
    public let phaseCloseIDs: Set<Int32>
    public let matchesCanonicalLumine2IDs: Bool

    public init(tokenizer: QwenByteLevelBPE, requireCanonicalLumine2IDs: Bool) throws {
        func lookup(_ text: String, expected: Int32? = nil) throws -> Int32 {
            if text == "\n" {
                let encoded = tokenizer.encode(text, allowSpecialTokens: false)
                guard encoded.count == 1 else {
                    throw SpecialTokenError.mismatch("Newline '\\n' encoded to \(encoded.count) tokens instead of 1")
                }
                if requireCanonicalLumine2IDs, let expected, encoded[0] != expected {
                    throw SpecialTokenError.mismatch("Token '\\n' expected id \(expected), got \(encoded[0])")
                }
                return encoded[0]
            }
            guard let id = tokenizer.tokenID(forSpecial: text) else {
                throw SpecialTokenError.missing(text)
            }
            if requireCanonicalLumine2IDs, let expected, id != expected {
                throw SpecialTokenError.mismatch("Token '\(text)' expected id \(expected), got \(id)")
            }
            return id
        }

        self.imStart = try lookup(SpecialTokens.imStart)
        self.imEnd = try lookup(SpecialTokens.imEnd, expected: SpecialTokens.imEndID)
        self.visionStart = try lookup(SpecialTokens.visionStart, expected: SpecialTokens.visionStartID)
        self.visionEnd = try lookup(SpecialTokens.visionEnd, expected: SpecialTokens.visionEndID)
        self.imagePad = try lookup(SpecialTokens.imagePad, expected: SpecialTokens.imagePadID)
        self.thinkStart = try lookup(SpecialTokens.thinkStart, expected: SpecialTokens.thinkStartID)
        self.thinkEnd = try lookup(SpecialTokens.thinkEnd, expected: SpecialTokens.thinkEndID)
        self.actionStart = try lookup(SpecialTokens.actionStart, expected: SpecialTokens.actionStartID)
        self.actionEnd = try lookup(SpecialTokens.actionEnd, expected: SpecialTokens.actionEndID)
        self.actionSep = try lookup(SpecialTokens.actionSep)
        self.thoughtStart = try lookup(SpecialTokens.thoughtStart, expected: SpecialTokens.thoughtStartID)
        self.thoughtEnd = try lookup(SpecialTokens.thoughtEnd, expected: SpecialTokens.thoughtEndID)
        self.newline = try lookup("\n", expected: SpecialTokens.newlineID)
        self.stopIDs = [actionEnd, imEnd]
        self.actionOnlyForbiddenIDs = [thinkStart, thinkEnd, thoughtStart, thoughtEnd]
        self.phaseCloseIDs = [thoughtEnd, actionStart, actionEnd, imEnd]
        self.matchesCanonicalLumine2IDs =
            imEnd == SpecialTokens.imEndID &&
            visionStart == SpecialTokens.visionStartID &&
            visionEnd == SpecialTokens.visionEndID &&
            imagePad == SpecialTokens.imagePadID &&
            thinkStart == SpecialTokens.thinkStartID &&
            thinkEnd == SpecialTokens.thinkEndID &&
            actionStart == SpecialTokens.actionStartID &&
            actionEnd == SpecialTokens.actionEndID &&
            thoughtStart == SpecialTokens.thoughtStartID &&
            thoughtEnd == SpecialTokens.thoughtEndID &&
            newline == SpecialTokens.newlineID
    }
}

public enum SpecialTokenError: Error, LocalizedError, Sendable {
    case missing(String)
    case mismatch(String)

    public var errorDescription: String? {
        switch self {
        case .missing(let token):
            return "Missing required Lumine2 special token in tokenizer: \(token)"
        case .mismatch(let detail):
            return "Special token ID mismatch: \(detail)"
        }
    }
}
