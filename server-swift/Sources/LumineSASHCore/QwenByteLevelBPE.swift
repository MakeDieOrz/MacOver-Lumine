// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Pure-Swift HuggingFace ByteLevel BPE tokenizer compatible with Qwen3.5 / Lumine2 `tokenizer.json`.
public final class QwenByteLevelBPE: @unchecked Sendable {
    public struct AddedToken: Sendable, Codable {
        public let id: Int
        public let content: String
        public let special: Bool
    }

    public let vocabSize: Int
    public let tokenizerJSONSHA256: String

    private let tokenToID: [String: Int32]
    private let idToTokenString: [Int32: String]
    private let idToBytes: [Int32: Data]
    private let mergeRanks: [String: Int]
    private let specialTokens: [String: Int32]
    private let sortedSpecialStrings: [String]
    private let reservedIDs: Set<Int32>
    private let byteToUnicode: [Character]
    private let unicodeToByte: [Character: UInt8]

    private init(
        vocab: [String: Int],
        merges: [(String, String)],
        addedTokens: [AddedToken],
        explicitVocabSize: Int?,
        rawSHA256: String
    ) throws {
        let (b2u, u2b) = Self.buildByteLevelTables()
        self.byteToUnicode = b2u
        self.unicodeToByte = u2b
        self.tokenizerJSONSHA256 = rawSHA256

        var t2i: [String: Int32] = [:]
        t2i.reserveCapacity(vocab.count + addedTokens.count)
        var i2t: [Int32: String] = [:]
        i2t.reserveCapacity(vocab.count + addedTokens.count)
        var i2b: [Int32: Data] = [:]
        i2b.reserveCapacity(vocab.count + addedTokens.count)

        var maxID = -1
        for (piece, rawID) in vocab {
            let id = Int32(rawID)
            maxID = max(maxID, rawID)
            t2i[piece] = id
            i2t[id] = piece
            if let decoded = Self.decodeByteLevel(piece, map: u2b) {
                i2b[id] = decoded
            }
        }

        var specials: [String: Int32] = [:]
        var reserved: Set<Int32> = []
        for added in addedTokens {
            let id = Int32(added.id)
            maxID = max(maxID, added.id)
            i2t[id] = added.content
            i2b[id] = Data(added.content.utf8)
            if added.special {
                specials[added.content] = id
                reserved.insert(id)
            } else {
                t2i[added.content] = id
            }
        }

        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(merges.count)
        for (idx, pair) in merges.enumerated() {
            ranks["\(pair.0)\u{0000}\(pair.1)"] = idx
        }

        self.tokenToID = t2i
        self.idToTokenString = i2t
        self.idToBytes = i2b
        self.mergeRanks = ranks
        self.specialTokens = specials
        self.sortedSpecialStrings = specials.keys.sorted { $0.count > $1.count }
        self.reservedIDs = reserved
        self.vocabSize = max(explicitVocabSize ?? 0, maxID + 1)
    }

    public static func load(from tokenizerJSONURL: URL, configVocabSize: Int? = nil) throws -> QwenByteLevelBPE {
        let data = try Data(contentsOf: tokenizerJSONURL)
        return try load(from: data, configVocabSize: configVocabSize)
    }

    public static func load(from data: Data, configVocabSize: Int? = nil) throws -> QwenByteLevelBPE {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TokenizerError.invalidFormat("tokenizer.json root must be a JSON object")
        }
        guard let model = root["model"] as? [String: Any],
              (model["type"] as? String) == "BPE",
              let rawVocab = model["vocab"] as? [String: Int] else {
            throw TokenizerError.invalidFormat("Only BPE tokenizer models are supported")
        }
        if let decoder = root["decoder"] as? [String: Any],
           let decoderType = decoder["type"] as? String,
           decoderType != "ByteLevel" {
            throw TokenizerError.invalidFormat("Only ByteLevel BPE decoders are supported (got \(decoderType))")
        }

        var parsedMerges: [(String, String)] = []
        if let rawMerges = model["merges"] as? [Any] {
            parsedMerges.reserveCapacity(rawMerges.count)
            for item in rawMerges {
                if let str = item as? String {
                    let parts = str.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                    if parts.count == 2 {
                        parsedMerges.append((String(parts[0]), String(parts[1])))
                    }
                } else if let pair = item as? [String], pair.count == 2 {
                    parsedMerges.append((pair[0], pair[1]))
                }
            }
        }

        var added: [AddedToken] = []
        if let rawAdded = root["added_tokens"] as? [[String: Any]] {
            added.reserveCapacity(rawAdded.count)
            for entry in rawAdded {
                guard let id = entry["id"] as? Int,
                      let content = entry["content"] as? String else {
                    continue
                }
                let isSpecial = (entry["special"] as? Bool) ?? false
                added.append(AddedToken(id: id, content: content, special: isSpecial))
            }
        }

        return try QwenByteLevelBPE(
            vocab: rawVocab,
            merges: parsedMerges,
            addedTokens: added,
            explicitVocabSize: configVocabSize,
            rawSHA256: digest
        )
    }

    public func tokenID(forSpecial text: String) -> Int32? {
        specialTokens[text]
    }

    /// Encode text using ByteLevel BPE, splitting on registered special tokens when `allowSpecialTokens` is true.
    public func encode(_ text: String, allowSpecialTokens: Bool = true) -> [Int32] {
        guard !text.isEmpty else { return [] }
        if !allowSpecialTokens || sortedSpecialStrings.isEmpty {
            return encodeOrdinary(text)
        }

        var result: [Int32] = []
        var cursor = text.startIndex
        var ordinaryBufferStart = cursor

        while cursor < text.endIndex {
            var matchedSpecial: String?
            for special in sortedSpecialStrings {
                if text[cursor...].hasPrefix(special) {
                    matchedSpecial = special
                    break
                }
            }
            if let matchedSpecial {
                if ordinaryBufferStart < cursor {
                    result.append(contentsOf: encodeOrdinary(String(text[ordinaryBufferStart..<cursor])))
                }
                if let id = specialTokens[matchedSpecial] {
                    result.append(id)
                }
                cursor = text.index(cursor, offsetBy: matchedSpecial.count)
                ordinaryBufferStart = cursor
            } else {
                cursor = text.index(after: cursor)
            }
        }

        if ordinaryBufferStart < text.endIndex {
            result.append(contentsOf: encodeOrdinary(String(text[ordinaryBufferStart..<text.endIndex])))
        }
        return result
    }

    public func decode(_ ids: [Int32], skipSpecialTokens: Bool = false) -> String {
        var bytes = Data()
        bytes.reserveCapacity(ids.count * 4)
        for id in ids {
            if skipSpecialTokens && reservedIDs.contains(id) {
                continue
            }
            if let tokenData = idToBytes[id] {
                bytes.append(tokenData)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Returns registered token raw bytes, reserved special token IDs, and SHA-256 matching Lumine2 `tokenizer_token_bytes`.
    public func tokenBytesTable() -> (tokens: [Int32: Data], reservedIDs: Set<Int32>, tokenizerSHA256: String) {
        (idToBytes, reservedIDs, tokenizerJSONSHA256)
    }

    // MARK: - Internal BPE

    private func encodeOrdinary(_ text: String) -> [Int32] {
        var ids: [Int32] = []
        for chunk in pretokenize(text) {
            var symbols: [String] = []
            symbols.reserveCapacity(chunk.utf8.count)
            for byte in chunk.utf8 {
                symbols.append(String(byteToUnicode[Int(byte)]))
            }
            let merged = applyBPE(symbols)
            for token in merged {
                if let id = tokenToID[token] {
                    ids.append(id)
                } else {
                    // Fallback byte-by-byte when an unknown multi-byte combination lacks a merge.
                    for ch in token {
                        if let byteID = tokenToID[String(ch)] {
                            ids.append(byteID)
                        }
                    }
                }
            }
        }
        return ids
    }

    private func applyBPE(_ input: [String]) -> [String] {
        guard input.count >= 2 else { return input }
        var word = input
        while word.count >= 2 {
            var bestRank = Int.max
            var bestPair: (String, String)?
            for i in 0..<(word.count - 1) {
                let key = "\(word[i])\u{0000}\(word[i + 1])"
                if let rank = mergeRanks[key], rank < bestRank {
                    bestRank = rank
                    bestPair = (word[i], word[i + 1])
                }
            }
            guard let (first, second) = bestPair else { break }

            var nextWord: [String] = []
            nextWord.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i + 1 < word.count, word[i] == first, word[i + 1] == second {
                    nextWord.append(first + second)
                    i += 2
                } else {
                    nextWord.append(word[i])
                    i += 1
                }
            }
            word = nextWord
        }
        return word
    }

    /// Qwen2/Qwen3.5 regex-equivalent pretokenizer using Foundation NSRegularExpression.
    private func pretokenize(_ text: String) -> [String] {
        guard let regex = Self.qwenPretokenizeRegex else {
            return [text]
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var chunks: [String] = []
        chunks.reserveCapacity(matches.count)
        for match in matches {
            chunks.append(ns.substring(with: match.range))
        }
        return chunks
    }

    private static let qwenPretokenizeRegex: NSRegularExpression? = {
        let pattern =
            "(?:'[sS]|'[tT]|'[rR][eE]|'[vV][eE]|'[mM]|'[lL][lL]|'[dD])|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"
        return try? NSRegularExpression(pattern: pattern, options: [])
    }()

    private static func buildByteLevelTables() -> ([Character], [Character: UInt8]) {
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var b2u = [Character](repeating: "\u{0}", count: 256)
        var u2b: [Character: UInt8] = [:]
        u2b.reserveCapacity(256)
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                let ch = Character(scalar)
                b2u[b] = ch
                u2b[ch] = UInt8(b)
            }
        }
        return (b2u, u2b)
    }

    private static func decodeByteLevel(_ piece: String, map: [Character: UInt8]) -> Data? {
        var out = Data()
        out.reserveCapacity(piece.count)
        for ch in piece {
            guard let byte = map[ch] else {
                return nil
            }
            out.append(byte)
        }
        return out
    }
}

public enum TokenizerError: Error, LocalizedError, Sendable {
    case invalidFormat(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let msg):
            return "Invalid tokenizer.json: \(msg)"
        }
    }
}
