// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation

/// Health defaults embedded inside `instant_turns.json` / `reasoning_turns.json` fixtures.
public struct FixtureHealthDefaults: Codable, Sendable, Equatable {
    public let status: String
    public let reasoning: Bool
    public let force_thinking_steps: Int
    public let action_window_frames: Int
    public let max_len: Int
    public let reasoning_history_rounds: Int

    public init(
        status: String = "ok",
        reasoning: Bool,
        force_thinking_steps: Int,
        action_window_frames: Int,
        max_len: Int = 32768,
        reasoning_history_rounds: Int
    ) {
        self.status = status
        self.reasoning = reasoning
        self.force_thinking_steps = force_thinking_steps
        self.action_window_frames = action_window_frames
        self.max_len = max_len
        self.reasoning_history_rounds = reasoning_history_rounds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "ok"
        self.reasoning = try c.decode(Bool.self, forKey: .reasoning)
        self.force_thinking_steps = try c.decodeIfPresent(Int.self, forKey: .force_thinking_steps) ?? (self.reasoning ? 120 : -1)
        self.action_window_frames = try c.decodeIfPresent(Int.self, forKey: .action_window_frames) ?? (self.reasoning ? 120 : 135)
        self.max_len = try c.decodeIfPresent(Int.self, forKey: .max_len) ?? 32768
        self.reasoning_history_rounds = try c.decodeIfPresent(Int.self, forKey: .reasoning_history_rounds) ?? (self.reasoning ? 15 : 0)
    }
}

/// Expected 6-slice 30Hz action breakdown for fixture validation.
public struct FixtureExpectedSlices: Codable, Sendable, Equatable {
    public let dx: Int
    public let dy: Int
    public let wheel: Int
    public let keys: [[String]]

    public init(dx: Int, dy: Int, wheel: Int, keys: [[String]]) {
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.keys = keys
    }
}

/// Single deterministic replay turn inside a fixture deck.
public struct FixtureTurn: Codable, Sendable, Equatable {
    public let turn_index: Int
    public let label: String
    public let has_thought: Bool
    public let thought: String?
    public let action: String
    public let content: String
    public let action_only_content: String
    public let stop_token_id: Int
    public let finish_reason: String
    public let prompt_tokens: Int
    public let completion_tokens: Int
    public let expected_slices: FixtureExpectedSlices?

    public init(
        turn_index: Int,
        label: String,
        has_thought: Bool,
        thought: String?,
        action: String,
        content: String,
        action_only_content: String,
        stop_token_id: Int,
        finish_reason: String = "stop",
        prompt_tokens: Int,
        completion_tokens: Int,
        expected_slices: FixtureExpectedSlices? = nil
    ) {
        self.turn_index = turn_index
        self.label = label
        self.has_thought = has_thought
        self.thought = thought
        self.action = action
        self.content = content
        self.action_only_content = action_only_content
        self.stop_token_id = stop_token_id
        self.finish_reason = finish_reason
        self.prompt_tokens = prompt_tokens
        self.completion_tokens = completion_tokens
        self.expected_slices = expected_slices
    }
}

/// Shared schema of `contract/fixtures/instant_turns.json` and `reasoning_turns.json`.
public struct FixtureDeck: Codable, Sendable, Equatable {
    public static let standardStopIDs: [Int] = [248078, 248046]

    public let schemaVersion: String
    public let mode: String
    public let reasoning: Bool
    public let model: String
    public let stop_ids: [Int]
    public let obs_fps: Int
    public let action_fps: Int
    public let slices_per_turn: Int
    public let slice_duration_ms: Double
    public let health_defaults: FixtureHealthDefaults
    public let turns: [FixtureTurn]

    public init(
        schemaVersion: String = "1.0",
        mode: String,
        reasoning: Bool,
        model: String = "macover-lumine-mock",
        stop_ids: [Int] = FixtureDeck.standardStopIDs,
        obs_fps: Int = 5,
        action_fps: Int = 30,
        slices_per_turn: Int = 6,
        slice_duration_ms: Double = 33.333,
        health_defaults: FixtureHealthDefaults,
        turns: [FixtureTurn]
    ) {
        self.schemaVersion = schemaVersion
        self.mode = mode
        self.reasoning = reasoning
        self.model = model
        self.stop_ids = stop_ids
        self.obs_fps = obs_fps
        self.action_fps = action_fps
        self.slices_per_turn = slices_per_turn
        self.slice_duration_ms = slice_duration_ms
        self.health_defaults = health_defaults
        self.turns = turns
    }
}

/// Loads deterministic replay fixtures from `--fixtures-dir` or built-in fallbacks.
public enum FixtureLoader {
    public enum LoadError: Error, Sendable, CustomStringConvertible {
        case directoryNotFound(String)
        case fileNotFound(String)
        case decodeFailed(path: String, underlying: String)
        case emptyTurns(String)
        case invalidStopIDs(path: String, actual: [Int])

        public var description: String {
            switch self {
            case .directoryNotFound(let dir):
                return "Fixtures directory does not exist: \(dir)"
            case .fileNotFound(let path):
                return "Required fixture file not found: \(path)"
            case .decodeFailed(let path, let underlying):
                return "Failed to decode fixture '\(path)': \(underlying)"
            case .emptyTurns(let path):
                return "Fixture '\(path)' contains zero turns"
            case .invalidStopIDs(let path, let actual):
                return "Fixture '\(path)' has non-SASH stop_ids \(actual); expected \(FixtureDeck.standardStopIDs)"
            }
        }
    }

    public static func load(fixturesDir: String?, reasoning: Bool) throws -> FixtureDeck {
        guard let dir = fixturesDir else {
            return reasoning ? builtInReasoningDeck() : builtInInstantDeck()
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            throw LoadError.directoryNotFound(dir)
        }

        let filename = reasoning ? "reasoning_turns.json" : "instant_turns.json"
        let url = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw LoadError.fileNotFound(url.path)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw LoadError.decodeFailed(path: url.path, underlying: error.localizedDescription)
        }

        let deck: FixtureDeck
        do {
            deck = try JSONDecoder().decode(FixtureDeck.self, from: data)
        } catch {
            throw LoadError.decodeFailed(path: url.path, underlying: String(describing: error))
        }

        guard !deck.turns.isEmpty else {
            throw LoadError.emptyTurns(url.path)
        }
        guard deck.stop_ids == FixtureDeck.standardStopIDs else {
            throw LoadError.invalidStopIDs(path: url.path, actual: deck.stop_ids)
        }
        return deck
    }

    /// Built-in deterministic Instant mode deck (zero-thought, 6-slice 30Hz actions).
    public static func builtInInstantDeck() -> FixtureDeck {
        let a0 = "<|action_start|>0 0 0<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"
        let a1 = "<|action_start|>24 -6 0<|action_sep|>W Shift<|action_sep|>W Shift<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"
        let a2 = "<|action_start|>-18 0 0<|action_sep|>W Space<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"
        let a3 = "<|action_start|>0 0 0<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|>"

        return FixtureDeck(
            schemaVersion: "1.0",
            mode: "instant",
            reasoning: false,
            model: "macover-lumine-mock",
            stop_ids: FixtureDeck.standardStopIDs,
            obs_fps: 5,
            action_fps: 30,
            slices_per_turn: 6,
            slice_duration_ms: 33.333,
            health_defaults: FixtureHealthDefaults(
                status: "ok",
                reasoning: false,
                force_thinking_steps: -1,
                action_window_frames: 135,
                max_len: 32768,
                reasoning_history_rounds: 0
            ),
            turns: [
                FixtureTurn(
                    turn_index: 0,
                    label: "instant_walk_forward",
                    has_thought: false,
                    thought: nil,
                    action: a0,
                    content: a0,
                    action_only_content: a0,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 384,
                    completion_tokens: 18,
                    expected_slices: FixtureExpectedSlices(
                        dx: 0,
                        dy: 0,
                        wheel: 0,
                        keys: [["w"], ["w"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
                FixtureTurn(
                    turn_index: 1,
                    label: "instant_sprint_pan_right",
                    has_thought: false,
                    thought: nil,
                    action: a1,
                    content: a1,
                    action_only_content: a1,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 384,
                    completion_tokens: 22,
                    expected_slices: FixtureExpectedSlices(
                        dx: 24,
                        dy: -6,
                        wheel: 0,
                        keys: [["w", "shift"], ["w", "shift"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
                FixtureTurn(
                    turn_index: 2,
                    label: "instant_jump_pan_left",
                    has_thought: false,
                    thought: nil,
                    action: a2,
                    content: a2,
                    action_only_content: a2,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 384,
                    completion_tokens: 20,
                    expected_slices: FixtureExpectedSlices(
                        dx: -18,
                        dy: 0,
                        wheel: 0,
                        keys: [["w", "space"], ["w"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
                FixtureTurn(
                    turn_index: 3,
                    label: "instant_idle_noop",
                    has_thought: false,
                    thought: nil,
                    action: a3,
                    content: a3,
                    action_only_content: a3,
                    stop_token_id: 248046,
                    finish_reason: "stop",
                    prompt_tokens: 384,
                    completion_tokens: 14,
                    expected_slices: FixtureExpectedSlices(
                        dx: 0,
                        dy: 0,
                        wheel: 0,
                        keys: [[], [], [], [], [], []]
                    )
                ),
            ]
        )
    }

    /// Built-in deterministic Reasoning mode deck (thought + follow-up action-only turns).
    public static func builtInReasoningDeck() -> FixtureDeck {
        let t0Thought = "I see the waypoint marker ahead along the trail. I will move forward and pan slightly right to center the path."
        let a0 = "<|action_start|>18 -6 0<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"
        let c0 = "<|thought_start|>\(t0Thought)<|thought_end|>\(a0)"

        let a1 = "<|action_start|>6 0 0<|action_sep|>W Shift<|action_sep|>W Shift<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"

        let t2Thought = "An obstacle blocks the direct route; jump while continuing forward."
        let a2 = "<|action_start|>-12 0 0<|action_sep|>W Space<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_sep|>W<|action_end|>"
        let c2 = "<|thought_start|>\(t2Thought)<|thought_end|>\(a2)"

        return FixtureDeck(
            schemaVersion: "1.0",
            mode: "reasoning",
            reasoning: true,
            model: "macover-lumine-mock",
            stop_ids: FixtureDeck.standardStopIDs,
            obs_fps: 5,
            action_fps: 30,
            slices_per_turn: 6,
            slice_duration_ms: 33.333,
            health_defaults: FixtureHealthDefaults(
                status: "ok",
                reasoning: true,
                force_thinking_steps: 120,
                action_window_frames: 120,
                max_len: 32768,
                reasoning_history_rounds: 15
            ),
            turns: [
                FixtureTurn(
                    turn_index: 0,
                    label: "reasoning_plan_and_advance",
                    has_thought: true,
                    thought: t0Thought,
                    action: a0,
                    content: c0,
                    action_only_content: a0,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 412,
                    completion_tokens: 48,
                    expected_slices: FixtureExpectedSlices(
                        dx: 18,
                        dy: -6,
                        wheel: 0,
                        keys: [["w"], ["w"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
                FixtureTurn(
                    turn_index: 1,
                    label: "reasoning_followup_action_frame",
                    has_thought: false,
                    thought: nil,
                    action: a1,
                    content: a1,
                    action_only_content: a1,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 392,
                    completion_tokens: 22,
                    expected_slices: FixtureExpectedSlices(
                        dx: 6,
                        dy: 0,
                        wheel: 0,
                        keys: [["w", "shift"], ["w", "shift"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
                FixtureTurn(
                    turn_index: 2,
                    label: "reasoning_replan_jump",
                    has_thought: true,
                    thought: t2Thought,
                    action: a2,
                    content: c2,
                    action_only_content: a2,
                    stop_token_id: 248078,
                    finish_reason: "stop",
                    prompt_tokens: 416,
                    completion_tokens: 40,
                    expected_slices: FixtureExpectedSlices(
                        dx: -12,
                        dy: 0,
                        wheel: 0,
                        keys: [["w", "space"], ["w"], ["w"], ["w"], ["w"], ["w"]]
                    )
                ),
            ]
        )
    }
}
