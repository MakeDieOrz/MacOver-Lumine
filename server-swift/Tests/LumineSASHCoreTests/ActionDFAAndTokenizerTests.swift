// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import Testing
@testable import LumineSASHCore

@Suite("ActionDFA and ByteLevel BPE Tests")
struct ActionDFAAndTokenizerTests {
    @Test("ByteLevel BPE roundtrip, ActionDFA transitions, and MLDFA001 binary roundtrip")
    func actionDFAGrammarAndBinaryRoundtrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ml-dfa-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let verified = try TinyTestModelBuilder.generate(at: tmpDir)
        let bpe = try QwenByteLevelBPE.load(from: verified.tokenizerURL)
        let originalDFA = try CompiledActionDFA.load(from: verified.actionDFAURL)

        let recompiled = try CompiledActionDFA.compile(from: bpe, vocabSize: originalDFA.vocabSize)
        #expect(recompiled.serialize() == originalDFA.serialize())

        // Walk valid instant turn: <|action_start|>24 -6 0<|action_sep|>W Shift<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|><|im_end|>
        let sampleAction = "<|action_start|>24 -6 0<|action_sep|>W Shift<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|><|im_end|>"
        let ids = bpe.encode(sampleAction, allowSpecialTokens: true)
        #expect(bpe.decode(ids, skipSpecialTokens: false) == sampleAction)

        var state = originalDFA.initialState
        for tid in ids {
            let next = originalDFA.nextState(from: state, tokenID: tid)
            #expect(next != CompiledActionDFA.invalidState)
            state = next
        }
        #expect(originalDFA.isCompleteState(state))

        // Verify action_only forbids thoughtStart from initialState
        let thoughtID = try #require(bpe.tokenID(forSpecial: SpecialTokens.thoughtStart))
        let maskActionOnly = originalDFA.validFullVocabMask(forState: originalDFA.initialState, actionOnly: true)
        let maskUnrestricted = originalDFA.validFullVocabMask(forState: originalDFA.initialState, actionOnly: false)
        #expect(!maskActionOnly[Int(thoughtID)])
        #expect(maskUnrestricted[Int(thoughtID)])
    }
}
