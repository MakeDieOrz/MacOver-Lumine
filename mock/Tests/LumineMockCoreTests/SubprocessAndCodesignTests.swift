// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import LumineMockCore
import Testing

@Suite("Subprocess IPC, Exit Codes, and Ad-Hoc Codesign")
struct SubprocessAndCodesignTests {
    /// Locate the compiled `macover-lumine-mock-server` binary built by SwiftPM.
    private func mockServerBinaryURL() throws -> URL {
        // 1. Sibling of any loaded test bundle
        for bundle in Bundle.allBundles {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("macover-lumine-mock-server")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        // 2. Sibling of current test runner executable
        if let exePath = ProcessInfo.processInfo.arguments.first {
            let candidate = URL(fileURLWithPath: exePath).deletingLastPathComponent().appendingPathComponent("macover-lumine-mock-server")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        // 3. Standard SwiftPM & swiftbuild product locations under mock/.build/
        let mockRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let relativeCandidates = [
            ".build/debug/macover-lumine-mock-server",
            ".build/arm64-apple-macosx/debug/macover-lumine-mock-server",
            ".build/out/Products/Debug/macover-lumine-mock-server",
            ".build/release/macover-lumine-mock-server",
            ".build/arm64-apple-macosx/release/macover-lumine-mock-server",
            ".build/out/Products/Release/macover-lumine-mock-server",
        ]
        for rel in relativeCandidates {
            let candidate = mockRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw NSError(domain: "SubprocessAndCodesignTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "macover-lumine-mock-server executable not found in \(mockRoot.path)/.build"])
    }

    private func readSingleLine(from handle: FileHandle, timeoutSecs: TimeInterval = 5.0) -> Data {
        let fd = handle.fileDescriptor
        var buffer = Data()
        var byte: UInt8 = 0
        let deadline = Date().addingTimeInterval(timeoutSecs)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 50)
            if ready > 0 {
                let n = Darwin.read(fd, &byte, 1)
                if n == 1 {
                    buffer.append(byte)
                    if byte == 0x0A { return buffer }
                } else if n == 0 {
                    break
                }
            }
        }
        return buffer
    }

    @Test("Subprocess reads Bearer token from stdin, emits single-line handshake, never logs token, exits 0 on EOF")
    func subprocessStdinTokenHandshakeAndEOFExitZero() throws {
        let binary = try mockServerBinaryURL()
        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["--port", "0", "--reasoning", "true"]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
        }

        let secretToken = "subproc-secret-bearer-\(UUID().uuidString)"
        stdinPipe.fileHandleForWriting.write(Data("\(secretToken)\n".utf8))

        // Read strict single-line stdout JSON handshake
        let lineData = readSingleLine(from: stdoutPipe.fileHandleForReading)
        let handshake = try JSONDecoder().decode(ReadyHandshake.self, from: lineData)
        #expect(handshake.ready == true)
        #expect(handshake.protocolVersion == "1.0")
        #expect(handshake.pid == proc.processIdentifier)
        #expect(handshake.unixSocket == nil)
        let port = try #require(handshake.port)
        #expect(port > 0)

        // Verify live HTTP request succeeds with Bearer token and fails without it
        let unauth = try TestHTTPClient.sendTCP(port: UInt16(port), method: "GET", path: "/health")
        #expect(unauth.statusCode == 401)

        let health = try TestHTTPClient.sendTCP(
            port: UInt16(port),
            method: "GET",
            path: "/health",
            headers: ["Authorization": "Bearer \(secretToken)"]
        )
        #expect(health.statusCode == 200)

        // Close stdin -> immediate graceful exit 0
        try stdinPipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        // Ensure NOTHING else was printed to stdout
        let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        #expect(remainingStdout.isEmpty)

        // Ensure stderr is valid JSONL and NEVER leaks the Bearer token
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrText = try #require(String(data: stderrData, encoding: .utf8))
        #expect(!stderrText.contains(secretToken))
        let lines = stderrText.split(separator: "\n")
        #expect(lines.count >= 4)
        var events: [String] = []
        for line in lines {
            let obj = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(obj["ts"] as? String != nil)
            #expect(obj["level"] as? String != nil)
            let ev = try #require(obj["event"] as? String)
            events.append(ev)
        }
        #expect(events.contains("starting"))
        #expect(events.contains("ready"))
        #expect(events.contains("shutdown"))
    }

    @Test("Subprocess Unix Domain Socket + kqueue EVFILT_PROC NOTE_EXIT exits 0 and unlinks socket")
    func subprocessUnixSocketAndParentPidKqueueExit() throws {
        let binary = try mockServerBinaryURL()
        let (dirPath, sockPath) = TestFixtures.shortTempSocketPath(prefix: "ml-sub")
        defer { try? FileManager.default.removeItem(atPath: dirPath) }

        // Spawn a dummy sibling process to act as monitored parent PID
        let dummyParent = Process()
        dummyParent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dummyParent.arguments = ["30"]
        try dummyParent.run()
        defer {
            if dummyParent.isRunning { dummyParent.terminate() }
        }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "--unix-socket", sockPath,
            "--parent-pid", "\(dummyParent.processIdentifier)",
        ]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
            try? stdinPipe.fileHandleForWriting.close()
        }

        let token = "uds-kqueue-token"
        stdinPipe.fileHandleForWriting.write(Data("\(token)\n".utf8))

        let lineData = readSingleLine(from: stdoutPipe.fileHandleForReading)
        let handshake = try JSONDecoder().decode(ReadyHandshake.self, from: lineData)
        #expect(handshake.port == nil)
        #expect(handshake.unixSocket == sockPath)

        // Kill dummy parent while keeping stdin OPEN -> kqueue EVFILT_PROC NOTE_EXIT must shut server down cleanly!
        kill(dummyParent.processIdentifier, SIGKILL)
        dummyParent.waitUntilExit()

        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(!proc.isRunning)
        #expect(proc.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: sockPath))
    }

    @Test("Unknown CLI flag exits 2 with stderr JSONL error; --simulate-exit honors 2/3/4/5/6")
    func unknownFlagAndSimulatedExitCodes() throws {
        let binary = try mockServerBinaryURL()

        // Unknown CLI flag -> exit 2, empty stdout, JSONL error on stderr
        let unknownProc = Process()
        unknownProc.executableURL = binary
        unknownProc.arguments = ["--definitely-unknown-flag"]
        let out1 = Pipe()
        let err1 = Pipe()
        unknownProc.standardOutput = out1
        unknownProc.standardError = err1
        try unknownProc.run()
        unknownProc.waitUntilExit()

        #expect(unknownProc.terminationStatus == 2)
        #expect(out1.fileHandleForReading.readDataToEndOfFile().isEmpty)
        let errText1 = try #require(String(data: err1.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        let errObj1 = try #require(JSONSerialization.jsonObject(with: Data(errText1.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) as? [String: Any])
        #expect(errObj1["event"] as? String == "error")
        #expect(errObj1["exitCode"] as? Int == 2)

        // Simulated ML-ADR-0003 exit codes 2, 3, 4, 5, 6
        for code in [2, 3, 4, 5, 6] {
            let p = Process()
            p.executableURL = binary
            p.arguments = ["--simulate-exit", "\(code)"]
            let out = Pipe()
            let err = Pipe()
            p.standardOutput = out
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == Int32(code))
            #expect(out.fileHandleForReading.readDataToEndOfFile().isEmpty)
        }
    }

    @Test("codesign -s - --options runtime signs binary with CDHash and runs live handshake + completion")
    func codesignAdHocHardenedRuntimeSmokeExecution() throws {
        let binary = try mockServerBinaryURL()
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ml-sign-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let signedBinary = tempDir.appendingPathComponent("macover-lumine-mock-server")
        try FileManager.default.copyItem(at: binary, to: signedBinary)

        // Sign with ad-hoc + hardened runtime per ML-ADR-0004
        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["--force", "--sign", "-", "--options", "runtime", signedBinary.path]
        let signErr = Pipe()
        signProc.standardError = signErr
        try signProc.run()
        signProc.waitUntilExit()
        #expect(signProc.terminationStatus == 0)

        // Verify signature & extract CDHash
        let verifyProc = Process()
        verifyProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifyProc.arguments = ["-dvvv", signedBinary.path]
        let verifyErr = Pipe()
        verifyProc.standardError = verifyErr
        try verifyProc.run()
        verifyProc.waitUntilExit()
        #expect(verifyProc.terminationStatus == 0)
        let verifyText = try #require(String(data: verifyErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        #expect(verifyText.contains("runtime"))
        #expect(verifyText.contains("CDHash="))

        // Launch the ad-hoc runtime-signed binary and verify live handshake + chat + clean exit
        let runProc = Process()
        runProc.executableURL = signedBinary
        runProc.arguments = ["--port", "0"]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        runProc.standardInput = stdinPipe
        runProc.standardOutput = stdoutPipe
        runProc.standardError = stderrPipe
        try runProc.run()
        defer {
            if runProc.isRunning { runProc.terminate() }
        }

        let token = "signed-smoke-token"
        stdinPipe.fileHandleForWriting.write(Data("\(token)\n".utf8))
        let lineData = readSingleLine(from: stdoutPipe.fileHandleForReading)
        let handshake = try JSONDecoder().decode(ReadyHandshake.self, from: lineData)
        let port = try #require(handshake.port)

        let chat = try TestHTTPClient.sendTCP(
            port: UInt16(port),
            method: "POST",
            path: "/v1/chat/completions",
            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
            body: TestFixtures.validChatBody()
        )
        #expect(chat.statusCode == 200)

        try stdinPipe.fileHandleForWriting.close()
        runProc.waitUntilExit()
        #expect(runProc.terminationStatus == 0)
    }

    @Test("Already-exited --parent-pid (ESRCH race) exits 0 cleanly; missing stdin token exits 2")
    func deadParentPidAndMissingStdinToken() throws {
        let binary = try mockServerBinaryURL()

        // 1. Spawn a process that exits immediately so its PID is guaranteed dead (ESRCH)
        let shortLived = Process()
        shortLived.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try shortLived.run()
        shortLived.waitUntilExit()
        let deadPid = shortLived.processIdentifier

        let deadParentProc = Process()
        deadParentProc.executableURL = binary
        deadParentProc.arguments = ["--port", "0", "--parent-pid", "\(deadPid)"]
        let dpIn = Pipe()
        let dpOut = Pipe()
        let dpErr = Pipe()
        deadParentProc.standardInput = dpIn
        deadParentProc.standardOutput = dpOut
        deadParentProc.standardError = dpErr
        try deadParentProc.run()
        defer {
            if deadParentProc.isRunning { deadParentProc.terminate() }
            try? dpIn.fileHandleForWriting.close()
        }
        dpIn.fileHandleForWriting.write(Data("dead-parent-tok\n".utf8))
        let deadline = Date().addingTimeInterval(3.0)
        while deadParentProc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(!deadParentProc.isRunning)
        #expect(deadParentProc.terminationStatus == 0)

        // 2. Missing stdin token (EOF before line 1) -> exit 2 + JSONL stderr error, empty stdout
        let noTokProc = Process()
        noTokProc.executableURL = binary
        noTokProc.arguments = ["--port", "0"]
        let ntIn = Pipe()
        let ntOut = Pipe()
        let ntErr = Pipe()
        noTokProc.standardInput = ntIn
        noTokProc.standardOutput = ntOut
        noTokProc.standardError = ntErr
        try noTokProc.run()
        try ntIn.fileHandleForWriting.close()
        noTokProc.waitUntilExit()

        #expect(noTokProc.terminationStatus == 2)
        #expect(ntOut.fileHandleForReading.readDataToEndOfFile().isEmpty)
        let ntErrText = try #require(String(data: ntErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        #expect(ntErrText.contains("\"missing_stdin_token\""))
    }

    @Test("Named FIFO (mkfifo) stdin writer close delivers EOF via kqueue and exits 0 promptly")
    func namedFifoStdinEOFSucceedsPromptly() throws {
        let binary = try mockServerBinaryURL()
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ml-fifo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let inFifo = tempDir.appendingPathComponent("in.fifo").path
        let outFifo = tempDir.appendingPathComponent("out.fifo").path
        #expect(Darwin.mkfifo(inFifo, 0o600) == 0)
        #expect(Darwin.mkfifo(outFifo, 0o600) == 0)

        let shellCmd = """
        '\(binary.path)' --port 0 < '\(inFifo)' > '\(outFifo)' 2> '\(tempDir.path)/err.jsonl' &
        SPID=$!
        exec 3> '\(inFifo)'
        exec 4< '\(outFifo)'
        printf 'fifo-regression-token\\n' >&3
        IFS= read -r HS <&4
        printf '%s\\n' "$HS"
        exec 3>&-
        exec 4<&-
        wait "$SPID"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", shellCmd]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        try #require(!proc.isRunning, "Server hung on mkfifo stdin EOF")
        #expect(proc.terminationStatus == 0)

        let hsData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let hs = try JSONDecoder().decode(ReadyHandshake.self, from: hsData)
        #expect(hs.ready == true)
        #expect((hs.port ?? 0) > 0)
    }
}
