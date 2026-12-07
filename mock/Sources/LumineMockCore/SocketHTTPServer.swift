// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Bound listener endpoint returned once `SocketHTTPServer.start()` succeeds.
public enum BoundEndpoint: Sendable, Equatable {
    case tcp(host: String, port: UInt16)
    case unixSocket(path: String)
}

/// Zero-dependency multi-client HTTP/1.1 server supporting loopback TCP (`127.0.0.1`)
/// and host-private `0700` Unix Domain Sockets on macOS Darwin sockets.
public final class SocketHTTPServer: @unchecked Sendable {
    public enum ServerError: Error, Sendable, CustomStringConvertible {
        case invalidAddress(String)
        case socketPathTooLong(Int)
        case pathOccupiedByNonSocket(String)
        case directoryCreationFailed(path: String, reason: String)
        case socketFailed(Int32)
        case bindFailed(Int32, String)
        case listenFailed(Int32)
        case getsocknameFailed(Int32)

        public var description: String {
            switch self {
            case .invalidAddress(let msg):
                return "Invalid bind address: \(msg)"
            case .socketPathTooLong(let count):
                return "Unix socket path length \(count) exceeds macOS sun_path limit (103 bytes)"
            case .pathOccupiedByNonSocket(let path):
                return "Refusing to unlink non-socket file at \(path)"
            case .directoryCreationFailed(let path, let reason):
                return "Failed to prepare socket directory \(path): \(reason)"
            case .socketFailed(let code):
                return "socket() failed (errno=\(code))"
            case .bindFailed(let code, let target):
                return "bind() failed for \(target) (errno=\(code))"
            case .listenFailed(let code):
                return "listen() failed (errno=\(code))"
            case .getsocknameFailed(let code):
                return "getsockname() failed (errno=\(code))"
            }
        }
    }

    private let transport: TransportMode
    private let handler: @Sendable (HTTPRequest) -> HTTPResponse
    private let connectionQueue = DispatchQueue(label: "lumine.mock.http.connections", attributes: .concurrent)

    private let lock = NSLock()
    private var listenFd: Int32 = -1
    private var wakeReadFd: Int32 = -1
    private var wakeWriteFd: Int32 = -1
    private var boundUnixPath: String? = nil
    private var running = false
    private var acceptDoneSemaphore: DispatchSemaphore? = nil

    public init(
        transport: TransportMode,
        handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse
    ) {
        self.transport = transport
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// Binds and begins accepting HTTP/1.1 connections asynchronously.
    @discardableResult
    public func start() throws -> BoundEndpoint {
        Darwin.signal(SIGPIPE, SIG_IGN)

        let fd: Int32
        let endpoint: BoundEndpoint

        switch transport {
        case .tcp(let host, let port):
            guard host == "127.0.0.1" else {
                throw ServerError.invalidAddress("Non-loopback host '\(host)' is forbidden by ML-ADR-0003")
            }
            (fd, endpoint) = try bindTCP(port: port)

        case .unixSocket(let path):
            (fd, endpoint) = try bindUnixSocket(path: path)
        }

        var pipeFds: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFds) != 0 {
            let err = errno
            Darwin.close(fd)
            if case .unixSocket(let path) = endpoint {
                Darwin.unlink(path)
            }
            throw ServerError.socketFailed(err)
        }
        let wakeRead = pipeFds[0]
        let wakeWrite = pipeFds[1]
        _ = fcntl(wakeRead, F_SETFL, O_NONBLOCK)
        _ = fcntl(wakeWrite, F_SETFL, O_NONBLOCK)

        let doneSem = DispatchSemaphore(value: 0)
        lock.lock()
        self.listenFd = fd
        self.wakeReadFd = wakeRead
        self.wakeWriteFd = wakeWrite
        if case .unixSocket(let path) = endpoint {
            self.boundUnixPath = path
        }
        self.running = true
        self.acceptDoneSemaphore = doneSem
        lock.unlock()

        let server = self
        let acceptThread = Thread {
            server.acceptLoop(listenFd: fd, wakeReadFd: wakeRead, doneSemaphore: doneSem)
        }
        acceptThread.name = "lumine.mock.http.accept"
        acceptThread.start()

        return endpoint
    }

    /// Stops accepting new connections, closes sockets, and unlinks any Unix Domain Socket cleanly.
    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let lfd = listenFd
        let wRead = wakeReadFd
        let wWrite = wakeWriteFd
        let unixPath = boundUnixPath
        let doneSem = acceptDoneSemaphore
        listenFd = -1
        wakeReadFd = -1
        wakeWriteFd = -1
        boundUnixPath = nil
        acceptDoneSemaphore = nil
        lock.unlock()

        if wWrite >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wWrite, &byte, 1)
            Darwin.close(wWrite)
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        if wasRunning, let doneSem {
            _ = doneSem.wait(timeout: .now() + .seconds(2))
        }
        if wRead >= 0 {
            Darwin.close(wRead)
        }
        if let unixPath {
            Darwin.unlink(unixPath)
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func bindTCP(port: UInt16) throws -> (Int32, BoundEndpoint) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServerError.socketFailed(errno)
        }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServerError.bindFailed(err, "127.0.0.1:\(port)")
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServerError.listenFailed(err)
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServerError.getsocknameFailed(err)
        }

        let actualPort = UInt16(bigEndian: boundAddr.sin_port)
        return (fd, .tcp(host: "127.0.0.1", port: actualPort))
    }

    private func bindUnixSocket(path: String) throws -> (Int32, BoundEndpoint) {
        let pathUTF8 = Array(path.utf8)
        guard pathUTF8.count <= CLIOptions.maxUnixSocketPathBytes else {
            throw ServerError.socketPathTooLong(pathUTF8.count)
        }

        // Ensure parent directory exists with 0700 permissions (ML-ADR-0003).
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        let parentPath = parentURL.path
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: parentPath, isDirectory: &isDir) {
            do {
                try FileManager.default.createDirectory(
                    at: parentURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                _ = Darwin.chmod(parentPath, 0o700)
            } catch {
                throw ServerError.directoryCreationFailed(path: parentPath, reason: error.localizedDescription)
            }
        } else if !isDir.boolValue {
            throw ServerError.directoryCreationFailed(path: parentPath, reason: "Parent path exists and is not a directory")
        }

        // Remove stale socket only if existing entry is actually a socket.
        var st = stat()
        if Darwin.lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFSOCK {
                Darwin.unlink(path)
            } else {
                throw ServerError.pathOccupiedByNonSocket(path)
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServerError.socketFailed(errno)
        }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathUTF8.enumerated() {
                rawBuf[i] = byte
            }
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + pathUTF8.count + 1)
        addr.sun_len = UInt8(addrLen)

        let prevUmask = Darwin.umask(0o077)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        Darwin.umask(prevUmask)

        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServerError.bindFailed(err, path)
        }

        _ = Darwin.chmod(path, 0o700)

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            Darwin.unlink(path)
            throw ServerError.listenFailed(err)
        }

        return (fd, .unixSocket(path: path))
    }

    private func acceptLoop(listenFd: Int32, wakeReadFd: Int32, doneSemaphore: DispatchSemaphore) {
        defer { doneSemaphore.signal() }

        while isRunning() {
            var fds = [
                pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFd, events: Int16(POLLIN), revents: 0),
            ]
            let ready = Darwin.poll(&fds, 2, 250)
            if !isRunning() {
                break
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                continue
            }
            if (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (fds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }
            if (fds[0].revents & Int16(POLLIN)) != 0 {
                var storage = sockaddr_storage()
                var storageLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFd = withUnsafeMutablePointer(to: &storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFd, sockPtr, &storageLen)
                    }
                }
                if clientFd < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    if !isRunning() { break }
                    continue
                }

                let handlerCopy = self.handler
                connectionQueue.async {
                    Self.serveClient(fd: clientFd, handler: handlerCopy)
                }
            }
        }
    }

    private static func serveClient(fd: Int32, handler: @Sendable (HTTPRequest) -> HTTPResponse) {
        defer { Darwin.close(fd) }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        do {
            let request = try HTTPCodec.readRequest(from: fd)
            let response = handler(request)
            try HTTPCodec.writeAll(response.serialize(), to: fd)
        } catch HTTPCodec.CodecError.eof {
            return
        } catch HTTPCodec.CodecError.payloadTooLarge {
            let resp = HTTPResponse.jsonError(
                statusCode: 413,
                message: "Request payload exceeds maximum allowed size",
                type: "payload_too_large",
                code: "payload_too_large"
            )
            _ = try? HTTPCodec.writeAll(resp.serialize(), to: fd)
        } catch HTTPCodec.CodecError.malformedRequest(let detail) {
            let resp = HTTPResponse.jsonError(
                statusCode: 400,
                message: "Malformed HTTP request: \(detail)",
                type: "invalid_request_error",
                code: "malformed_http"
            )
            _ = try? HTTPCodec.writeAll(resp.serialize(), to: fd)
        } catch {
            return
        }
    }
}
