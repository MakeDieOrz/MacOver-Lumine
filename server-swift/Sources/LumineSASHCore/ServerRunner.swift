// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import MLX

/// Main CLI entrypoint logic for `macover-lumine-server` (`ML-ADR-0003`, `ML-ADR-0004`, `ML-ADR-0008`).
public enum ServerRunner {
    public struct Options: Sendable {
        public var mode: Mode = .serve
        public var transport: TransportBinding = .tcp(host: "127.0.0.1", port: 0)
        public var modelDir: String?
        public var reasoning: Bool = false
        public var idleResetSecs: Int = 3600
        public var actionWindowFrames: Int = 40
        public var reasoningHistoryRounds: Int = 15
        public var forceThinkingSteps: Int = -1
        public var maxLen: Int = 32_768
        public var prefillChunkSize: Int = 256
        public var parentPid: Int32?
        public var insecureNoAuth: Bool = false
        public var allowLowMemory: Bool = false
        public var overrideMetallibSHA256: String?
        public var convertSrc: String?
        public var convertDst: String?
        public var convertQuant: String = "auto"
        public var convertSourceManifest: String?
        public var convertModelID: String?
        public var convertDeleteSource: LocalMLXConverter.SourceCleanupMode = .none
        public var generateTinyDir: String?

        public enum Mode: Sendable {
            case serve
            case selfTestMetal
            case generateTinyModel
            case convertWeights
            case recommendQuant
            case printVersion
        }
    }

    public static func parseOptions(_ arguments: [String]) throws -> Options {
        var opts = Options()
        var portSpecified: UInt16?
        var unixPathSpecified: String?

        var idx = 0
        func nextVal(_ flag: String) throws -> String {
            idx += 1
            guard idx < arguments.count else {
                throw ParseError("Missing value for \(flag)")
            }
            return arguments[idx]
        }

        while idx < arguments.count {
            let arg = arguments[idx]
            switch arg {
            case "--version":
                opts.mode = .printVersion
            case "--recommend-quant":
                opts.mode = .recommendQuant
            case "--self-test-metal":
                opts.mode = .selfTestMetal
            case "--generate-tiny-model":
                opts.mode = .generateTinyModel
                opts.generateTinyDir = try nextVal(arg)
            case "--convert-weights":
                opts.mode = .convertWeights
            case "--src":
                opts.convertSrc = try nextVal(arg)
            case "--dst":
                opts.convertDst = try nextVal(arg)
            case "--quant":
                opts.convertQuant = try nextVal(arg)
            case "--verify-source-manifest":
                opts.convertSourceManifest = try nextVal(arg)
            case "--model-id":
                opts.convertModelID = try nextVal(arg)
            case "--delete-source":
                opts.convertDeleteSource = .afterVerify
            case "--delete-source-shards":
                opts.convertDeleteSource = .perShard
            case "--model-dir":
                opts.modelDir = try nextVal(arg)
            case "--port":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 0, v <= 65535 else {
                    throw ParseError("Invalid --port '\(s)'")
                }
                portSpecified = UInt16(v)
            case "--unix-socket":
                let p = try nextVal(arg).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !p.isEmpty, p.utf8.count <= 103 else {
                    throw ParseError("--unix-socket path empty or exceeds macOS 103-byte sun_path limit")
                }
                unixPathSpecified = p
            case "--reasoning":
                let s = try nextVal(arg).lowercased()
                opts.reasoning = (s == "true" || s == "1" || s == "yes")
            case "--no-reasoning":
                opts.reasoning = false
            case "--idle-reset-secs":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 0 else { throw ParseError("Invalid --idle-reset-secs '\(s)'") }
                opts.idleResetSecs = v
            case "--action-window-frames":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 1 else { throw ParseError("Invalid --action-window-frames '\(s)'") }
                opts.actionWindowFrames = v
            case "--reasoning-history-rounds":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 0 else { throw ParseError("Invalid --reasoning-history-rounds '\(s)'") }
                opts.reasoningHistoryRounds = v
            case "--force-thinking-steps":
                let s = try nextVal(arg)
                guard let v = Int(s) else { throw ParseError("Invalid --force-thinking-steps '\(s)'") }
                opts.forceThinkingSteps = v
            case "--max-len":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 256 else { throw ParseError("Invalid --max-len '\(s)'") }
                opts.maxLen = v
            case "--prefill-chunk":
                let s = try nextVal(arg)
                guard let v = Int(s), v >= 16 else { throw ParseError("Invalid --prefill-chunk '\(s)'") }
                opts.prefillChunkSize = v
            case "--parent-pid":
                let s = try nextVal(arg)
                guard let v = Int32(s), v > 0 else { throw ParseError("Invalid --parent-pid '\(s)'") }
                opts.parentPid = v
            case "--insecure-no-auth":
                opts.insecureNoAuth = true
            case "--allow-low-memory":
                opts.allowLowMemory = true
            case "--override-metallib-sha256":
                opts.overrideMetallibSHA256 = try nextVal(arg)
            default:
                throw ParseError("Unknown CLI argument: \(arg)")
            }
            idx += 1
        }

        if portSpecified != nil && unixPathSpecified != nil {
            throw ParseError("--port and --unix-socket are mutually exclusive")
        }
        if let unixPathSpecified {
            opts.transport = .unixSocket(path: unixPathSpecified)
        } else if let portSpecified {
            opts.transport = .tcp(host: "127.0.0.1", port: portSpecified)
        }
        return opts
    }

    public static func run(arguments: [String]) -> Int32 {
        let logger = ServerStderrLogger()
        let options: Options
        do {
            options = try parseOptions(arguments)
        } catch {
            logger.log(
                level: .error,
                event: .error,
                message: String(describing: error),
                detail: "invalid_cli_arguments",
                exitCode: ServerExitCode.badArguments.rawValue
            )
            return ServerExitCode.badArguments.rawValue
        }

        if options.mode == .printVersion {
            let embedded = HardwareAndSecurityGuards.embeddedMetallibSHA256()
            print("macover-lumine-server protocol=1.0 metallibSha256=\(embedded.isEmpty ? "none" : embedded)")
            return ServerExitCode.normal.rawValue
        }

        if options.mode == .recommendQuant {
            let memBytes = ProcessInfo.processInfo.physicalMemory
            let memGB = Int(memBytes / (1024 * 1024 * 1024))
            let rec = LocalMLXConverter.QuantProfile.recommended(physicalMemoryBytes: memBytes)
            let obj: [String: Any] = [
                "physicalMemoryGB": memGB,
                "recommendedQuant": rec.rawValue,
                "supportedQuants": LocalMLXConverter.QuantProfile.allCases.map(\.rawValue),
                "zeroDerivativeDistribution": true,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return ServerExitCode.normal.rawValue
        }

        // 1. Verify mlx.metallib SHA-256 BEFORE initializing MLX / Metal (exit 4 on mismatch).
        do {
            _ = try HardwareAndSecurityGuards.verifyMetallibBeforeMetalLoad(
                overrideExpectedSHA256: options.overrideMetallibSHA256
            )
        } catch let err as GuardError {
            logger.log(
                level: .error,
                event: .error,
                message: err.localizedDescription,
                detail: "metallib_verification_failed",
                exitCode: err.exitCode.rawValue
            )
            return err.exitCode.rawValue
        } catch {
            logger.log(
                level: .error,
                event: .error,
                message: String(describing: error),
                detail: "metallib_verification_failed",
                exitCode: ServerExitCode.metallibCheckFailed.rawValue
            )
            return ServerExitCode.metallibCheckFailed.rawValue
        }

        switch options.mode {
        case .printVersion, .recommendQuant:
            return ServerExitCode.normal.rawValue

        case .selfTestMetal:
            let preferredDevice: Device = HardwareAndSecurityGuards.hasMetalGPUDevice() ? .gpu : .cpu
            let vals = Device.withDefaultDevice(preferredDevice) {
                let a = MLXArray([Float32(1), 2, 3, 4], [2, 2])
                let b = MLXArray([Float32(2), 0, 1, 2], [2, 2])
                let c = matmul(a, b)
                MLX.eval(c)
                return c.asArray(Float32.self)
            }
            guard vals == [4, 4, 10, 8] else {
                logger.log(level: .error, event: .error, message: "Metal self-test numerical mismatch", exitCode: ServerExitCode.engineError.rawValue)
                return ServerExitCode.engineError.rawValue
            }
            logger.log(level: .info, event: .ready, detail: HardwareAndSecurityGuards.hasMetalGPUDevice() ? "metal_self_test_ok" : "cpu_self_test_ok")
            return ServerExitCode.normal.rawValue

        case .generateTinyModel:
            guard let dir = options.generateTinyDir else {
                return ServerExitCode.badArguments.rawValue
            }
            do {
                let verified = try TinyTestModelBuilder.generate(at: URL(fileURLWithPath: dir))
                logger.log(level: .info, event: .ready, detail: "generated_tiny_model=\(verified.rootURL.path)")
                return ServerExitCode.normal.rawValue
            } catch {
                logger.log(level: .error, event: .error, message: String(describing: error), exitCode: ServerExitCode.engineError.rawValue)
                return ServerExitCode.engineError.rawValue
            }

        case .convertWeights:
            guard let src = options.convertSrc, let dst = options.convertDst else {
                logger.log(
                    level: .error,
                    event: .error,
                    message: "--convert-weights requires --src <hf-dir> --dst <out-dir>",
                    exitCode: ServerExitCode.badArguments.rawValue
                )
                return ServerExitCode.badArguments.rawValue
            }
            logger.log(
                level: .info,
                event: .starting,
                detail: "convert_weights quant=\(options.convertQuant) cleanup=\(options.convertDeleteSource.rawValue)"
            )
            do {
                let preferredDevice: Device = HardwareAndSecurityGuards.hasMetalGPUDevice() ? .gpu : .cpu
                let result = try Device.withDefaultDevice(preferredDevice) {
                    try LocalMLXConverter.convert(
                        sourceDir: URL(fileURLWithPath: src),
                        outputDir: URL(fileURLWithPath: dst),
                        quantProfileRaw: options.convertQuant,
                        sourceManifestURL: options.convertSourceManifest.map { URL(fileURLWithPath: $0) },
                        modelID: options.convertModelID,
                        deleteSourceMode: options.convertDeleteSource
                    ) { idx, total, name in
                        logger.log(
                            level: .info,
                            event: .loadingModel,
                            detail: "converting_shard \(idx)/\(total): \(name)",
                            progress: Double(idx) / Double(max(1, total))
                        )
                    }
                }
                let summary: [String: Any] = [
                    "outputDir": result.outputDir.path,
                    "quant": result.quantProfile.rawValue,
                    "shardCount": result.shardCount,
                    "tensorCount": result.tensorCount,
                    "quantizedTensorCount": result.quantizedTensorCount,
                    "outputBytes": result.outputBytes,
                    "actionDfaSha256": result.actionDFASHA256,
                    "weightsSha256Path": result.weightsSHA256URL.path,
                    "verifiedFileCount": result.verifiedFileCount,
                    "deletedSource": result.deletedSource,
                ]
                if let summaryData = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
                   let summaryText = String(data: summaryData, encoding: .utf8) {
                    print(summaryText)
                }
                logger.log(
                    level: .info,
                    event: .ready,
                    detail: "converted_tensors=\(result.tensorCount) quantized=\(result.quantizedTensorCount) profile=\(result.quantProfile.rawValue) deletedSource=\(result.deletedSource)",
                    progress: 1.0
                )
                return ServerExitCode.normal.rawValue
            } catch let convErr as LocalMLXConverter.ConverterError {
                let exitCode: ServerExitCode
                switch convErr {
                case .unsupportedQuantProfile, .unsafeCleanupPath:
                    exitCode = .badArguments
                default:
                    exitCode = .modelVerificationFailed
                }
                logger.log(level: .error, event: .error, message: convErr.localizedDescription, exitCode: exitCode.rawValue)
                return exitCode.rawValue
            } catch {
                logger.log(level: .error, event: .error, message: String(describing: error), exitCode: ServerExitCode.modelVerificationFailed.rawValue)
                return ServerExitCode.modelVerificationFailed.rawValue
            }

        case .serve:
            return runServeLoop(options: options, logger: logger)
        }
    }

    private static func runServeLoop(options: Options, logger: ServerStderrLogger) -> Int32 {
        logger.log(level: .info, event: .starting, turn: 0, detail: options.reasoning ? "reasoning" : "instant")

        // 2. Unified memory & thermal precheck (exit 5 if < 24 GiB without --allow-low-memory).
        do {
            try HardwareAndSecurityGuards.checkMemoryAndThermal(allowLowMemory: options.allowLowMemory)
        } catch let err as GuardError {
            logger.log(level: .error, event: .error, turn: 0, message: err.localizedDescription, detail: "memory_precheck", exitCode: err.exitCode.rawValue)
            return err.exitCode.rawValue
        } catch {
            return ServerExitCode.memoryPrecheckFailed.rawValue
        }

        // 3. Stdin line-1 Bearer token (never argv/env, never logged).
        let bearerToken: String?
        if options.insecureNoAuth {
            bearerToken = nil
        } else {
            do {
                bearerToken = try ProcessLifecycleMonitor.readBearerTokenLine(from: STDIN_FILENO)
            } catch {
                logger.log(level: .error, event: .error, turn: 0, message: String(describing: error), detail: "missing_stdin_token", exitCode: ServerExitCode.badArguments.rawValue)
                return ServerExitCode.badArguments.rawValue
            }
        }

        // 4. Verify --model-dir & weight shard hashes (exit 3 on failure).
        guard let modelDir = options.modelDir, !modelDir.isEmpty else {
            logger.log(level: .error, event: .error, turn: 0, message: "--model-dir is required for MLX inference mode", detail: "missing_model_dir", exitCode: ServerExitCode.badArguments.rawValue)
            return ServerExitCode.badArguments.rawValue
        }

        logger.log(level: .info, event: .loadingModel, turn: 0, progress: 0.0)
        let verifiedModel: VerifiedModelDirectory
        do {
            verifiedModel = try WeightDirectoryVerifier.verify(modelDirPath: modelDir)
        } catch {
            logger.log(level: .error, event: .error, turn: 0, message: String(describing: error), detail: "model_verification_failed", exitCode: ServerExitCode.modelVerificationFailed.rawValue)
            return ServerExitCode.modelVerificationFailed.rawValue
        }

        // 5. Load MLX model & SASH engine.
        let engine: SASHEngine
        do {
            let engineConfig = SASHEngine.Configuration(
                reasoning: options.reasoning,
                actionWindowFrames: options.actionWindowFrames,
                reasoningHistoryRounds: options.reasoningHistoryRounds,
                forceThinkingSteps: options.forceThinkingSteps,
                maxLen: options.maxLen,
                idleResetSecs: options.idleResetSecs,
                prefillChunkSize: options.prefillChunkSize
            )
            engine = try SASHEngine(verifiedDir: verifiedModel, config: engineConfig)
        } catch {
            logger.log(level: .error, event: .error, turn: 0, message: String(describing: error), detail: "engine_init_failed", exitCode: ServerExitCode.engineError.rawValue)
            return ServerExitCode.engineError.rawValue
        }
        logger.log(level: .info, event: .loadingModel, turn: 0, progress: 1.0)
        logger.log(level: .info, event: .warming, turn: 0)

        // 6. Start HTTP listener & orphan monitors.
        let dispatcher = LumineHTTPDispatcher(engine: engine, bearerToken: bearerToken, logger: logger)
        let server = WireHTTPServer(transport: options.transport) { req in
            dispatcher.handle(req)
        }

        let bound: BoundListenerEndpoint
        do {
            bound = try server.start()
        } catch let err as WireHTTPServer.BindError {
            let code: ServerExitCode = switch err {
            case .invalidAddress, .socketPathTooLong: .badArguments
            default: .engineError
            }
            logger.log(level: .error, event: .error, turn: 0, message: String(describing: err), exitCode: code.rawValue)
            return code.rawValue
        } catch {
            logger.log(level: .error, event: .error, turn: 0, message: String(describing: error), exitCode: ServerExitCode.engineError.rawValue)
            return ServerExitCode.engineError.rawValue
        }

        let shutdownSem = DispatchSemaphore(value: 0)
        let reasonBox = ReasonHolder()
        let monitor = ProcessLifecycleMonitor()
        monitor.start(
            stdinFd: STDIN_FILENO,
            watchStdinEOF: !options.insecureNoAuth,
            parentPid: options.parentPid,
            watchSignals: true
        ) { reason in
            reasonBox.set(reason)
            shutdownSem.signal()
        }

        // 7. Single-line JSON handshake on stdout (nothing else allowed on stdout).
        let handshake: ServerReadyHandshake
        switch bound {
        case .tcp(_, let port):
            handshake = ServerReadyHandshake(port: Int(port), unixSocket: nil, pid: Darwin.getpid())
        case .unixSocket(let path):
            handshake = ServerReadyHandshake(port: nil, unixSocket: path, pid: Darwin.getpid())
        }
        do {
            try ServerStderrLogger.writeStdoutHandshake(handshake)
        } catch {
            server.stop()
            monitor.stop()
            return ServerExitCode.engineError.rawValue
        }

        logger.log(level: .info, event: .ready, turn: 0)
        shutdownSem.wait()

        server.stop()
        monitor.stop()
        logger.log(level: .info, event: .shutdown, turn: 0, detail: reasonBox.get()?.rawValue ?? "requested", exitCode: 0)
        return ServerExitCode.normal.rawValue
    }

    private struct ParseError: Error, CustomStringConvertible {
        let message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }

    private final class ReasonHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var reason: ProcessLifecycleMonitor.ShutdownReason?
        func set(_ r: ProcessLifecycleMonitor.ShutdownReason) {
            lock.lock()
            if reason == nil { reason = r }
            lock.unlock()
        }
        func get() -> ProcessLifecycleMonitor.ShutdownReason? {
            lock.lock()
            defer { lock.unlock() }
            return reason
        }
    }
}
