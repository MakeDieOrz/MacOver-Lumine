// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Single-line stdout ready handshake per ML-ADR-0003.
public struct ReadyHandshake: Encodable, Decodable, Sendable, Equatable {
    public let ready: Bool
    public let port: Int?
    public let unixSocket: String?
    public let protocolVersion: String
    public let pid: Int32

    public init(
        ready: Bool = true,
        port: Int?,
        unixSocket: String?,
        protocolVersion: String = "1.0",
        pid: Int32
    ) {
        self.ready = ready
        self.port = port
        self.unixSocket = unixSocket
        self.protocolVersion = protocolVersion
        self.pid = pid
    }

    private enum CodingKeys: String, CodingKey {
        case ready
        case port
        case unixSocket
        case protocolVersion
        case pid
    }

    /// Always emits both `port` and `unixSocket` (explicit `null` for the inactive transport).
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ready, forKey: .ready)
        if let port {
            try container.encode(port, forKey: .port)
        } else {
            try container.encodeNil(forKey: .port)
        }
        if let unixSocket {
            try container.encode(unixSocket, forKey: .unixSocket)
        } else {
            try container.encodeNil(forKey: .unixSocket)
        }
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(pid, forKey: .pid)
    }

    public func jsonLineData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A) // '\n'
        return data
    }
}

/// Structured stderr log levels matching `stderr-event.schema.json`.
public enum LogLevel: String, Encodable, Decodable, Sendable {
    case debug
    case info
    case warn
    case error
}

/// Lifecycle & runtime events emitted to stderr as JSON Lines (ML-ADR-0003).
public enum LifecycleEvent: String, Encodable, Decodable, Sendable {
    case starting
    case loadingModel
    case warming
    case ready
    case busy
    case turnCompleted = "turn_completed"
    case systemPromptChanged = "system_prompt_changed"
    case idleReset = "idle_reset"
    case reset
    case degraded
    case shutdown
    case error
}

/// Single JSONL record written to stderr.
public struct StderrLogEntry: Encodable, Sendable {
    public let ts: String
    public let level: LogLevel
    public let event: LifecycleEvent
    public let turn: Int?
    public let latencyMs: Double?
    public let message: String?
    public let detail: String?
    public let progress: Double?
    public let exitCode: Int32?

    public init(
        ts: String,
        level: LogLevel,
        event: LifecycleEvent,
        turn: Int? = nil,
        latencyMs: Double? = nil,
        message: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        exitCode: Int32? = nil
    ) {
        self.ts = ts
        self.level = level
        self.event = event
        self.turn = turn
        self.latencyMs = latencyMs
        self.message = message
        self.detail = detail
        self.progress = progress
        self.exitCode = exitCode
    }

    private enum CodingKeys: String, CodingKey {
        case ts
        case level
        case event
        case turn
        case latencyMs
        case message
        case detail
        case progress
        case exitCode
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ts, forKey: .ts)
        try container.encode(level, forKey: .level)
        try container.encode(event, forKey: .event)
        if let turn {
            try container.encode(turn, forKey: .turn)
        } else {
            try container.encodeNil(forKey: .turn)
        }
        if let latencyMs {
            try container.encode(latencyMs, forKey: .latencyMs)
        } else {
            try container.encodeNil(forKey: .latencyMs)
        }
        if let message {
            try container.encode(message, forKey: .message)
        }
        if let detail {
            try container.encode(detail, forKey: .detail)
        }
        if let progress {
            try container.encode(progress, forKey: .progress)
        }
        if let exitCode {
            try container.encode(exitCode, forKey: .exitCode)
        }
    }
}

/// Thread-safe JSONL logger that writes exclusively to stderr (or a custom sink in tests).
/// Never logs secrets or Bearer tokens.
public final class StderrLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let sink: @Sendable (Data) -> Void

    public init(sink: (@Sendable (Data) -> Void)? = nil) {
        if let sink {
            self.sink = sink
        } else {
            self.sink = { data in
                data.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    var written = 0
                    while written < rawBuf.count {
                        let n = Darwin.write(STDERR_FILENO, base.advanced(by: written), rawBuf.count - written)
                        if n <= 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        written += n
                    }
                }
            }
        }
    }

    public func log(
        level: LogLevel,
        event: LifecycleEvent,
        turn: Int? = nil,
        latencyMs: Double? = nil,
        message: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        exitCode: Int32? = nil
    ) {
        let entry = StderrLogEntry(
            ts: Self.iso8601UTCNow(),
            level: level,
            event: event,
            turn: turn,
            latencyMs: latencyMs.map { ($0 * 1000.0).rounded() / 1000.0 },
            message: message,
            detail: detail,
            progress: progress,
            exitCode: exitCode
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        sink(data)
    }

    /// Formats current UTC time as ISO-8601 (`YYYY-MM-DDTHH:MM:SS.sssZ`) using POSIX gmtime_r.
    public static func iso8601UTCNow() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var sec = tv.tv_sec
        var tmVal = tm()
        gmtime_r(&sec, &tmVal)
        let ms = Int(tv.tv_usec / 1000)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            tmVal.tm_year + 1900,
            tmVal.tm_mon + 1,
            tmVal.tm_mday,
            tmVal.tm_hour,
            tmVal.tm_min,
            tmVal.tm_sec,
            ms
        )
    }

    /// Writes the single-line ready handshake to stdout (or provided fd) and flushes.
    public static func writeStdoutHandshake(_ handshake: ReadyHandshake, fd: Int32 = STDOUT_FILENO) throws {
        let data = try handshake.jsonLineData()
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                written += n
            }
        }
    }
}
