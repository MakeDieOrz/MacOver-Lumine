// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Top-level process runner implementing the full ML-ADR-0003 subprocess lifecycle:
/// CLI validation -> simulate-exit -> stdin Bearer token -> fixture loading ->
/// kqueue + stdin EOF monitoring -> socket bind -> stdout single-line handshake -> serve -> clean exit.
public enum MockServerRunner {
    public static func run(arguments: [String]) -> Int32 {
        let logger = StderrLogger()

        // 1. Parse CLI arguments (unknown/invalid -> exit 2 + JSONL stderr error, nothing on stdout).
        let options: CLIOptions
        do {
            options = try CLIOptions.parse(arguments)
        } catch {
            logger.log(
                level: .error,
                event: .error,
                message: String(describing: error),
                detail: "invalid_cli_arguments",
                exitCode: MockExitCode.badArguments.rawValue
            )
            return MockExitCode.badArguments.rawValue
        }

        logger.log(
            level: .info,
            event: .starting,
            turn: 0,
            detail: options.reasoning ? "reasoning" : "instant"
        )

        // 2. Simulated failure exit codes (0, 2, 3, 4, 5, 6) for host & conformance testing.
        if let simulated = options.simulateExit {
            if simulated == .normal {
                logger.log(
                    level: .info,
                    event: .shutdown,
                    turn: 0,
                    message: "Simulated normal exit",
                    detail: "simulate_exit",
                    exitCode: simulated.rawValue
                )
            } else {
                logger.log(
                    level: .error,
                    event: .error,
                    turn: 0,
                    message: "Simulated exit code \(simulated.rawValue): \(simulated.summary)",
                    detail: "simulate_exit",
                    exitCode: simulated.rawValue
                )
            }
            return simulated.rawValue
        }

        // 3. Read Bearer token from stdin line 1 ONLY (never argv/env, never log token).
        let bearerToken: String?
        if options.insecureNoAuth {
            bearerToken = nil
        } else {
            do {
                bearerToken = try LifecycleMonitor.readBearerTokenLine(from: STDIN_FILENO)
            } catch {
                logger.log(
                    level: .error,
                    event: .error,
                    turn: 0,
                    message: String(describing: error),
                    detail: "missing_stdin_token",
                    exitCode: MockExitCode.badArguments.rawValue
                )
                return MockExitCode.badArguments.rawValue
            }
        }

        // 4. Load deterministic fixtures (or built-in fallback).
        logger.log(level: .info, event: .loadingModel, turn: 0, progress: 0.0)
        let deck: FixtureDeck
        do {
            deck = try FixtureLoader.load(fixturesDir: options.fixturesDir, reasoning: options.reasoning)
        } catch {
            logger.log(
                level: .error,
                event: .error,
                turn: 0,
                message: String(describing: error),
                detail: "fixture_load_failed",
                exitCode: MockExitCode.badArguments.rawValue
            )
            return MockExitCode.badArguments.rawValue
        }
        logger.log(level: .info, event: .loadingModel, turn: 0, progress: 1.0)
        logger.log(level: .info, event: .warming, turn: 0)

        // 5. Build session engine and start HTTP/1.1 listener.
        let engineConfig = MockSessionEngine.Configuration(
            deck: deck,
            reasoning: options.reasoning,
            bearerToken: bearerToken,
            idleResetSecs: options.idleResetSecs,
            simulateDelayMs: options.simulateDelayMs,
            actionWindowFrames: options.actionWindowFrames,
            reasoningHistoryRounds: options.reasoningHistoryRounds,
            forceThinkingSteps: options.forceThinkingSteps,
            maxLen: options.maxLen
        )
        let engine = MockSessionEngine(config: engineConfig, logger: logger)
        let server = SocketHTTPServer(transport: options.transport) { request in
            engine.handle(request)
        }

        let boundEndpoint: BoundEndpoint
        do {
            boundEndpoint = try server.start()
        } catch let err as SocketHTTPServer.ServerError {
            let exitCode: MockExitCode
            let detail: String
            switch err {
            case .socketPathTooLong, .invalidAddress:
                exitCode = .badArguments
                detail = "invalid_transport_arguments"
            default:
                exitCode = .engineError
                detail = "bind_failed"
            }
            logger.log(
                level: .error,
                event: .error,
                turn: 0,
                message: String(describing: err),
                detail: detail,
                exitCode: exitCode.rawValue
            )
            return exitCode.rawValue
        } catch {
            logger.log(
                level: .error,
                event: .error,
                turn: 0,
                message: String(describing: error),
                detail: "bind_failed",
                exitCode: MockExitCode.engineError.rawValue
            )
            return MockExitCode.engineError.rawValue
        }

        // 6. Start orphan prevention (stdin EOF + optional kqueue EVFILT_PROC NOTE_EXIT + signals).
        let shutdownSemaphore = DispatchSemaphore(value: 0)
        let shutdownReasonBox = ShutdownReasonBox()
        let monitor = LifecycleMonitor()

        // In default auth mode we ALWAYS monitor stdin EOF.
        // In --insecure-no-auth dev mode, monitor stdin EOF if stdin is a pipe/socket (not /dev/null or TTY).
        let watchStdinEOF = !options.insecureNoAuth || LifecycleMonitor.isPipeOrSocket(STDIN_FILENO)

        monitor.start(
            stdinFd: STDIN_FILENO,
            watchStdinEOF: watchStdinEOF,
            parentPid: options.parentPid,
            watchSignals: true
        ) { reason in
            shutdownReasonBox.set(reason)
            shutdownSemaphore.signal()
        }

        // 7. Emit strict single-line JSON ready handshake to stdout and ready JSONL event to stderr.
        let handshake: ReadyHandshake
        switch boundEndpoint {
        case .tcp(_, let port):
            handshake = ReadyHandshake(ready: true, port: Int(port), unixSocket: nil, protocolVersion: "1.0", pid: Darwin.getpid())
        case .unixSocket(let path):
            handshake = ReadyHandshake(ready: true, port: nil, unixSocket: path, protocolVersion: "1.0", pid: Darwin.getpid())
        }

        do {
            try StderrLogger.writeStdoutHandshake(handshake)
        } catch {
            server.stop()
            monitor.stop()
            logger.log(
                level: .error,
                event: .error,
                turn: 0,
                message: "Failed writing stdout ready handshake: \(error)",
                exitCode: MockExitCode.engineError.rawValue
            )
            return MockExitCode.engineError.rawValue
        }

        logger.log(
            level: .info,
            event: .ready,
            turn: 0,
            detail: boundEndpointDescription(boundEndpoint)
        )

        // 8. Block until stdin EOF, parent exit, or signal triggers graceful shutdown.
        shutdownSemaphore.wait()

        server.stop()
        monitor.stop()

        let reason = shutdownReasonBox.get() ?? .requested
        logger.log(
            level: .info,
            event: .shutdown,
            turn: 0,
            detail: reason.rawValue,
            exitCode: MockExitCode.normal.rawValue
        )
        return MockExitCode.normal.rawValue
    }

    private static func boundEndpointDescription(_ endpoint: BoundEndpoint) -> String {
        switch endpoint {
        case .tcp(let host, let port):
            return "\(host):\(port)"
        case .unixSocket(let path):
            return "unix://\(path)"
        }
    }
}

private final class ShutdownReasonBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reason: LifecycleMonitor.ShutdownReason?

    func set(_ newReason: LifecycleMonitor.ShutdownReason) {
        lock.lock()
        if reason == nil {
            reason = newReason
        }
        lock.unlock()
    }

    func get() -> LifecycleMonitor.ShutdownReason? {
        lock.lock()
        defer { lock.unlock() }
        return reason
    }
}
