// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import LumineMockCore
import Testing

private final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [[String: Any]] = []

    func append(_ data: Data) {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lock.lock()
            entries.append(obj)
            lock.unlock()
        }
    }

    func events() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.compactMap { $0["event"] as? String }
    }
}

@Suite("Session Engine and SASH Validation")
struct SessionAndSASHTests {
    private func makeEngine(
        reasoning: Bool = false,
        bearerToken: String? = "test-token",
        idleResetSecs: Int = 3600,
        simulateDelayMs: Int = 0,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        logCapture: LogCapture = LogCapture()
    ) -> MockSessionEngine {
        let logger = StderrLogger { data in logCapture.append(data) }
        let deck = reasoning ? FixtureLoader.builtInReasoningDeck() : FixtureLoader.builtInInstantDeck()
        let config = MockSessionEngine.Configuration(
            deck: deck,
            reasoning: reasoning,
            bearerToken: bearerToken,
            idleResetSecs: idleResetSecs,
            simulateDelayMs: simulateDelayMs
        )
        return MockSessionEngine(config: config, logger: logger, nowUptime: clock)
    }

    @Test("Bearer authentication enforced on /health, /reset, and /v1/chat/completions")
    func bearerAuthRequiredOnAllEndpoints() {
        let engine = makeEngine(bearerToken: "secret-abc")

        let noAuthHealth = engine.handle(HTTPRequest(method: "GET", rawTarget: "/health", path: "/health"))
        #expect(noAuthHealth.statusCode == 401)

        let wrongAuthReset = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/reset",
            path: "/reset",
            headers: ["authorization": "Bearer wrong-token"]
        ))
        #expect(wrongAuthReset.statusCode == 401)

        let wrongSchemeChat = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            headers: ["authorization": "Basic c2VjcmV0"],
            body: TestFixtures.validChatBody()
        ))
        #expect(wrongSchemeChat.statusCode == 401)

        let validHealth = engine.handle(HTTPRequest(
            method: "GET",
            rawTarget: "/health",
            path: "/health",
            headers: ["authorization": "Bearer secret-abc"]
        ))
        #expect(validHealth.statusCode == 200)
    }

    @Test("Invalid SASH requests are rejected with HTTP 400")
    func sashInvalidRequestsRejectedWith400() throws {
        let engine = makeEngine(bearerToken: nil)

        let invalidPayloads: [(String, [String: Any])] = [
            ("zero_messages", ["messages": []]),
            ("one_message", ["messages": [["role": "user", "content": [["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]]]]]]),
            ("three_messages", [
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": [["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]]]],
                    ["role": "assistant", "content": "<|action_start|>0 0 0<|action_sep|><|action_end|>"],
                ],
            ]),
            ("user_plain_string_text", [
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": "move forward"],
                ],
            ]),
            ("user_text_part_with_image", [
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": [
                        ["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]],
                        ["type": "text", "text": "camera locked"],
                    ]],
                ],
            ]),
            ("user_missing_image", [
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": []],
                ],
            ]),
            ("user_two_images", [
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": [
                        ["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]],
                        ["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]],
                    ]],
                ],
            ]),
            ("wrong_roles", [
                "messages": [
                    ["role": "user", "content": "sys"],
                    ["role": "system", "content": [["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]]]],
                ],
            ]),
            ("bool_max_tokens", [
                "max_tokens": true,
                "messages": [
                    ["role": "system", "content": "sys"],
                    ["role": "user", "content": [["type": "image_url", "image_url": ["url": TestFixtures.samplePNGDataURL]]]],
                ],
            ]),
        ]

        for (label, payload) in invalidPayloads {
            let body = try JSONSerialization.data(withJSONObject: payload)
            let resp = engine.handle(HTTPRequest(method: "POST", rawTarget: "/v1/chat/completions", path: "/v1/chat/completions", body: body))
            #expect(resp.statusCode == 400, "Expected 400 for invalid SASH case: \(label)")
        }
    }

    @Test("Byte-level system_prompt_changed resets session, replays turn 0, and logs stderr event")
    func systemPromptChangedByteLevelTriggersResetAndLog() throws {
        let logs = LogCapture()
        let engine = makeEngine(reasoning: true, bearerToken: nil, logCapture: logs)

        let promptA = "Canonical prompt.\n<instruction>Explore</instruction>"
        let promptB = "Canonical prompt.\n<instruction>Explore</instruction> " // 1 trailing space byte change

        // Turn 0 with prompt A (has thought)
        let r0 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(systemPrompt: promptA, includeReasoningContext: true)
        ))
        #expect(r0.statusCode == 200)
        let j0 = try #require(JSONSerialization.jsonObject(with: r0.body) as? [String: Any])
        let content0 = try #require(((j0["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String)
        #expect(content0.contains("<|thought_start|>"))

        // Turn 1 with same prompt A -> reasoning_context.history now has 1 round
        let r1 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(systemPrompt: promptA, includeReasoningContext: true)
        ))
        #expect(r1.statusCode == 200)
        let j1 = try #require(JSONSerialization.jsonObject(with: r1.body) as? [String: Any])
        let ctx1 = try #require(j1["reasoning_context"] as? [String: Any])
        let hist1 = try #require(ctx1["history"] as? [Any])
        #expect(hist1.count == 1)

        // Turn 2 with prompt B (1 byte changed) -> triggers system_prompt_changed reset, replays from turn 0, history is []!
        let r2 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(systemPrompt: promptB, includeReasoningContext: true)
        ))
        #expect(r2.statusCode == 200)
        let j2 = try #require(JSONSerialization.jsonObject(with: r2.body) as? [String: Any])
        let content2 = try #require(((j2["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String)
        #expect(content2 == content0)

        let ctx2 = try #require(j2["reasoning_context"] as? [String: Any])
        let hist2 = try #require(ctx2["history"] as? [Any])
        #expect(hist2.isEmpty)

        // Verify /health shows episode_turns=1, cached_turns=1, total_turns=3
        let hResp = engine.handle(HTTPRequest(method: "GET", rawTarget: "/health", path: "/health"))
        let hJson = try #require(JSONSerialization.jsonObject(with: hResp.body) as? [String: Any])
        #expect(hJson["episode_turns"] as? Int == 1)
        #expect(hJson["cached_turns"] as? Int == 1)
        #expect(hJson["total_turns"] as? Int == 3)
        #expect(logs.events().contains("system_prompt_changed"))
    }

    @Test("Reasoning mode tracks reasoning_context.history with image_ref and honors action_only")
    func reasoningContextHistoryImageRefAndActionOnly() throws {
        let engine = makeEngine(reasoning: true, bearerToken: nil)

        // Turn 0: thought turn; snapshot before append has empty history
        let r0 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(includeReasoningContext: true)
        ))
        #expect(r0.statusCode == 200)
        let j0 = try #require(JSONSerialization.jsonObject(with: r0.body) as? [String: Any])
        let ctx0 = try #require(j0["reasoning_context"] as? [String: Any])
        #expect((ctx0["history"] as? [Any])?.count == 0)
        #expect(ctx0["action_frames_before_current"] as? Int == 0)
        #expect(ctx0["reasoning_history_rounds"] as? Int == 15)
        #expect(j0["stop_ids"] as? [Int] == [248078, 248046])

        // Turn 1: follow-up action turn; snapshot before append has turn 0 with image_ref
        let r1 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(includeReasoningContext: true)
        ))
        let j1 = try #require(JSONSerialization.jsonObject(with: r1.body) as? [String: Any])
        let ctx1 = try #require(j1["reasoning_context"] as? [String: Any])
        let hist1 = try #require(ctx1["history"] as? [[[String: Any]]])
        #expect(hist1.count == 1)
        let userTurn0 = hist1[0][0]
        #expect(userTurn0["role"] as? String == "user")
        let parts = try #require(userTurn0["content"] as? [[String: Any]])
        #expect(parts.count == 1)
        #expect(parts[0]["type"] as? String == "image_ref")
        #expect(parts[0]["turn"] as? Int == 0)
        #expect(parts[0]["bytes"] as? Int == 70) // 1x1 PNG decoded size (96 b64 chars, == pad)

        // Turn 2 with action_only: true while reasoning history is non-empty -> 409 ActionOnlyViolation
        let r2Conflict = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(actionOnly: true, includeReasoningContext: true)
        ))
        #expect(r2Conflict.statusCode == 409)
        let conflictJson = try #require(JSONSerialization.jsonObject(with: r2Conflict.body) as? [String: Any])
        #expect((conflictJson["detail"] as? String)?.contains("ActionOnlyViolation") == true)
        let conflictErr = try #require(conflictJson["error"] as? [String: Any])
        #expect(conflictErr["code"] as? String == "action_only_violation")

        // Reset session, then send action_only: true -> strips thought, emits decoder_policy
        let resetResp = engine.handle(HTTPRequest(method: "POST", rawTarget: "/reset", path: "/reset"))
        #expect(resetResp.statusCode == 200)

        let r2 = engine.handle(HTTPRequest(
            method: "POST",
            rawTarget: "/v1/chat/completions",
            path: "/v1/chat/completions",
            body: TestFixtures.validChatBody(actionOnly: true, includeReasoningContext: true)
        ))
        #expect(r2.statusCode == 200)
        let j2 = try #require(JSONSerialization.jsonObject(with: r2.body) as? [String: Any])
        let content2 = try #require(((j2["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String)
        #expect(!content2.contains("<|thought_start|>"))
        #expect(content2.hasPrefix("<|action_start|>"))
        #expect(content2.hasSuffix("<|action_end|>"))

        let policy = try #require(j2["decoder_policy"] as? [String: Any])
        #expect(policy["protocol_version"] as? String == "action_only_v1")
        #expect(policy["action_only_requested"] as? Bool == true)
        #expect(policy["action_only_effective"] as? Bool == true)
        #expect(policy["opening_marker"] as? String == "<|action_start|>")
        #expect(policy["reasoning_tokens_generated"] as? Int == 0)

        let ctx2 = try #require(j2["reasoning_context"] as? [String: Any])
        #expect(ctx2["action_frames_before_current"] as? Int == 0)
    }

    @Test("Inactivity beyond --idle-reset-secs resets session and logs idle_reset")
    func idleResetSecsTriggersResetAfterInactivity() throws {
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            var now: TimeInterval = 1000.0
            func read() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return now }
            func advance(by secs: TimeInterval) { lock.lock(); now += secs; lock.unlock() }
        }
        let clock = FakeClock()
        let logs = LogCapture()
        let engine = makeEngine(reasoning: false, bearerToken: nil, idleResetSecs: 10, clock: { clock.read() }, logCapture: logs)

        let r0 = engine.handle(HTTPRequest(method: "POST", rawTarget: "/v1/chat/completions", path: "/v1/chat/completions", body: TestFixtures.validChatBody()))
        #expect(r0.statusCode == 200)

        clock.advance(by: 11.0)
        let r1 = engine.handle(HTTPRequest(method: "POST", rawTarget: "/v1/chat/completions", path: "/v1/chat/completions", body: TestFixtures.validChatBody()))
        #expect(r1.statusCode == 200)
        #expect(logs.events().contains("idle_reset"))

        let hResp = engine.handle(HTTPRequest(method: "GET", rawTarget: "/health", path: "/health"))
        let hJson = try #require(JSONSerialization.jsonObject(with: hResp.body) as? [String: Any])
        #expect(hJson["episode_turns"] as? Int == 1)
        #expect(hJson["total_turns"] as? Int == 2)
    }

    @Test("External --fixtures-dir loads instant_turns.json and rejects missing files")
    func externalFixturesDirectoryLoading() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ml-fix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let customDeck = FixtureLoader.builtInInstantDeck()
        let encoded = try JSONEncoder().encode(customDeck)
        try encoded.write(to: dir.appendingPathComponent("instant_turns.json"))

        let loaded = try FixtureLoader.load(fixturesDir: dir.path, reasoning: false)
        #expect(loaded == customDeck)
        #expect(throws: FixtureLoader.LoadError.self) {
            _ = try FixtureLoader.load(fixturesDir: dir.path, reasoning: true)
        }
    }
}
