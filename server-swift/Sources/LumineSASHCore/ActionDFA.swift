// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CryptoKit
import Foundation

/// Byte-level action/thought DFA grammar matching `LumineResearch/Lumine2/server/sash/protocol/action_grammar.py`,
/// including deterministic binary `action_dfa.bin` serialization (`MLDFA001`).
public struct CompiledActionDFA: Sendable {
    public static let invalidState: Int32 = -1

    public static let allowedKeys: [String] = [
        "LB", "RB", "MB",
        "Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine",
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
        "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
        "Caps", "Esc", "Alt", "Ctrl", "Shift", "RAlt", "RCtrl", "RShift",
        "Space", "Tab", "Backspace", "Enter",
        "PrintScreen", "Insert", "Delete",
        "Home", "End", "PageUp", "PageDown", "Left", "Up", "Right", "Down",
        ";", "=", ",", "-", ".", "/", "`", "[", "\\", "]", "'",
    ]

    public let stateCount: Int
    public let columnCount: Int
    public let vocabSize: Int
    public let initialState: Int32
    public let thoughtState: Int32
    public let tokenizerSHA256: String

    /// Compact `[stateCount * columnCount]` row-major `Int16` transitions (`-1` means invalid).
    public let transitions: [Int16]
    /// Sorted vocab IDs forming the transition columns (`count == columnCount`).
    public let tokenIDs: [Int32]
    /// Dense lookup `[vocabSize] -> column index` (`-1` if absent).
    public let tokenToColumn: [Int32]
    /// Non-special ordinary token flags (`[vocabSize]`).
    public let ordinaryTokenMask: [Bool]
    /// Sorted union of vocab IDs reachable from any action state (compact sparse action head rows).
    public let actionUnionIDs: [Int32]
    /// Per-state flags (`[stateCount]`).
    public let reasoningStates: [Bool]
    public let actionStates: [Bool]
    public let completeStates: [Bool]
    /// Resolved marker IDs in canonical order `[AS, AE, SEP, TS, TE, IM_END]`.
    public let markerIDs: [String: Int32]

    private let actionUnionIndexLookup: [Int32: Int]
    private let forbiddenTokenIDs: Set<Int32>

    public init(
        stateCount: Int,
        columnCount: Int,
        vocabSize: Int,
        initialState: Int32,
        thoughtState: Int32,
        tokenizerSHA256: String,
        transitions: [Int16],
        tokenIDs: [Int32],
        tokenToColumn: [Int32],
        ordinaryTokenMask: [Bool],
        actionUnionIDs: [Int32],
        reasoningStates: [Bool],
        actionStates: [Bool],
        completeStates: [Bool],
        markerIDs: [String: Int32]
    ) {
        self.stateCount = stateCount
        self.columnCount = columnCount
        self.vocabSize = vocabSize
        self.initialState = initialState
        self.thoughtState = thoughtState
        self.tokenizerSHA256 = tokenizerSHA256
        self.transitions = transitions
        self.tokenIDs = tokenIDs
        self.tokenToColumn = tokenToColumn
        self.ordinaryTokenMask = ordinaryTokenMask
        self.actionUnionIDs = actionUnionIDs
        self.reasoningStates = reasoningStates
        self.actionStates = actionStates
        self.completeStates = completeStates
        self.markerIDs = markerIDs

        var unionMap: [Int32: Int] = [:]
        unionMap.reserveCapacity(actionUnionIDs.count)
        for (idx, tid) in actionUnionIDs.enumerated() {
            unionMap[tid] = idx
        }
        self.actionUnionIndexLookup = unionMap

        var forbidden: Set<Int32> = []
        if let ts = markerIDs[SpecialTokens.thoughtStart] { forbidden.insert(ts) }
        if let te = markerIDs[SpecialTokens.thoughtEnd] { forbidden.insert(te) }
        self.forbiddenTokenIDs = forbidden
    }

    // MARK: - Runtime Stepping & Masking

    @inline(__always)
    public func nextState(from state: Int32, tokenID: Int32) -> Int32 {
        let s = Int(state)
        let tid = Int(tokenID)
        guard s >= 0, s < stateCount, tid >= 0, tid < vocabSize else {
            return Self.invalidState
        }
        if state == thoughtState && ordinaryTokenMask[tid] {
            return state
        }
        let col = Int(tokenToColumn[tid])
        guard col >= 0 else { return Self.invalidState }
        let target = transitions[s * columnCount + col]
        return target < 0 ? Self.invalidState : Int32(target)
    }

    @inline(__always)
    public func isReasoningState(_ state: Int32) -> Bool {
        let s = Int(state)
        guard s >= 0, s < stateCount else { return false }
        return reasoningStates[s]
    }

    @inline(__always)
    public func isActionState(_ state: Int32) -> Bool {
        let s = Int(state)
        guard s >= 0, s < stateCount else { return false }
        return actionStates[s]
    }

    @inline(__always)
    public func isCompleteState(_ state: Int32) -> Bool {
        let s = Int(state)
        guard s >= 0, s < stateCount else { return false }
        return completeStates[s]
    }

    /// Returns a boolean mask over `actionUnionIDs` for the current action state.
    public func validActionUnionMask(forState state: Int32, actionOnly: Bool) -> [Bool] {
        var mask = [Bool](repeating: false, count: actionUnionIDs.count)
        let s = Int(state)
        guard s >= 0, s < stateCount else { return mask }
        let rowStart = s * columnCount
        for col in 0..<columnCount where transitions[rowStart + col] >= 0 {
            let tid = tokenIDs[col]
            if actionOnly && forbiddenTokenIDs.contains(tid) {
                continue
            }
            if let unionIdx = actionUnionIndexLookup[tid] {
                mask[unionIdx] = true
            }
        }
        return mask
    }

    /// Returns a dense boolean mask over `[0..<vocabSize]` for full-vocab reasoning/initial steps.
    public func validFullVocabMask(
        forState state: Int32,
        actionOnly: Bool,
        extraForbiddenIDs: Set<Int32> = []
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: vocabSize)
        let s = Int(state)
        guard s >= 0, s < stateCount else { return mask }
        if state == thoughtState && !actionOnly {
            mask = ordinaryTokenMask
        }
        let rowStart = s * columnCount
        for col in 0..<columnCount where transitions[rowStart + col] >= 0 {
            let tid = Int(tokenIDs[col])
            mask[tid] = true
        }
        if actionOnly {
            for tid in forbiddenTokenIDs {
                let i = Int(tid)
                if i >= 0 && i < vocabSize { mask[i] = false }
            }
            for tid in extraForbiddenIDs {
                let i = Int(tid)
                if i >= 0 && i < vocabSize { mask[i] = false }
            }
        }
        return mask
    }

    // MARK: - Compiler

    private enum StateKind: Hashable {
        case initial
        case thought
        case expectAction
        case numberStart(field: Int, spaceRun: Int)
        case numberSign(field: Int)
        case numberDigits(field: Int, count: Int)
        case headerDone(spaceRun: Int)
        case slot(index: Int, trieNode: Int, spaceRun: Int)
        case done
        case closed
        case tail(spaceRun: Int)

        var categoryOrder: Int {
            switch self {
            case .initial: return 0
            case .thought: return 1
            case .expectAction: return 2
            case .numberStart: return 3
            case .numberSign: return 4
            case .numberDigits: return 5
            case .headerDone: return 6
            case .slot: return 7
            case .done: return 8
            case .closed: return 9
            case .tail: return 10
            }
        }
    }

    public static func compile(
        from tokenizer: QwenByteLevelBPE,
        allowedKeys: [String] = allowedKeys,
        vocabSize: Int? = nil
    ) throws -> CompiledActionDFA {
        let (tokens, reservedIDs, digest) = tokenizer.tokenBytesTable()
        var markers: [String: Int32] = [:]
        for marker in SpecialTokens.canonicalMarkers {
            let enc = tokenizer.encode(marker, allowSpecialTokens: true)
            guard enc.count == 1, reservedIDs.contains(enc[0]),
                  tokens[enc[0]] == Data(marker.utf8) else {
                throw ActionDFAError.invalidMarker(marker)
            }
            markers[marker] = enc[0]
        }
        return try compile(
            tokens: tokens,
            reservedIDs: reservedIDs,
            markerIDs: markers,
            vocabSize: vocabSize ?? tokenizer.vocabSize,
            tokenizerSHA256: digest,
            allowedKeys: allowedKeys
        )
    }

    public static func compile(
        tokens: [Int32: Data],
        reservedIDs: Set<Int32>,
        markerIDs: [String: Int32],
        vocabSize: Int,
        tokenizerSHA256: String,
        allowedKeys: [String] = allowedKeys
    ) throws -> CompiledActionDFA {
        let sortedKeys = Array(Set(allowedKeys)).sorted()
        guard !sortedKeys.isEmpty else {
            throw ActionDFAError.invalidKey("Empty allowedKeys")
        }

        // Build ASCII key trie.
        var keyChildren: [[UInt8: Int]] = [[:]]
        var keyTerminal: [Bool] = [false]
        var alphabetSet: Set<UInt8> = Set("0123456789+- \r\n".utf8)
        for key in sortedKeys {
            guard key.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else {
                throw ActionDFAError.invalidKey(key)
            }
            var node = 0
            for b in key.utf8 {
                alphabetSet.insert(b)
                if let next = keyChildren[node][b] {
                    node = next
                } else {
                    let newIdx = keyChildren.count
                    keyChildren[node][b] = newIdx
                    keyChildren.append([:])
                    keyTerminal.append(false)
                    node = newIdx
                }
            }
            keyTerminal[node] = true
        }
        let sortedAlphabet = alphabetSet.sorted()

        var states: [StateKind] = []
        var stateToID: [StateKind: Int] = [:]

        func intern(_ state: StateKind) -> Int {
            if let existing = stateToID[state] { return existing }
            let id = states.count
            states.append(state)
            stateToID[state] = id
            return id
        }

        func nextByteState(_ state: StateKind, _ byte: UInt8) -> StateKind? {
            let isDigit = byte >= 48 && byte <= 57
            switch state {
            case .numberStart(let field, _):
                if isDigit { return .numberDigits(field: field, count: 0) }
                if byte == 43 || byte == 45 { return .numberSign(field: field) }
                if byte == 32 { return .numberStart(field: field, spaceRun: 0) }
            case .numberSign(let field):
                if isDigit { return .numberDigits(field: field, count: 0) }
            case .numberDigits(let field, _):
                if isDigit { return .numberDigits(field: field, count: 0) }
                if byte == 32 {
                    return field < 2
                        ? .numberStart(field: field + 1, spaceRun: 0)
                        : .headerDone(spaceRun: 0)
                }
            case .headerDone:
                if byte == 32 { return .headerDone(spaceRun: 0) }
            case .slot(let slotIdx, let node, _):
                if byte == 32 && (node == 0 || keyTerminal[node]) {
                    return .slot(index: slotIdx, trieNode: 0, spaceRun: 0)
                }
                if let child = keyChildren[node][byte] {
                    return .slot(index: slotIdx, trieNode: child, spaceRun: 0)
                }
            case .done, .closed, .tail:
                if byte == 10 || byte == 13 { return .tail(spaceRun: 0) }
            default:
                break
            }
            return nil
        }

        func nextMarkerStates(_ state: StateKind) -> [(Int32, StateKind)] {
            guard let asID = markerIDs[SpecialTokens.actionStart],
                  let aeID = markerIDs[SpecialTokens.actionEnd],
                  let sepID = markerIDs[SpecialTokens.actionSep],
                  let tsID = markerIDs[SpecialTokens.thoughtStart],
                  let teID = markerIDs[SpecialTokens.thoughtEnd],
                  let imEndID = markerIDs[SpecialTokens.imEnd] else {
                return []
            }
            switch state {
            case .initial:
                return [(asID, .numberStart(field: 0, spaceRun: 0)), (tsID, .thought)]
            case .thought:
                return [(teID, .expectAction)]
            case .expectAction:
                return [(asID, .numberStart(field: 0, spaceRun: 0))]
            case .headerDone:
                return [(sepID, .slot(index: 0, trieNode: 0, spaceRun: 0))]
            case .numberDigits(let field, _) where field == 2:
                return [(sepID, .slot(index: 0, trieNode: 0, spaceRun: 0))]
            case .slot(let slotIdx, let node, _) where node == 0 || keyTerminal[node]:
                if slotIdx < 5 {
                    return [(sepID, .slot(index: slotIdx + 1, trieNode: 0, spaceRun: 0))]
                } else {
                    return [(aeID, .done)]
                }
            case .done:
                return [(imEndID, .closed)]
            default:
                return []
            }
        }

        let initialIdx = intern(.initial)
        let thoughtIdx = intern(.thought)
        _ = intern(.expectAction)

        var byteEdges: [[UInt8: Int]] = []
        var markerEdges: [[Int32: Int]] = []
        var idx = 0
        while idx < states.count {
            let st = states[idx]
            var bMap: [UInt8: Int] = [:]
            for b in sortedAlphabet {
                if let target = nextByteState(st, b) {
                    bMap[b] = intern(target)
                }
            }
            var mMap: [Int32: Int] = [:]
            for (mID, target) in nextMarkerStates(st) {
                mMap[mID] = intern(target)
            }
            byteEdges.append(bMap)
            markerEdges.append(mMap)
            idx += 1
        }

        let stateCount = states.count
        let reasoningStates = states.map { if case .thought = $0 { return true }; return false }
        let actionStates = states.map {
            switch $0 {
            case .initial, .thought: return false
            default: return true
            }
        }
        let completeStates = states.map {
            switch $0 {
            case .done, .closed, .tail: return true
            default: return false
            }
        }

        // Build token-byte trie over ordinary ASCII-subset candidate tokens.
        var ordinaryMask = [Bool](repeating: false, count: vocabSize)
        var trieChildren: [[UInt8: Int]] = [[:]]
        var trieLeaves: [[Int32]] = [[]]

        for (tid, piece) in tokens {
            let id = Int(tid)
            guard id >= 0, id < vocabSize else { continue }
            if reservedIDs.contains(tid) { continue }
            ordinaryMask[id] = true
            guard !piece.isEmpty, piece.allSatisfy({ alphabetSet.contains($0) }) else {
                continue
            }
            var node = 0
            for byte in piece {
                if let child = trieChildren[node][byte] {
                    node = child
                } else {
                    let nextNode = trieChildren.count
                    trieChildren[node][byte] = nextNode
                    trieChildren.append([:])
                    trieLeaves.append([])
                    node = nextNode
                }
            }
            trieLeaves[node].append(tid)
        }

        // Compute compact transition rows by walking token-byte trie from each origin state.
        var rows: [[Int32: Int]] = Array(repeating: [:], count: stateCount)
        for origin in 0..<stateCount {
            var row = markerEdges[origin]
            if origin != thoughtIdx {
                var stack: [(node: Int, state: Int)] = [(0, origin)]
                while let top = stack.popLast() {
                    for tid in trieLeaves[top.node] {
                        row[tid] = top.state
                    }
                    for (byte, child) in trieChildren[top.node] {
                        if let target = byteEdges[top.state][byte] {
                            stack.append((child, target))
                        }
                    }
                }
            }
            rows[origin] = row
        }

        var unionSet: Set<Int32> = []
        var actionUnionSet: Set<Int32> = []
        for (stateIdx, row) in rows.enumerated() {
            for tid in row.keys {
                unionSet.insert(tid)
                if actionStates[stateIdx] {
                    actionUnionSet.insert(tid)
                }
            }
        }
        let tokenIDs = unionSet.sorted()
        let actionUnionIDs = actionUnionSet.sorted()
        let columnCount = tokenIDs.count

        var tokenToColumn = [Int32](repeating: Self.invalidState, count: vocabSize)
        for (colIdx, tid) in tokenIDs.enumerated() {
            tokenToColumn[Int(tid)] = Int32(colIdx)
        }

        var transitions = [Int16](repeating: -1, count: stateCount * columnCount)
        for (stateIdx, row) in rows.enumerated() {
            let rowBase = stateIdx * columnCount
            for (tid, target) in row {
                let col = Int(tokenToColumn[Int(tid)])
                transitions[rowBase + col] = Int16(target)
            }
        }

        return CompiledActionDFA(
            stateCount: stateCount,
            columnCount: columnCount,
            vocabSize: vocabSize,
            initialState: Int32(initialIdx),
            thoughtState: Int32(thoughtIdx),
            tokenizerSHA256: tokenizerSHA256,
            transitions: transitions,
            tokenIDs: tokenIDs,
            tokenToColumn: tokenToColumn,
            ordinaryTokenMask: ordinaryMask,
            actionUnionIDs: actionUnionIDs,
            reasoningStates: reasoningStates,
            actionStates: actionStates,
            completeStates: completeStates,
            markerIDs: markerIDs
        )
    }

    // MARK: - Deterministic Binary Serialization (`MLDFA001`)

    private static let binaryMagic: [UInt8] = Array("MLDFA001".utf8)
    private static let binaryFormatVersion: UInt32 = 1

    public func serialize() -> Data {
        var data = Data()
        data.append(contentsOf: Self.binaryMagic)
        Self.appendUInt32(&data, Self.binaryFormatVersion)
        Self.appendUInt32(&data, UInt32(stateCount))
        Self.appendUInt32(&data, UInt32(columnCount))
        Self.appendUInt32(&data, UInt32(vocabSize))
        Self.appendInt32(&data, initialState)
        Self.appendInt32(&data, thoughtState)
        Self.appendUInt32(&data, UInt32(actionUnionIDs.count))

        // 32-byte raw tokenizer SHA-256 + 6 marker IDs in canonical order.
        let shaData = Data(hexString: tokenizerSHA256) ?? Data(repeating: 0, count: 32)
        if shaData.count == 32 {
            data.append(shaData)
        } else {
            data.append(Data(repeating: 0, count: 32))
        }
        for marker in SpecialTokens.canonicalMarkers {
            Self.appendInt32(&data, markerIDs[marker] ?? -1)
        }

        for tid in tokenIDs {
            Self.appendInt32(&data, tid)
        }
        for tid in actionUnionIDs {
            Self.appendInt32(&data, tid)
        }
        // Pack ordinaryTokenMask as LSB-first bitset (`ceil(vocabSize / 8)` bytes).
        let bitsetBytesCount = (vocabSize + 7) / 8
        var bitset = [UInt8](repeating: 0, count: bitsetBytesCount)
        for i in 0..<vocabSize where ordinaryTokenMask[i] {
            bitset[i >> 3] |= UInt8(1 << (i & 7))
        }
        data.append(contentsOf: bitset)

        // State flags: bit 0 = reasoning, bit 1 = action, bit 2 = complete.
        for s in 0..<stateCount {
            var flags: UInt8 = 0
            if reasoningStates[s] { flags |= 1 << 0 }
            if actionStates[s] { flags |= 1 << 1 }
            if completeStates[s] { flags |= 1 << 2 }
            data.append(flags)
        }

        for t in transitions {
            Self.appendInt16(&data, t)
        }
        return data
    }

    public static func load(from url: URL) throws -> CompiledActionDFA {
        let data = try Data(contentsOf: url)
        return try deserialize(from: data)
    }

    public static func deserialize(from data: Data) throws -> CompiledActionDFA {
        var offset = 0
        guard data.count >= 8 + 7 * 4 + 32 + 6 * 4 else {
            throw ActionDFAError.corruptBinary("File truncated")
        }
        guard Array(data[0..<8]) == Self.binaryMagic else {
            throw ActionDFAError.corruptBinary("Invalid magic header (expected MLDFA001)")
        }
        offset = 8

        let version = try readUInt32(data, &offset)
        guard version == Self.binaryFormatVersion else {
            throw ActionDFAError.corruptBinary("Unsupported binary version \(version)")
        }
        let stateCount = Int(try readUInt32(data, &offset))
        let columnCount = Int(try readUInt32(data, &offset))
        let vocabSize = Int(try readUInt32(data, &offset))
        let initialState = try readInt32(data, &offset)
        let thoughtState = try readInt32(data, &offset)
        let actionUnionCount = Int(try readUInt32(data, &offset))

        guard stateCount > 0, vocabSize > 0, columnCount >= 0, actionUnionCount >= 0 else {
            throw ActionDFAError.corruptBinary("Invalid dimensions")
        }

        let shaBytes = data[offset..<(offset + 32)]
        offset += 32
        let shaHex = shaBytes.map { String(format: "%02x", $0) }.joined()

        var markers: [String: Int32] = [:]
        for marker in SpecialTokens.canonicalMarkers {
            markers[marker] = try readInt32(data, &offset)
        }

        let bitsetBytesCount = (vocabSize + 7) / 8
        let expectedRemaining =
            columnCount * 4 +
            actionUnionCount * 4 +
            bitsetBytesCount +
            stateCount +
            stateCount * columnCount * 2
        guard offset + expectedRemaining == data.count else {
            throw ActionDFAError.corruptBinary("Payload length mismatch")
        }

        var tokenIDs: [Int32] = []
        tokenIDs.reserveCapacity(columnCount)
        var tokenToColumn = [Int32](repeating: Self.invalidState, count: vocabSize)
        for col in 0..<columnCount {
            let tid = try readInt32(data, &offset)
            guard tid >= 0, Int(tid) < vocabSize else {
                throw ActionDFAError.corruptBinary("Out-of-range tokenID \(tid)")
            }
            tokenIDs.append(tid)
            tokenToColumn[Int(tid)] = Int32(col)
        }

        var actionUnionIDs: [Int32] = []
        actionUnionIDs.reserveCapacity(actionUnionCount)
        for _ in 0..<actionUnionCount {
            actionUnionIDs.append(try readInt32(data, &offset))
        }

        var ordinaryMask = [Bool](repeating: false, count: vocabSize)
        for i in 0..<vocabSize {
            let byte = data[offset + (i >> 3)]
            ordinaryMask[i] = (byte & UInt8(1 << (i & 7))) != 0
        }
        offset += bitsetBytesCount

        var reasoningStates = [Bool](repeating: false, count: stateCount)
        var actionStates = [Bool](repeating: false, count: stateCount)
        var completeStates = [Bool](repeating: false, count: stateCount)
        for s in 0..<stateCount {
            let flags = data[offset + s]
            reasoningStates[s] = (flags & (1 << 0)) != 0
            actionStates[s] = (flags & (1 << 1)) != 0
            completeStates[s] = (flags & (1 << 2)) != 0
        }
        offset += stateCount

        let transCount = stateCount * columnCount
        var transitions: [Int16] = []
        transitions.reserveCapacity(transCount)
        for _ in 0..<transCount {
            transitions.append(try readInt16(data, &offset))
        }

        return CompiledActionDFA(
            stateCount: stateCount,
            columnCount: columnCount,
            vocabSize: vocabSize,
            initialState: initialState,
            thoughtState: thoughtState,
            tokenizerSHA256: shaHex,
            transitions: transitions,
            tokenIDs: tokenIDs,
            tokenToColumn: tokenToColumn,
            ordinaryTokenMask: ordinaryMask,
            actionUnionIDs: actionUnionIDs,
            reasoningStates: reasoningStates,
            actionStates: actionStates,
            completeStates: completeStates,
            markerIDs: markers
        )
    }

    // MARK: - Endian Binary Helpers

    private static func appendUInt32(_ data: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt32(_ data: inout Data, _ v: Int32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt16(_ data: inout Data, _ v: Int16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt32(_ data: Data, _ offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= data.count else { throw ActionDFAError.corruptBinary("Unexpected EOF") }
        let val = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            $0.load(as: UInt32.self).littleEndian
        }
        offset += 4
        return val
    }

    private static func readInt32(_ data: Data, _ offset: inout Int) throws -> Int32 {
        guard offset + 4 <= data.count else { throw ActionDFAError.corruptBinary("Unexpected EOF") }
        let val = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            $0.load(as: Int32.self).littleEndian
        }
        offset += 4
        return val
    }

    private static func readInt16(_ data: Data, _ offset: inout Int) throws -> Int16 {
        guard offset + 2 <= data.count else { throw ActionDFAError.corruptBinary("Unexpected EOF") }
        let val = data.subdata(in: offset..<(offset + 2)).withUnsafeBytes {
            $0.load(as: Int16.self).littleEndian
        }
        offset += 2
        return val
    }
}

public enum ActionDFAError: Error, LocalizedError, Sendable {
    case invalidKey(String)
    case invalidMarker(String)
    case corruptBinary(String)

    public var errorDescription: String? {
        switch self {
        case .invalidKey(let k): return "Invalid ActionDFA key: \(k)"
        case .invalidMarker(let m): return "Invalid or non-special ActionDFA marker: \(m)"
        case .corruptBinary(let msg): return "Corrupt action_dfa.bin: \(msg)"
        }
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(chars.count / 2)
        for idx in stride(from: 0, to: chars.count, by: 2) {
            let pair = String(chars[idx..<(idx + 2)])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            bytes.append(byte)
        }
        self = bytes
    }
}
