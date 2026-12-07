// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Reads the Bearer token from stdin line 1 (ML-ADR-0003) and watches stdin EOF,
/// optional parent PID exit via kqueue `EVFILT_PROC` / `NOTE_EXIT`, and POSIX signals.
public final class LifecycleMonitor: @unchecked Sendable {
    public enum StdinTokenError: Error, Sendable, Equatable, CustomStringConvertible {
        case eofBeforeToken
        case emptyToken
        case readError(Int32)

        public var description: String {
            switch self {
            case .eofBeforeToken:
                return "Stdin reached EOF before receiving Bearer token on line 1"
            case .emptyToken:
                return "Bearer token on stdin line 1 must not be empty"
            case .readError(let code):
                return "Failed reading Bearer token from stdin (errno=\(code))"
            }
        }
    }

    public enum ShutdownReason: String, Sendable {
        case stdinEOF = "stdin_eof"
        case parentExit = "parent_exit"
        case signal = "signal"
        case requested = "requested"
    }

    private let lock = NSLock()
    private var stopped = false
    private var kqFd: Int32 = -1
    private var wakePipeRead: Int32 = -1
    private var wakePipeWrite: Int32 = -1
    private var onShutdown: (@Sendable (ShutdownReason) -> Void)?

    public init() {}

    /// Reads line 1 from `fd` (byte-by-byte so extra bytes after `\n` aren't lost,
    /// and never echoes or logs the token). Strips trailing `\r` and `\n`.
    public static func readBearerTokenLine(from fd: Int32 = STDIN_FILENO, maxBytes: Int = 8192) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(128)
        var byte: UInt8 = 0
        var sawAnyByte = false

        while bytes.count < maxBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                sawAnyByte = true
                if byte == 0x0A { // '\n'
                    break
                }
                bytes.append(byte)
            } else if n == 0 {
                if !sawAnyByte {
                    throw StdinTokenError.eofBeforeToken
                }
                break
            } else {
                if errno == EINTR { continue }
                throw StdinTokenError.readError(errno)
            }
        }

        if bytes.last == 0x0D { // '\r'
            bytes.removeLast()
        }

        guard let raw = String(bytes: bytes, encoding: .utf8) else {
            throw StdinTokenError.emptyToken
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw StdinTokenError.emptyToken
        }
        return token
    }

    /// Starts asynchronous monitoring of:
    /// 1. `stdinFd` EOF (primary orphan prevention per ML-ADR-0003)
    /// 2. Optional `parentPid` via `kqueue` `EVFILT_PROC` + `NOTE_EXIT` (with `getppid() == 1` & `ESRCH` race handling)
    /// 3. Optional POSIX SIGTERM/SIGINT via `kqueue` `EVFILT_SIGNAL`
    public func start(
        stdinFd: Int32 = STDIN_FILENO,
        watchStdinEOF: Bool = true,
        parentPid: Int32? = nil,
        watchSignals: Bool = true,
        onShutdown: @escaping @Sendable (ShutdownReason) -> Void
    ) {
        lock.lock()
        self.onShutdown = onShutdown
        self.stopped = false

        // Create a self-pipe so `stop()` can wake the kqueue watcher immediately.
        var pipeFds: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFds) == 0 {
            self.wakePipeRead = pipeFds[0]
            self.wakePipeWrite = pipeFds[1]
            _ = fcntl(pipeFds[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(pipeFds[1], F_SETFL, O_NONBLOCK)
        }
        lock.unlock()

        // Race check BEFORE kqueue registration:
        // If parent already exited and we were reparented to PID 1 (launchd), or PID no longer exists.
        if let pid = parentPid {
            if pid != 1 && Darwin.getppid() == 1 {
                triggerShutdown(.parentExit)
                return
            }
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH {
                triggerShutdown(.parentExit)
                return
            }
        }

        if watchStdinEOF {
            startStdinEOFThread(stdinFd: stdinFd)
        }

        if parentPid != nil || watchSignals {
            startKqueueWatcher(parentPid: parentPid, watchSignals: watchSignals)
        }
    }

    public func stop() {
        lock.lock()
        stopped = true
        let writeFd = wakePipeWrite
        let readFd = wakePipeRead
        let kq = kqFd
        wakePipeWrite = -1
        wakePipeRead = -1
        kqFd = -1
        onShutdown = nil
        lock.unlock()

        if writeFd >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(writeFd, &byte, 1)
            Darwin.close(writeFd)
        }
        if readFd >= 0 {
            Darwin.close(readFd)
        }
        if kq >= 0 {
            Darwin.close(kq)
        }
    }

    private func triggerShutdown(_ reason: ShutdownReason) {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        let callback = onShutdown
        onShutdown = nil
        lock.unlock()
        callback?(reason)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func startStdinEOFThread(stdinFd: Int32) {
        let monitor = self
        let thread = Thread {
            var buf = [UInt8](repeating: 0, count: 256)
            while !monitor.isStopped() {
                var pfd = pollfd(fd: stdinFd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 100)
                if monitor.isStopped() {
                    return
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    monitor.triggerShutdown(.stdinEOF)
                    return
                }
                if ready == 0 {
                    continue
                }
                if (pfd.revents & Int16(POLLNVAL)) != 0 {
                    monitor.triggerShutdown(.stdinEOF)
                    return
                }
                if (pfd.revents & Int16(POLLIN)) != 0 {
                    let n = Darwin.read(stdinFd, &buf, buf.count)
                    if n == 0 {
                        monitor.triggerShutdown(.stdinEOF)
                        return
                    }
                    if n < 0 && errno != EINTR && errno != EAGAIN {
                        monitor.triggerShutdown(.stdinEOF)
                        return
                    }
                } else if (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                    monitor.triggerShutdown(.stdinEOF)
                    return
                }
            }
        }
        thread.name = "lumine.mock.stdin-eof"
        thread.start()
    }

    private func startKqueueWatcher(parentPid: Int32?, watchSignals: Bool) {
        let kq = Darwin.kqueue()
        guard kq >= 0 else { return }

        lock.lock()
        if stopped {
            lock.unlock()
            Darwin.close(kq)
            return
        }
        self.kqFd = kq
        let wakeRead = self.wakePipeRead
        lock.unlock()

        var changes: [kevent64_s] = []

        if wakeRead >= 0 {
            changes.append(kevent64_s(
                ident: UInt64(wakeRead),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: 0,
                data: 0,
                udata: 0,
                ext: (0, 0)
            ))
        }

        if watchSignals {
            Darwin.signal(SIGTERM, SIG_IGN)
            Darwin.signal(SIGINT, SIG_IGN)
            changes.append(kevent64_s(
                ident: UInt64(SIGTERM),
                filter: Int16(EVFILT_SIGNAL),
                flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: 0,
                data: 0,
                udata: 0,
                ext: (0, 0)
            ))
            changes.append(kevent64_s(
                ident: UInt64(SIGINT),
                filter: Int16(EVFILT_SIGNAL),
                flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: 0,
                data: 0,
                udata: 0,
                ext: (0, 0)
            ))
        }

        // Register wake pipe + signals first.
        if !changes.isEmpty {
            _ = changes.withUnsafeBufferPointer { buf in
                Darwin.kevent64(kq, buf.baseAddress, Int32(buf.count), nil, 0, 0, nil)
            }
        }

        // Register parent PID EVFILT_PROC separately so we can inspect ESRCH cleanly.
        if let pid = parentPid {
            var procEv = kevent64_s(
                ident: UInt64(pid),
                filter: Int16(EVFILT_PROC),
                flags: UInt16(EV_ADD | EV_ONESHOT),
                fflags: UInt32(NOTE_EXIT),
                data: 0,
                udata: 0,
                ext: (0, 0)
            )
            let regResult = Darwin.kevent64(kq, &procEv, 1, nil, 0, 0, nil)
            if regResult == -1 && errno == ESRCH {
                triggerShutdown(.parentExit)
                return
            }
            // Post-registration reparent check to close the window between fork and kevent registration.
            if pid != 1 && Darwin.getppid() == 1 {
                triggerShutdown(.parentExit)
                return
            }
        }

        let monitor = self
        let thread = Thread {
            var events = [kevent64_s](repeating: kevent64_s(), count: 4)
            while !monitor.isStopped() {
                let n = events.withUnsafeMutableBufferPointer { buf in
                    Darwin.kevent64(kq, nil, 0, buf.baseAddress, Int32(buf.count), 0, nil)
                }
                if monitor.isStopped() {
                    return
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                for idx in 0..<Int(n) {
                    let ev = events[idx]
                    if ev.filter == Int16(EVFILT_PROC) && (ev.fflags & UInt32(NOTE_EXIT)) != 0 {
                        monitor.triggerShutdown(.parentExit)
                        return
                    }
                    if ev.filter == Int16(EVFILT_SIGNAL) {
                        monitor.triggerShutdown(.signal)
                        return
                    }
                    if ev.filter == Int16(EVFILT_READ) && wakeRead >= 0 && Int32(ev.ident) == wakeRead {
                        return
                    }
                }
            }
        }
        thread.name = "lumine.mock.kqueue-watcher"
        thread.start()
    }

    /// Returns true if `fd` is a FIFO pipe or socket (where EOF reliably indicates parent exit),
    /// false for character devices like `/dev/null` or interactive TTYs.
    public static func isPipeOrSocket(_ fd: Int32) -> Bool {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return false }
        let kind = st.st_mode & S_IFMT
        return kind == S_IFIFO || kind == S_IFSOCK
    }
}
