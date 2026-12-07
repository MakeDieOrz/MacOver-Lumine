// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation

/// Standard process exit codes defined by ML-ADR-0003.
public enum MockExitCode: Int32, Sendable, Equatable, CaseIterable {
    /// Normal exit, including stdin EOF, parent process exit, or clean signal shutdown.
    case normal = 0
    /// Invalid CLI arguments, missing/malformed stdin token, or contract version mismatch.
    case badArguments = 2
    /// Model directory or weight shard hash verification failed.
    case modelVerificationFailed = 3
    /// mlx.metallib SHA-256 self-check failed.
    case metallibCheckFailed = 4
    /// Unified memory precheck failed or OOM.
    case memoryPrecheckFailed = 5
    /// Unrecoverable Metal or inference engine error.
    case engineError = 6

    public var summary: String {
        switch self {
        case .normal:
            return "Normal exit"
        case .badArguments:
            return "Bad arguments or contract version mismatch"
        case .modelVerificationFailed:
            return "Model directory or weight shard verification failed"
        case .metallibCheckFailed:
            return "mlx.metallib SHA-256 self-check failed"
        case .memoryPrecheckFailed:
            return "Memory precheck failed or out of memory"
        case .engineError:
            return "Unrecoverable Metal or inference engine error"
        }
    }
}

/// Transport mode for the HTTP/1.1 listener.
public enum TransportMode: Sendable, Equatable {
    case tcp(host: String, port: UInt16)
    case unixSocket(path: String)
}

/// Parsed and validated CLI configuration for `macover-lumine-mock-server`.
public struct CLIOptions: Sendable, Equatable {
    public static let defaultIdleResetSecs: Int = 3600
    public static let maxUnixSocketPathBytes: Int = 103 // macOS sockaddr_un.sun_path is 104 bytes incl. NUL

    public let transport: TransportMode
    public let fixturesDir: String?
    public let reasoning: Bool
    public let idleResetSecs: Int
    public let parentPid: Int32?
    public let simulateDelayMs: Int
    public let simulateExit: MockExitCode?
    public let insecureNoAuth: Bool
    public let actionWindowFrames: Int?
    public let reasoningHistoryRounds: Int?
    public let forceThinkingSteps: Int?
    public let maxLen: Int?

    public init(
        transport: TransportMode = .tcp(host: "127.0.0.1", port: 0),
        fixturesDir: String? = nil,
        reasoning: Bool = false,
        idleResetSecs: Int = CLIOptions.defaultIdleResetSecs,
        parentPid: Int32? = nil,
        simulateDelayMs: Int = 0,
        simulateExit: MockExitCode? = nil,
        insecureNoAuth: Bool = false,
        actionWindowFrames: Int? = nil,
        reasoningHistoryRounds: Int? = nil,
        forceThinkingSteps: Int? = nil,
        maxLen: Int? = nil
    ) {
        self.transport = transport
        self.fixturesDir = fixturesDir
        self.reasoning = reasoning
        self.idleResetSecs = idleResetSecs
        self.parentPid = parentPid
        self.simulateDelayMs = simulateDelayMs
        self.simulateExit = simulateExit
        self.insecureNoAuth = insecureNoAuth
        self.actionWindowFrames = actionWindowFrames
        self.reasoningHistoryRounds = reasoningHistoryRounds
        self.forceThinkingSteps = forceThinkingSteps
        self.maxLen = maxLen
    }

    public enum ParseError: Error, Sendable, Equatable, CustomStringConvertible {
        case unknownFlag(String)
        case missingValue(String)
        case invalidValue(flag: String, value: String, reason: String)
        case mutuallyExclusive(String, String)
        case unexpectedPositional(String)

        public var description: String {
            switch self {
            case .unknownFlag(let flag):
                return "Unknown CLI flag: \(flag)"
            case .missingValue(let flag):
                return "Missing value for CLI flag: \(flag)"
            case .invalidValue(let flag, let value, let reason):
                return "Invalid value '\(value)' for \(flag): \(reason)"
            case .mutuallyExclusive(let a, let b):
                return "Flags \(a) and \(b) are mutually exclusive"
            case .unexpectedPositional(let arg):
                return "Unexpected positional argument: \(arg)"
            }
        }
    }

    /// Parse command-line arguments (excluding argv[0]).
    public static func parse(_ arguments: [String]) throws -> CLIOptions {
        var portValue: UInt16?
        var unixSocketPath: String?
        var fixturesDir: String?
        var reasoning = false
        var idleResetSecs = defaultIdleResetSecs
        var parentPid: Int32?
        var simulateDelayMs = 0
        var simulateExit: MockExitCode?
        var insecureNoAuth = false
        var actionWindowFrames: Int?
        var reasoningHistoryRounds: Int?
        var forceThinkingSteps: Int?
        var maxLen: Int?

        var index = 0
        while index < arguments.count {
            let rawArg = arguments[index]
            let flag: String
            let inlineValue: String?

            if rawArg.hasPrefix("--"), let eqIdx = rawArg.firstIndex(of: "=") {
                flag = String(rawArg[..<eqIdx])
                inlineValue = String(rawArg[rawArg.index(after: eqIdx)...])
            } else {
                flag = rawArg
                inlineValue = nil
            }

            func consumeValue(for flagName: String) throws -> String {
                if let inlineValue {
                    return inlineValue
                }
                index += 1
                guard index < arguments.count else {
                    throw ParseError.missingValue(flagName)
                }
                return arguments[index]
            }

            switch flag {
            case "--port":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 0, parsed <= 65535 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be an integer in 0...65535")
                }
                portValue = UInt16(parsed)

            case "--unix-socket":
                let val = try consumeValue(for: flag)
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "path must not be empty")
                }
                guard trimmed.utf8.count <= maxUnixSocketPathBytes else {
                    throw ParseError.invalidValue(
                        flag: flag,
                        value: val,
                        reason: "path exceeds macOS sun_path limit of \(maxUnixSocketPathBytes) bytes"
                    )
                }
                unixSocketPath = trimmed

            case "--fixtures-dir":
                let val = try consumeValue(for: flag)
                guard !val.isEmpty else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "path must not be empty")
                }
                fixturesDir = val

            case "--reasoning":
                let val = try consumeValue(for: flag)
                guard let parsed = parseBool(val) else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be 'true' or 'false'")
                }
                reasoning = parsed

            case "--no-reasoning":
                if let inlineValue {
                    throw ParseError.invalidValue(flag: flag, value: inlineValue, reason: "flag does not accept a value")
                }
                reasoning = false

            case "--idle-reset-secs":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 0 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be a non-negative integer")
                }
                idleResetSecs = parsed

            case "--parent-pid":
                let val = try consumeValue(for: flag)
                guard let parsed = Int32(val), parsed > 0 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be a positive PID")
                }
                parentPid = parsed

            case "--simulate-delay-ms":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 0 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be a non-negative integer")
                }
                simulateDelayMs = parsed

            case "--simulate-exit":
                let val = try consumeValue(for: flag)
                guard let rawInt = Int32(val), let exitCode = MockExitCode(rawValue: rawInt) else {
                    throw ParseError.invalidValue(
                        flag: flag,
                        value: val,
                        reason: "must be a standard ML-ADR-0003 exit code (0, 2, 3, 4, 5, or 6)"
                    )
                }
                simulateExit = exitCode

            case "--insecure-no-auth":
                if let inlineValue {
                    throw ParseError.invalidValue(flag: flag, value: inlineValue, reason: "flag does not accept a value")
                }
                insecureNoAuth = true

            case "--action-window-frames":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 1 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be an integer >= 1")
                }
                actionWindowFrames = parsed

            case "--reasoning-history-rounds":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 0 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be a non-negative integer")
                }
                reasoningHistoryRounds = parsed

            case "--force-thinking-steps":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val) else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be an integer")
                }
                forceThinkingSteps = parsed

            case "--max-len":
                let val = try consumeValue(for: flag)
                guard let parsed = Int(val), parsed >= 1 else {
                    throw ParseError.invalidValue(flag: flag, value: val, reason: "must be an integer >= 1")
                }
                maxLen = parsed

            default:
                if rawArg.hasPrefix("-") {
                    throw ParseError.unknownFlag(rawArg)
                } else {
                    throw ParseError.unexpectedPositional(rawArg)
                }
            }

            index += 1
        }

        if portValue != nil && unixSocketPath != nil {
            throw ParseError.mutuallyExclusive("--port", "--unix-socket")
        }

        let transport: TransportMode
        if let unixSocketPath {
            transport = .unixSocket(path: unixSocketPath)
        } else {
            transport = .tcp(host: "127.0.0.1", port: portValue ?? 0)
        }

        return CLIOptions(
            transport: transport,
            fixturesDir: fixturesDir,
            reasoning: reasoning,
            idleResetSecs: idleResetSecs,
            parentPid: parentPid,
            simulateDelayMs: simulateDelayMs,
            simulateExit: simulateExit,
            insecureNoAuth: insecureNoAuth,
            actionWindowFrames: actionWindowFrames,
            reasoningHistoryRounds: reasoningHistoryRounds,
            forceThinkingSteps: forceThinkingSteps,
            maxLen: maxLen
        )
    }

    private static func parseBool(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "1", "yes":
            return true
        case "false", "0", "no":
            return false
        default:
            return nil
        }
    }
}
