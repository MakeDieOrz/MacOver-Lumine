// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

// MARK: - Structured Stderr Logger & Stdout Handshake (ML-ADR-0003)

public struct ServerReadyHandshake: Sendable, Codable, Equatable {
    public let ready: Bool
    public let port: Int?
    public let unixSocket: String?
    public let protocolVersion: String
    public let pid: Int32

    public init(ready: Bool = true, port: Int?, unixSocket: String?, protocolVersion: String = "1.0", pid: Int32) {
        self.ready = ready
        self.port = port
        self.unixSocket = unixSocket
        self.protocolVersion = protocolVersion
        self.pid = pid
    }
}

public enum ServerLogLevel: String, Sendable, Codable {
    case info
    case warn
    case error
}

public enum ServerLogEvent: String, Sendable, Codable {
    case starting
    case loadingModel
    case warming
    case ready
    case turn
    case reset
    case evict
    case error
    case shutdown
}

public final class ServerStderrLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32

    public init(fd: Int32 = STDERR_FILENO) {
        self.fd = fd
    }

    public func log(
        level: ServerLogLevel,
        event: ServerLogEvent,
        turn: Int? = nil,
        latencyMs: Double? = nil,
        message: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        exitCode: Int32? = nil
    ) {
        var obj: [String: Any] = [
            "ts": ISO8601DateFormatter.string(
                from: Date(),
                timeZone: TimeZone(secondsFromGMT: 0)!,
                formatOptions: [.withInternetDateTime, .withFractionalSeconds]
            ),
            "level": level.rawValue,
            "event": event.rawValue,
        ]
        if let turn { obj["turn"] = turn }
        if let latencyMs { obj["latencyMs"] = latencyMs }
        if let message { obj["message"] = message }
        if let detail { obj["detail"] = detail }
        if let progress { obj["progress"] = progress }
        if let exitCode { obj["exitCode"] = Int(exitCode) }

        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return
        }
        var line = data
        line.append(0x0A)
        lock.lock()
        line.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        lock.unlock()
    }

    public static func writeStdoutHandshake(_ handshake: ServerReadyHandshake) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(handshake)
        data.append(0x0A)
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if errno == EINTR {
                    continue
                } else {
                    throw POSIXError(.EIO)
                }
            }
        }
    }
}

// MARK: - Subprocess Lifecycle Monitor (ML-ADR-0003 / ML-ADR-0009)

public final class ProcessLifecycleMonitor: @unchecked Sendable {
    public enum ShutdownReason: String, Sendable {
        case stdinEOF = "stdin_eof"
        case parentExit = "parent_exit"
        case signal = "signal"
        case requested = "requested"
    }

    public enum StdinError: Error, CustomStringConvertible, Sendable {
        case eofBeforeToken
        case emptyToken
        case readError(Int32)

        public var description: String {
            switch self {
            case .eofBeforeToken: return "Stdin reached EOF before receiving Bearer token on line 1"
            case .emptyToken: return "Bearer token on stdin line 1 must not be empty"
            case .readError(let e): return "Failed reading Bearer token from stdin (errno=\(e))"
            }
        }
    }

    private let lock = NSLock()
    private var stopped = false
    private var kqFd: Int32 = -1
    private var wakeRead: Int32 = -1
    private var wakeWrite: Int32 = -1
    private var onShutdown: (@Sendable (ShutdownReason) -> Void)?

    public init() {}

    public static func readBearerTokenLine(from fd: Int32 = STDIN_FILENO, maxBytes: Int = 4096) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        var byte: UInt8 = 0
        var sawByte = false

        while bytes.count < maxBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                sawByte = true
                if byte == 0x0A { break }
                bytes.append(byte)
            } else if n == 0 {
                if !sawByte { throw StdinError.eofBeforeToken }
                break
            } else {
                if errno == EINTR { continue }
                throw StdinError.readError(errno)
            }
        }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard let raw = String(bytes: bytes, encoding: .utf8) else {
            throw StdinError.emptyToken
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw StdinError.emptyToken
        }
        return trimmed
    }

    public func start(
        stdinFd: Int32 = STDIN_FILENO,
        watchStdinEOF: Bool,
        parentPid: Int32?,
        watchSignals: Bool = true,
        onShutdown: @escaping @Sendable (ShutdownReason) -> Void
    ) {
        lock.lock()
        self.onShutdown = onShutdown
        self.stopped = false
        var pfds: [Int32] = [-1, -1]
        if Darwin.pipe(&pfds) == 0 {
            self.wakeRead = pfds[0]
            self.wakeWrite = pfds[1]
            _ = fcntl(pfds[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(pfds[1], F_SETFL, O_NONBLOCK)
        }
        lock.unlock()

        if let pid = parentPid {
            if pid != 1 && Darwin.getppid() == 1 {
                trigger(.parentExit)
                return
            }
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH {
                trigger(.parentExit)
                return
            }
        }

        if watchStdinEOF {
            let thread = Thread { [weak self] in
                var buf = [UInt8](repeating: 0, count: 64)
                while true {
                    guard let self, !self.isStopped else { return }
                    let n = Darwin.read(stdinFd, &buf, buf.count)
                    if n == 0 {
                        self.trigger(.stdinEOF)
                        return
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        if errno == EAGAIN || errno == EWOULDBLOCK {
                            Thread.sleep(forTimeInterval: 0.02)
                            continue
                        }
                        self.trigger(.stdinEOF)
                        return
                    }
                }
            }
            thread.name = "macover-lumine-stdin-eof"
            thread.start()
        }

        let kq = Darwin.kqueue()
        guard kq >= 0 else { return }
        lock.lock()
        self.kqFd = kq
        let wakeReadFd = self.wakeRead
        lock.unlock()

        var changes: [Darwin.kevent] = []
        if wakeReadFd >= 0 {
            var ev = Darwin.kevent()
            ev.ident = UInt(wakeReadFd)
            ev.filter = Int16(EVFILT_READ)
            ev.flags = UInt16(EV_ADD | EV_ENABLE | EV_CLEAR)
            changes.append(ev)
        }
        if let pid = parentPid {
            var ev = Darwin.kevent()
            ev.ident = UInt(pid)
            ev.filter = Int16(EVFILT_PROC)
            ev.flags = UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT)
            ev.fflags = UInt32(NOTE_EXIT)
            changes.append(ev)
        }
        if watchSignals {
            for sig in [SIGTERM, SIGINT] {
                Darwin.signal(sig, SIG_IGN)
                var ev = Darwin.kevent()
                ev.ident = UInt(sig)
                ev.filter = Int16(EVFILT_SIGNAL)
                ev.flags = UInt16(EV_ADD | EV_ENABLE)
                changes.append(ev)
            }
        }

        guard !changes.isEmpty else {
            Darwin.close(kq)
            return
        }

        let regResult = changes.withUnsafeBufferPointer { ptr -> Int32 in
            kevent(kq, ptr.baseAddress, Int32(ptr.count), nil, 0, nil)
        }
        if regResult < 0, parentPid != nil, errno == ESRCH {
            trigger(.parentExit)
            return
        }

        let watcher = Thread { [weak self] in
            var events = [Darwin.kevent](repeating: Darwin.kevent(), count: 8)
            while true {
                let count = events.withUnsafeMutableBufferPointer { buf -> Int32 in
                    kevent(kq, nil, 0, buf.baseAddress, Int32(buf.count), nil)
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                guard let self, !self.isStopped else { return }
                for i in 0..<Int(count) {
                    let ev = events[i]
                    if wakeReadFd >= 0 && ev.ident == UInt(wakeReadFd) { return }
                    if ev.filter == Int16(EVFILT_PROC) && (ev.fflags & UInt32(NOTE_EXIT)) != 0 {
                        self.trigger(.parentExit)
                        return
                    }
                    if ev.filter == Int16(EVFILT_SIGNAL) {
                        self.trigger(.signal)
                        return
                    }
                }
            }
        }
        watcher.name = "macover-lumine-kqueue"
        watcher.start()
    }

    public func stop() {
        lock.lock()
        stopped = true
        onShutdown = nil
        if wakeWrite >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(wakeWrite, &b, 1)
            Darwin.close(wakeWrite)
            wakeWrite = -1
        }
        if wakeRead >= 0 {
            Darwin.close(wakeRead)
            wakeRead = -1
        }
        if kqFd >= 0 {
            Darwin.close(kqFd)
            kqFd = -1
        }
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func trigger(_ reason: ShutdownReason) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let cb = onShutdown
        onShutdown = nil
        lock.unlock()
        cb?(reason)
    }
}

// MARK: - HTTP/1.1 Socket Server (TCP Loopback & Unix Domain Socket)

public enum TransportBinding: Sendable, Equatable {
    case tcp(host: String, port: UInt16)
    case unixSocket(path: String)
}

public enum BoundListenerEndpoint: Sendable, Equatable {
    case tcp(host: String, port: UInt16)
    case unixSocket(path: String)
}

public struct HTTPWireRequest: Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
}

public struct HTTPWireResponse: Sendable {
    public let statusCode: Int
    public let statusText: String
    public let body: Data
    public let contentType: String

    public static func json(statusCode: Int, statusText: String, object: Any) -> HTTPWireResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPWireResponse(statusCode: statusCode, statusText: statusText, body: data, contentType: "application/json")
    }

    public static func detailError(statusCode: Int, statusText: String, detail: String, code: String? = nil) -> HTTPWireResponse {
        var errObj: [String: Any] = ["message": detail, "type": statusText.lowercased().replacingOccurrences(of: " ", with: "_")]
        if let code { errObj["code"] = code }
        return json(statusCode: statusCode, statusText: statusText, object: ["detail": detail, "error": errObj])
    }
}

public final class WireHTTPServer: @unchecked Sendable {
    public enum BindError: Error, Sendable {
        case invalidAddress
        case socketPathTooLong(Int)
        case socketFailed(Int32)
        case bindFailed(Int32)
        case listenFailed(Int32)
    }

    private let transport: TransportBinding
    private let handler: @Sendable (HTTPWireRequest) -> HTTPWireResponse
    private let lock = NSLock()
    private var listenFd: Int32 = -1
    private var running = false
    private var boundSocketPath: String?

    public init(transport: TransportBinding, handler: @escaping @Sendable (HTTPWireRequest) -> HTTPWireResponse) {
        self.transport = transport
        self.handler = handler
    }

    public func start() throws -> BoundListenerEndpoint {
        let endpoint: BoundListenerEndpoint
        let fd: Int32

        switch transport {
        case .tcp(let host, let port):
            guard host == "127.0.0.1" else { throw BindError.invalidAddress }
            fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw BindError.socketFailed(errno) }
            var yes: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else {
                let err = errno
                Darwin.close(fd)
                throw BindError.bindFailed(err)
            }
            guard Darwin.listen(fd, 32) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw BindError.listenFailed(err)
            }
            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &boundLen)
                }
            }
            endpoint = .tcp(host: host, port: UInt16(bigEndian: boundAddr.sin_port))

        case .unixSocket(let path):
            let utf8 = Array(path.utf8)
            guard !utf8.isEmpty, utf8.count <= 103 else {
                throw BindError.socketPathTooLong(utf8.count)
            }
            let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            _ = Darwin.unlink(path)

            fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw BindError.socketFailed(errno) }
            var yes: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_un()
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                buf.initializeMemory(as: UInt8.self, repeating: 0)
                for (i, b) in utf8.enumerated() { buf[i] = b }
            }
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            addr.sun_family = sa_family_t(AF_UNIX)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else {
                let err = errno
                Darwin.close(fd)
                throw BindError.bindFailed(err)
            }
            _ = Darwin.chmod(path, 0o600)
            guard Darwin.listen(fd, 32) == 0 else {
                let err = errno
                Darwin.close(fd)
                _ = Darwin.unlink(path)
                throw BindError.listenFailed(err)
            }
            boundSocketPath = path
            endpoint = .unixSocket(path: path)
        }

        lock.lock()
        self.listenFd = fd
        self.running = true
        lock.unlock()

        let acceptThread = Thread { [weak self] in
            self?.acceptLoop(listenFd: fd)
        }
        acceptThread.name = "macover-lumine-http-accept"
        acceptThread.start()
        return endpoint
    }

    public func stop() {
        lock.lock()
        running = false
        let fd = listenFd
        listenFd = -1
        let sockPath = boundSocketPath
        boundSocketPath = nil
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if let sockPath {
            _ = Darwin.unlink(sockPath)
        }
    }

    private func acceptLoop(listenFd: Int32) {
        while true {
            lock.lock()
            let active = running
            lock.unlock()
            if !active { return }

            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &len)
                }
            }
            if clientFd < 0 {
                if errno == EINTR { continue }
                return
            }

            let worker = Thread { [handler = self.handler] in
                Self.serveClient(fd: clientFd, handler: handler)
            }
            worker.start()
        }
    }

    private static func serveClient(fd: Int32, handler: @Sendable (HTTPWireRequest) -> HTTPWireResponse) {
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readHTTPRequest(fd: fd) else {
            let bad = HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: "Malformed HTTP request")
            writeHTTPResponse(fd: fd, response: bad)
            return
        }
        let response = handler(request)
        writeHTTPResponse(fd: fd, response: response)
    }

    private static func readHTTPRequest(fd: Int32) -> HTTPWireRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var headerEnd: Range<Data.Index>?
        let delimiter = Data("\r\n\r\n".utf8)

        while headerEnd == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > 64 * 1024 { return nil }
                headerEnd = buffer.range(of: delimiter)
            } else if n == 0 {
                return nil
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        guard let splitRange = headerEnd else { return nil }
        guard let headerStr = String(data: buffer[..<splitRange.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        guard contentLength >= 0 && contentLength <= 32 * 1024 * 1024 else { return nil }

        var body = Data(buffer[splitRange.upperBound...])
        while body.count < contentLength {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                body.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                return nil
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }
        return HTTPWireRequest(method: method, path: path, headers: headers, body: body)
    }

    private static func writeHTTPResponse(fd: Int32, response: HTTPWireResponse) {
        let header =
            "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n" +
            "Content-Type: \(response.contentType)\r\n" +
            "Content-Length: \(response.body.count)\r\n" +
            "Connection: close\r\n" +
            "Cache-Control: no-store\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        wire.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: sent), rawBuf.count - sent)
                if n > 0 {
                    sent += n
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}

// MARK: - HTTP Router & Single-Slot Request Dispatcher

public final class LumineHTTPDispatcher: @unchecked Sendable {
    private let engine: SASHEngine
    private let bearerToken: String?
    private let logger: ServerStderrLogger
    private let busyLock = NSLock()
    private var busy = false

    public init(engine: SASHEngine, bearerToken: String?, logger: ServerStderrLogger) {
        self.engine = engine
        self.bearerToken = bearerToken
        self.logger = logger
    }

    public func handle(_ req: HTTPWireRequest) -> HTTPWireResponse {
        if let expected = bearerToken {
            guard let auth = req.headers["authorization"], auth == "Bearer \(expected)" else {
                return HTTPWireResponse.detailError(statusCode: 401, statusText: "Unauthorized", detail: "Invalid or missing Bearer token")
            }
        }

        switch (req.method, req.path) {
        case ("GET", "/health"):
            let snap = engine.healthSnapshot()
            var payload: [String: Any] = [
                "status": "ok",
                "reasoning": snap.reasoning,
                "force_thinking_steps": snap.forceThinkingSteps,
                "action_window_frames": snap.actionWindowFrames,
                "max_len": snap.maxLen,
                "reasoning_history_rounds": snap.reasoningHistoryRounds,
                "cached_turns": snap.cachedTurns,
                "action_frames": snap.actionFrames,
                "req_pos": snap.reqPos,
                "total_turns": snap.totalTurns,
                "steps_since_thinking": snap.stepsSinceThinking,
                "modelId": snap.modelID,
                "quant": snap.quant,
                "protocolVersion": "1.0",
                "capabilities": [
                    "action_only": true,
                    "include_reasoning_context": true,
                    "chunked_prefill": true,
                    "sparse_action_head": true,
                    "metal_gpu": snap.hasMetalGPU,
                ],
            ]
            if snap.modelID.isEmpty {
                payload["modelId"] = "lumine-local"
            }
            return HTTPWireResponse.json(statusCode: 200, statusText: "OK", object: payload)

        case ("POST", "/reset"):
            guard acquireSlot() else {
                return HTTPWireResponse.detailError(
                    statusCode: 409,
                    statusText: "Conflict",
                    detail: "Server is busy processing an active request; cannot reset concurrently"
                )
            }
            defer { releaseSlot() }
            engine.reset()
            logger.log(level: .info, event: .reset, detail: "explicit_reset")
            return HTTPWireResponse.json(statusCode: 200, statusText: "OK", object: ["status": "reset", "ok": true])

        case ("POST", "/v1/chat/completions"):
            guard acquireSlot() else {
                return HTTPWireResponse.detailError(
                    statusCode: 409,
                    statusText: "Conflict",
                    detail: "Single inference slot busy with an active request"
                )
            }
            defer { releaseSlot() }
            return handleChatCompletions(req.body)

        default:
            return HTTPWireResponse.detailError(statusCode: 404, statusText: "Not Found", detail: "Unknown endpoint \(req.method) \(req.path)")
        }
    }

    private func acquireSlot() -> Bool {
        busyLock.lock()
        defer { busyLock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    private func releaseSlot() {
        busyLock.lock()
        busy = false
        busyLock.unlock()
    }

    private func parseStrictJSONBool(_ rawValue: Any?, fieldName: String) throws -> Bool? {
        guard let rawValue else { return nil }
        guard let boolVal = rawValue as? Bool,
              CFGetTypeID(rawValue as CFTypeRef) == CFBooleanGetTypeID() else {
            throw NSError(
                domain: "LumineWire",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "\(fieldName) must be a JSON boolean"]
            )
        }
        return boolVal
    }

    private func handleChatCompletions(_ body: Data) -> HTTPWireResponse {
        let jsonAny: Any
        do {
            jsonAny = try JSONSerialization.jsonObject(with: body)
        } catch {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: "Request body must be valid JSON")
        }
        guard let dict = jsonAny as? [String: Any] else {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: "Request body must be a JSON object")
        }

        let stream: Bool
        do {
            stream = try parseStrictJSONBool(dict["stream"], fieldName: "stream") ?? false
        } catch {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: String(describing: error))
        }
        if stream {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: "stream=true is not supported")
        }

        let actionOnly: Bool
        let includeReasoningContext: Bool
        do {
            actionOnly = try parseStrictJSONBool(dict["action_only"], fieldName: "action_only") ?? false
            includeReasoningContext = try parseStrictJSONBool(dict["include_reasoning_context"], fieldName: "include_reasoning_context") ?? false
        } catch {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: String(describing: error))
        }
        let maxTokens = dict["max_tokens"] as? Int
        let temperature = (dict["temperature"] as? NSNumber)?.floatValue ?? 0.0
        let topP = (dict["top_p"] as? NSNumber)?.floatValue

        // Strict SASH [system, user_image_only] invariant validation.
        guard let messages = dict["messages"] as? [[String: Any]], messages.count == 2 else {
            return HTTPWireResponse.detailError(
                statusCode: 400,
                statusText: "Bad Request",
                detail: "SASH requires exactly two messages: [system, user_image_only]"
            )
        }
        guard (messages[0]["role"] as? String) == "system",
              let systemPrompt = messages[0]["content"] as? String else {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: "messages[0] must be role='system' with string content")
        }
        guard (messages[1]["role"] as? String) == "user",
              let userParts = messages[1]["content"] as? [[String: Any]],
              userParts.count == 1,
              (userParts[0]["type"] as? String) == "image_url",
              let imageURLObj = userParts[0]["image_url"] as? [String: Any],
              let imageURL = imageURLObj["url"] as? String, !imageURL.isEmpty else {
            return HTTPWireResponse.detailError(
                statusCode: 400,
                statusText: "Bad Request",
                detail: "messages[1] must be role='user' containing exactly one image_url part and zero text"
            )
        }

        do {
            let output = try engine.runChatCompletion(
                systemPrompt: systemPrompt,
                imageDataURL: imageURL,
                maxTokens: maxTokens,
                temperature: temperature,
                topP: topP,
                actionOnly: actionOnly,
                includeReasoningContext: includeReasoningContext
            )

            logger.log(
                level: .info,
                event: .turn,
                turn: Int(engine.healthSnapshot().totalTurns),
                latencyMs: output.timing.totalMs,
                detail: output.resetTrigger ?? (output.evictedTurns > 0 ? "evict=\(output.evictedTurns)" : "ok")
            )

            var responseObj: [String: Any] = [
                "id": "chatcmpl-\(UUID().uuidString.lowercased())",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": dict["model"] as? String ?? "lumine2",
                "choices": [
                    [
                        "index": 0,
                        "message": [
                            "role": "assistant",
                            "content": output.replyText,
                        ],
                        "finish_reason": output.stopTokenID == nil ? "length" : "stop",
                    ]
                ],
                "usage": [
                    "prompt_tokens": output.timing.promptTokenCount,
                    "completion_tokens": output.timing.completionTokenCount,
                    "total_tokens": output.timing.promptTokenCount + output.timing.completionTokenCount,
                ],
            ]
            if let policy = output.decoderPolicy {
                responseObj["decoder_policy"] = policy.mapValues { $0.toAny() }
            }
            if let ctx = output.reasoningContext {
                responseObj["reasoning_context"] = ctx.mapValues { $0.toAny() }
            }
            return HTTPWireResponse.json(statusCode: 200, statusText: "OK", object: responseObj)
        } catch SASHEngine.EngineError.actionOnlyViolation(let detail) {
            return HTTPWireResponse.detailError(statusCode: 409, statusText: "Conflict", detail: detail, code: "ActionOnlyViolation")
        } catch {
            return HTTPWireResponse.detailError(statusCode: 400, statusText: "Bad Request", detail: String(describing: error))
        }
    }
}
