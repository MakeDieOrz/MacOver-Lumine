import Darwin
import Foundation

/// Thread-safe line accumulator for child process stdout/stderr draining.
final class PipeLineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collectedLines: [String] = []
    private var signaledFirst = false
    private let firstLineSem = DispatchSemaphore(value: 0)
    private let eofSem = DispatchSemaphore(value: 0)

    func startReading(handle: FileHandle, skipEmpty: Bool) {
        let fd = handle.fileDescriptor
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            var raw = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &raw, raw.count)
                if n > 0 {
                    buffer.append(contentsOf: raw[0..<n])
                    while let nlIndex = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer[..<nlIndex]
                        buffer.removeSubrange(...nlIndex)
                        var line = String(data: lineData, encoding: .utf8) ?? ""
                        if line.hasSuffix("\r") {
                            line.removeLast()
                        }
                        if skipEmpty && line.isEmpty {
                            continue
                        }
                        self.append(line)
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if !buffer.isEmpty {
                var tail = String(data: buffer, encoding: .utf8) ?? ""
                if tail.hasSuffix("\r") { tail.removeLast() }
                if !(skipEmpty && tail.isEmpty) {
                    self.append(tail)
                }
            }
            self.signalFirstIfNeeded()
            self.eofSem.signal()
            withExtendedLifetime(handle) {}
        }
    }

    private func append(_ line: String) {
        lock.lock()
        collectedLines.append(line)
        let shouldSignal = !signaledFirst
        if shouldSignal { signaledFirst = true }
        lock.unlock()
        if shouldSignal {
            firstLineSem.signal()
        }
    }

    private func signalFirstIfNeeded() {
        lock.lock()
        let shouldSignal = !signaledFirst
        if shouldSignal { signaledFirst = true }
        lock.unlock()
        if shouldSignal {
            firstLineSem.signal()
        }
    }

    func waitForFirstLine(timeoutSeconds: Double) -> Bool {
        return firstLineSem.wait(timeout: .now() + timeoutSeconds) == .success
    }

    func waitForEOF(timeoutSeconds: Double) {
        _ = eofSem.wait(timeout: .now() + timeoutSeconds)
    }

    func lines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return collectedLines
    }
}

public final class ManagedServerProcess: @unchecked Sendable {
    public let process: Process
    public let handshake: JSONValue
    public let token: String
    private let stdinPipe: Pipe
    private let stdoutCollector: PipeLineCollector
    private let stderrCollector: PipeLineCollector
    private var stdinClosed = false

    init(
        process: Process,
        handshake: JSONValue,
        token: String,
        stdinPipe: Pipe,
        stdoutCollector: PipeLineCollector,
        stderrCollector: PipeLineCollector
    ) {
        self.process = process
        self.handshake = handshake
        self.token = token
        self.stdinPipe = stdinPipe
        self.stdoutCollector = stdoutCollector
        self.stderrCollector = stderrCollector
    }

    public static func spawnAndHandshake(
        binaryPath: String,
        arguments: [String],
        token: String,
        handshakeSchema: JSONValue,
        timeoutSeconds: Double = 10.0
    ) throws -> ManagedServerProcess {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = arguments

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let outCollector = PipeLineCollector()
        let errCollector = PipeLineCollector()
        outCollector.startReading(handle: stdoutPipe.fileHandleForReading, skipEmpty: false)
        errCollector.startReading(handle: stderrPipe.fileHandleForReading, skipEmpty: true)

        try proc.run()

        // Deliver Bearer token on stdin line 1 ONLY; keep stdin open!
        let tokenBytes = Data("\(token)\n".utf8)
        try stdinPipe.fileHandleForWriting.write(contentsOf: tokenBytes)

        guard outCollector.waitForFirstLine(timeoutSeconds: timeoutSeconds) else {
            proc.terminate()
            _ = waitWithTimeout(proc, seconds: 2.0)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            throw ConformanceError("Timed out waiting for stdout ready handshake. stderr=\(errCollector.lines().suffix(10))")
        }

        let lines = outCollector.lines()
        guard let firstLine = lines.first, !firstLine.isEmpty else {
            _ = waitWithTimeout(proc, seconds: 3.0)
            let code = proc.isRunning ? -1 : proc.terminationStatus
            throw ConformanceError("Server exited (\(code)) without stdout handshake. stderr=\(errCollector.lines())")
        }

        let handshake: JSONValue
        do {
            handshake = try JSONValue.parse(string: firstLine)
        } catch {
            proc.terminate()
            throw ConformanceError("Invalid JSON on stdout handshake line '\(firstLine)': \(error)")
        }

        let errs = JSONSchemaValidator.validate(handshake, against: handshakeSchema)
        if !errs.isEmpty {
            proc.terminate()
            throw ConformanceError("stdout handshake failed schema:\n  - " + errs.joined(separator: "\n  - "))
        }

        guard let pid = handshake["pid"]?.intValue, pid == Int(proc.processIdentifier) else {
            proc.terminate()
            throw ConformanceError("Handshake pid \(String(describing: handshake["pid"])) != process pid \(proc.processIdentifier)")
        }
        guard let proto = handshake["protocolVersion"]?.stringValue,
              proto.split(separator: ".").first == "1"
        else {
            proc.terminate()
            throw ConformanceError("Expected protocolVersion major 1, got \(String(describing: handshake["protocolVersion"]))")
        }

        return ManagedServerProcess(
            process: proc,
            handshake: handshake,
            token: token,
            stdinPipe: stdinPipe,
            stdoutCollector: outCollector,
            stderrCollector: errCollector
        )
    }

    public func closeStdinAndWait(timeoutSeconds: Double = 5.0) throws -> (exitCode: Int32, stdoutLines: [String], stderrLines: [String]) {
        if !stdinClosed {
            stdinClosed = true
            try? stdinPipe.fileHandleForWriting.close()
        }
        let exited = Self.waitWithTimeout(process, seconds: timeoutSeconds)
        if !exited {
            process.terminate()
            if !Self.waitWithTimeout(process, seconds: 2.0) {
                kill(process.processIdentifier, SIGKILL)
            }
            throw ConformanceError("Server failed to exit within \(timeoutSeconds)s after stdin EOF")
        }
        stdoutCollector.waitForEOF(timeoutSeconds: 2.0)
        stderrCollector.waitForEOF(timeoutSeconds: 2.0)
        return (process.terminationStatus, stdoutCollector.lines(), stderrCollector.lines())
    }

    public func forceTerminateIfRunning() {
        if !stdinClosed {
            stdinClosed = true
            try? stdinPipe.fileHandleForWriting.close()
        }
        if process.isRunning {
            process.terminate()
            if !Self.waitWithTimeout(process, seconds: 2.0) {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    static func waitWithTimeout(_ process: Process, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return !process.isRunning
    }
}

public enum TempSocketHelper {
    /// Creates a short 0700 directory under `/tmp/ml-sock-XXXXXXXX` so `<dir>/s.sock` stays well under macOS's 104-byte `sun_path` limit.
    public static func makeShortSocketPath() throws -> (dirURL: URL, socketPath: String) {
        let suffix = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
        let dirURL = URL(fileURLWithPath: "/tmp/ml-sock-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(dirURL.path, 0o700)
        let sockPath = dirURL.appendingPathComponent("s.sock").path
        guard sockPath.utf8.count < 100 else {
            throw ConformanceError("Unix socket path too long for macOS sun_path: \(sockPath)")
        }
        return (dirURL, sockPath)
    }

    public static func randomBearerToken(prefix: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&bytes, bytes.count)
        return prefix + bytes.map { String(format: "%02x", $0) }.joined()
    }
}
