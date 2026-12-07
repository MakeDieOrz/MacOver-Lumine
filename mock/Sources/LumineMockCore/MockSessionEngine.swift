// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation

/// Single reasoning round persisted in ReasoningHistory (user image stripped to `image_ref`).
public struct ReasoningRoundRecord: Sendable, Equatable {
    public let imageBytes: Int
    public let assistantContent: String

    public init(imageBytes: Int, assistantContent: String) {
        self.imageBytes = imageBytes
        self.assistantContent = assistantContent
    }
}

/// Thread-safe deterministic SASH session engine for instant & reasoning replay.
public final class MockSessionEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public let deck: FixtureDeck
        public let reasoning: Bool
        public let bearerToken: String?
        public let idleResetSecs: Int
        public let simulateDelayMs: Int
        public let actionWindowFrames: Int
        public let reasoningHistoryRounds: Int
        public let forceThinkingSteps: Int
        public let maxLen: Int
        public let requireAuthOnHealth: Bool
        public let resetRespectsBusySlot: Bool

        public init(
            deck: FixtureDeck,
            reasoning: Bool,
            bearerToken: String?,
            idleResetSecs: Int = CLIOptions.defaultIdleResetSecs,
            simulateDelayMs: Int = 0,
            actionWindowFrames: Int? = nil,
            reasoningHistoryRounds: Int? = nil,
            forceThinkingSteps: Int? = nil,
            maxLen: Int? = nil,
            requireAuthOnHealth: Bool = true,
            resetRespectsBusySlot: Bool = true
        ) {
            self.deck = deck
            self.reasoning = reasoning
            self.bearerToken = bearerToken
            self.idleResetSecs = idleResetSecs
            self.simulateDelayMs = simulateDelayMs
            self.actionWindowFrames = actionWindowFrames ?? deck.health_defaults.action_window_frames
            self.reasoningHistoryRounds = reasoning
                ? (reasoningHistoryRounds ?? deck.health_defaults.reasoning_history_rounds)
                : 0
            self.forceThinkingSteps = reasoning
                ? (forceThinkingSteps ?? deck.health_defaults.force_thinking_steps)
                : -1
            self.maxLen = maxLen ?? deck.health_defaults.max_len
            self.requireAuthOnHealth = requireAuthOnHealth
            self.resetRespectsBusySlot = resetRespectsBusySlot
        }
    }

    private struct SessionState {
        var systemPromptBytes: Data? = nil
        var episodeTurns: Int = 0
        var cachedTurns: Int = 0
        var totalTurns: Int = 0
        var reasoningHistory: [ReasoningRoundRecord] = []
        var actionFrames: Int = 0
        var stepsSinceThinking: Int = 0
        var pendingClose: Bool = false
        var pendingTail: Int? = nil
        var lastCompletedUptime: TimeInterval? = nil
    }

    public let config: Configuration
    private let logger: StderrLogger
    private let nowUptime: @Sendable () -> TimeInterval
    private let sleepMs: @Sendable (Int) -> Void

    private let slotLock = NSLock()
    private var slotBusy: Bool = false

    private let stateLock = NSLock()
    private var state = SessionState()

    public init(
        config: Configuration,
        logger: StderrLogger = StderrLogger(),
        nowUptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleepMs: @escaping @Sendable (Int) -> Void = { ms in
            if ms > 0 {
                Thread.sleep(forTimeInterval: Double(ms) / 1000.0)
            }
        }
    ) {
        self.config = config
        self.logger = logger
        self.nowUptime = nowUptime
        self.sleepMs = sleepMs
    }

    /// Main HTTP router entry point.
    public func handle(_ request: HTTPRequest) -> HTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/health"):
            if config.requireAuthOnHealth, let authFailure = verifyAuth(request) {
                return authFailure
            }
            return handleHealth()

        case ("POST", "/reset"):
            if let authFailure = verifyAuth(request) {
                return authFailure
            }
            return handleReset()

        case ("POST", "/v1/chat/completions"):
            if let authFailure = verifyAuth(request) {
                return authFailure
            }
            return handleChatCompletions(request)

        case (_, "/health"), (_, "/reset"), (_, "/v1/chat/completions"):
            return HTTPResponse.jsonError(
                statusCode: 405,
                message: "Method \(request.method) not allowed for \(request.path)",
                type: "method_not_allowed",
                code: "method_not_allowed"
            )

        default:
            return HTTPResponse.jsonError(
                statusCode: 404,
                message: "Endpoint not found: \(request.path)",
                type: "not_found_error",
                code: "not_found"
            )
        }
    }

    // MARK: - Auth

    private func verifyAuth(_ request: HTTPRequest) -> HTTPResponse? {
        guard let expectedToken = config.bearerToken else {
            return nil // Explicit --insecure-no-auth opt-out
        }
        guard let authHeader = request.header("authorization") else {
            return unauthorizedResponse()
        }
        let parts = authHeader.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else {
            return unauthorizedResponse()
        }
        let provided = String(parts[1])
        guard constantTimeEquals(provided, expectedToken) else {
            return unauthorizedResponse()
        }
        return nil
    }

    private func unauthorizedResponse() -> HTTPResponse {
        HTTPResponse.jsonError(
            statusCode: 401,
            message: "Unauthorized: missing or invalid Bearer token",
            type: "authentication_error",
            code: "unauthorized"
        )
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    // MARK: - Concurrency Slot

    private func tryAcquireSlot() -> Bool {
        slotLock.lock()
        defer { slotLock.unlock() }
        if slotBusy {
            return false
        }
        slotBusy = true
        return true
    }

    private func releaseSlot() {
        slotLock.lock()
        slotBusy = false
        slotLock.unlock()
    }

    private func isSlotBusy() -> Bool {
        slotLock.lock()
        defer { slotLock.unlock() }
        return slotBusy
    }

    // MARK: - GET /health

    private func handleHealth() -> HTTPResponse {
        let busy = isSlotBusy()
        stateLock.lock()
        let snap = state
        stateLock.unlock()

        let payload: [String: Any] = [
            "status": config.deck.health_defaults.status,
            "busy": busy,
            "engine": "macover-lumine-mock",
            "reasoning": config.reasoning,
            "force_thinking_steps": config.forceThinkingSteps,
            "action_window_frames": config.actionWindowFrames,
            "max_len": config.maxLen,
            "reasoning_history_rounds": config.reasoningHistoryRounds,
            "cached_turns": snap.cachedTurns,
            "episode_turns": snap.episodeTurns,
            "total_turns": snap.totalTurns,
            "reasoning_rounds": snap.reasoningHistory.count,
            "action_frames": snap.actionFrames,
            "idle_reset_secs": config.idleResetSecs,
            "stop_ids": config.deck.stop_ids,
            "action_only_supported": true,
            "protocolVersion": "1.0",
            "modelId": config.deck.model,
            "revision": "mock-v1",
            "quant": "none",
            "capabilities": [
                "action_only": true,
                "reasoning_context": true,
                "unix_socket": true,
                "tcp_loopback": true,
                "streaming": false,
                "deterministic_replay": true,
            ] as [String: Bool],
        ]

        let data = encodeJSONObject(payload)
        return HTTPResponse.json(statusCode: 200, body: data)
    }

    // MARK: - POST /reset

    private func handleReset() -> HTTPResponse {
        if config.resetRespectsBusySlot {
            guard tryAcquireSlot() else {
                let currentTurn = currentTotalTurns()
                logger.log(level: .warn, event: .busy, turn: currentTurn, latencyMs: 0, message: "Reset rejected: inference slot busy")
                return busy409Response()
            }
        }
        defer {
            if config.resetRespectsBusySlot {
                releaseSlot()
            }
        }

        let start = nowUptime()
        stateLock.lock()
        clearEpisodeStateLocked()
        let total = state.totalTurns
        stateLock.unlock()

        let latencyMs = (nowUptime() - start) * 1000.0
        logger.log(level: .info, event: .reset, turn: total, latencyMs: latencyMs, detail: "api")

        let payload: [String: Any] = [
            "status": "ok",
            "kv_seq": 0,
            "cached_turns": 0,
        ]
        return HTTPResponse.json(statusCode: 200, body: encodeJSONObject(payload))
    }

    // MARK: - POST /v1/chat/completions

    private func handleChatCompletions(_ request: HTTPRequest) -> HTTPResponse {
        guard tryAcquireSlot() else {
            let currentTurn = currentTotalTurns()
            logger.log(level: .warn, event: .busy, turn: currentTurn, latencyMs: 0, message: "Model inference slot is busy")
            return busy409Response()
        }
        defer { releaseSlot() }

        let start = nowUptime()

        // Validate SASH wire contract before mutating session state.
        let validated: ValidatedChatRequest
        do {
            validated = try SASHValidator.validate(bodyData: request.body)
        } catch let err as SASHValidationError {
            let latencyMs = (nowUptime() - start) * 1000.0
            logger.log(level: .warn, event: .error, turn: currentTotalTurns(), latencyMs: latencyMs, message: err.description, detail: err.code)
            return HTTPResponse.jsonError(
                statusCode: 400,
                message: err.description,
                type: "invalid_request_error",
                code: err.code
            )
        } catch {
            let latencyMs = (nowUptime() - start) * 1000.0
            logger.log(level: .error, event: .error, turn: currentTotalTurns(), latencyMs: latencyMs, message: error.localizedDescription)
            return HTTPResponse.jsonError(
                statusCode: 400,
                message: error.localizedDescription,
                type: "invalid_request_error",
                code: "invalid_request"
            )
        }

        // Check idle-reset-secs inactivity timeout and byte-level system_prompt_changed.
        var didIdleReset = false
        var didSystemPromptChange = false
        var preTurnTotal = 0
        var turnIndexInEpisode = 0
        var preTurnReasoningHistory: [ReasoningRoundRecord] = []
        var preTurnActionFrames = 0

        stateLock.lock()
        let now = nowUptime()
        let hasContext = state.systemPromptBytes != nil || state.episodeTurns > 0 || !state.reasoningHistory.isEmpty
        if config.idleResetSecs > 0, hasContext, let lastTs = state.lastCompletedUptime {
            if (now - lastTs) > Double(config.idleResetSecs) {
                clearEpisodeStateLocked()
                didIdleReset = true
            }
        }

        if let previousSystem = state.systemPromptBytes, previousSystem != validated.systemPromptBytes {
            clearEpisodeStateLocked()
            didSystemPromptChange = true
        }
        state.systemPromptBytes = validated.systemPromptBytes

        preTurnTotal = state.totalTurns
        turnIndexInEpisode = state.episodeTurns
        preTurnReasoningHistory = state.reasoningHistory
        preTurnActionFrames = state.actionFrames
        stateLock.unlock()

        if didIdleReset {
            logger.log(
                level: .info,
                event: .idleReset,
                turn: preTurnTotal,
                latencyMs: 0,
                message: "Session reset due to inactivity exceeding idle-reset-secs",
                detail: "idle_timeout"
            )
        }
        if didSystemPromptChange {
            logger.log(
                level: .warn,
                event: .systemPromptChanged,
                turn: preTurnTotal,
                latencyMs: 0,
                message: "System prompt bytes changed; session caches and history reset",
                detail: "system_prompt_changed"
            )
        }

        // Upstream sash/server.py parity (ML-ADR-0009): requesting action_only=true over
        // non-empty reasoning history without POST /reset returns 409 ActionOnlyViolation.
        if config.reasoning && validated.actionOnlyRequested && !preTurnReasoningHistory.isEmpty {
            let latencyMs = (nowUptime() - start) * 1000.0
            let msg = "ActionOnlyViolation: action_only=true requires POST /reset when reasoning history is non-empty"
            logger.log(
                level: .warn,
                event: .error,
                turn: preTurnTotal,
                latencyMs: latencyMs,
                message: msg,
                detail: "action_only_violation"
            )
            return HTTPResponse.jsonError(
                statusCode: 409,
                message: msg,
                type: "conflict_error",
                code: "action_only_violation"
            )
        }

        logger.log(level: .debug, event: .busy, turn: preTurnTotal + 1, latencyMs: nil)

        // Optional deterministic delay while holding the single concurrency slot (for 409 tests).
        if config.simulateDelayMs > 0 {
            sleepMs(config.simulateDelayMs)
        }

        // Select deterministic fixture turn.
        let deck = config.deck
        let fixtureTurn = deck.turns[turnIndexInEpisode % deck.turns.count]
        let effectiveActionOnly = validated.actionOnlyRequested || !config.reasoning
        let replyContent = validated.actionOnlyRequested ? fixtureTurn.action_only_content : fixtureTurn.content
        let turnProducedThought = config.reasoning && !effectiveActionOnly && (
            fixtureTurn.has_thought || Self.containsNonEmptyThought(replyContent)
        )

        // Snapshot reasoning_context BEFORE appending current turn (matching upstream sash/server.py).
        let reasoningContextPayload: [String: Any]?
        if config.reasoning && validated.includeReasoningContext {
            var historyArray: [[[String: Any]]] = []
            historyArray.reserveCapacity(preTurnReasoningHistory.count)
            for (idx, round) in preTurnReasoningHistory.enumerated() {
                let userEntry: [String: Any] = [
                    "role": "user",
                    "content": [
                        [
                            "type": "image_ref",
                            "turn": idx,
                            "bytes": round.imageBytes,
                        ] as [String: Any],
                    ],
                ]
                let assistantEntry: [String: Any] = [
                    "role": "assistant",
                    "content": round.assistantContent,
                ]
                historyArray.append([userEntry, assistantEntry])
            }
            reasoningContextPayload = [
                "history": historyArray,
                "reasoning_history_rounds": config.reasoningHistoryRounds,
                "action_frames_before_current": preTurnActionFrames,
                "action_window_frames": config.actionWindowFrames,
            ]
        } else {
            reasoningContextPayload = nil
        }

        // Commit turn to session state.
        let completedTotalTurns: Int
        stateLock.lock()
        state.episodeTurns += 1
        state.totalTurns += 1
        state.cachedTurns = min(state.episodeTurns, config.actionWindowFrames)
        state.pendingClose = true
        state.pendingTail = nil
        state.lastCompletedUptime = nowUptime()
        completedTotalTurns = state.totalTurns

        if config.reasoning {
            if turnProducedThought {
                if config.reasoningHistoryRounds > 0 {
                    state.reasoningHistory.append(
                        ReasoningRoundRecord(
                            imageBytes: validated.userImageByteCount,
                            assistantContent: replyContent
                        )
                    )
                    if state.reasoningHistory.count > config.reasoningHistoryRounds {
                        state.reasoningHistory.removeFirst(state.reasoningHistory.count - config.reasoningHistoryRounds)
                    }
                }
                state.actionFrames = 0
                state.stepsSinceThinking = 0
            } else {
                let maxActionFrames = max(0, config.actionWindowFrames - 1)
                state.actionFrames = min(state.actionFrames + 1, maxActionFrames)
                state.stepsSinceThinking += 1
            }
        }
        stateLock.unlock()

        let latencyMs = (nowUptime() - start) * 1000.0
        let roundedLatency = (latencyMs * 1000.0).rounded() / 1000.0

        var responsePayload: [String: Any] = [
            "id": String(format: "chatcmpl-mock-%06d", completedTotalTurns),
            "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970),
            "model": validated.model ?? deck.model,
            "choices": [
                [
                    "index": 0,
                    "message": [
                        "role": "assistant",
                        "content": replyContent,
                    ],
                    "finish_reason": fixtureTurn.finish_reason,
                ] as [String: Any],
            ],
            "usage": [
                "prompt_tokens": fixtureTurn.prompt_tokens,
                "completion_tokens": fixtureTurn.completion_tokens,
                "total_tokens": fixtureTurn.prompt_tokens + fixtureTurn.completion_tokens,
            ],
            "stop_ids": deck.stop_ids,
            "stop_token_id": fixtureTurn.stop_token_id,
            "_latency_ms": roundedLatency,
        ]

        if validated.actionOnlyRequested {
            responsePayload["decoder_policy"] = [
                "protocol_version": "action_only_v1",
                "action_only_requested": true,
                "action_only_effective": true,
                "opening_marker": "<|action_start|>",
                "reasoning_tokens_generated": 0,
            ] as [String: Any]
        }

        if let reasoningContextPayload {
            responsePayload["reasoning_context"] = reasoningContextPayload
        }

        logger.log(
            level: .info,
            event: .turnCompleted,
            turn: completedTotalTurns,
            latencyMs: roundedLatency,
            detail: fixtureTurn.label
        )

        return HTTPResponse.json(statusCode: 200, body: encodeJSONObject(responsePayload))
    }

    // MARK: - Helpers

    private func clearEpisodeStateLocked() {
        state.systemPromptBytes = nil
        state.episodeTurns = 0
        state.cachedTurns = 0
        state.reasoningHistory = []
        state.actionFrames = 0
        state.stepsSinceThinking = 0
        state.pendingClose = false
        state.pendingTail = nil
    }

    private func currentTotalTurns() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state.totalTurns
    }

    private func busy409Response() -> HTTPResponse {
        HTTPResponse.jsonError(
            statusCode: 409,
            message: "Model inference slot is busy",
            type: "conflict_error",
            code: "slot_busy"
        )
    }

    private func encodeJSONObject(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
    }

    private static func containsNonEmptyThought(_ content: String) -> Bool {
        guard let startRange = content.range(of: "<|thought_start|>"),
              let endRange = content.range(of: "<|thought_end|>", range: startRange.upperBound..<content.endIndex)
        else {
            return false
        }
        let inner = content[startRange.upperBound..<endRange.lowerBound]
        return !inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
