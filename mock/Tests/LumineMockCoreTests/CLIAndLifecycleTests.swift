// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import LumineMockCore
import Testing

@Suite("CLI and Lifecycle")
struct CLIAndLifecycleTests {
    @Test("Default CLI options match ML-ADR-0002/0003 defaults")
    func defaultCLIOptions() throws {
        let opts = try CLIOptions.parse([])
        #expect(opts.transport == .tcp(host: "127.0.0.1", port: 0))
        #expect(opts.reasoning == false)
        #expect(opts.idleResetSecs == 3600)
        #expect(opts.parentPid == nil)
        #expect(opts.simulateDelayMs == 0)
        #expect(opts.simulateExit == nil)
        #expect(opts.insecureNoAuth == false)
    }

    @Test("All supported CLI flags parse correctly")
    func allCLIFlagsParsing() throws {
        let opts = try CLIOptions.parse([
            "--unix-socket", "/tmp/ml-test/s.sock",
            "--fixtures-dir", "/tmp/fixtures",
            "--reasoning", "true",
            "--idle-reset-secs", "120",
            "--parent-pid", "4242",
            "--simulate-delay-ms", "250",
            "--simulate-exit", "4",
            "--insecure-no-auth",
        ])
        #expect(opts.transport == .unixSocket(path: "/tmp/ml-test/s.sock"))
        #expect(opts.fixturesDir == "/tmp/fixtures")
        #expect(opts.reasoning == true)
        #expect(opts.idleResetSecs == 120)
        #expect(opts.parentPid == 4242)
        #expect(opts.simulateDelayMs == 250)
        #expect(opts.simulateExit == .metallibCheckFailed)
        #expect(opts.insecureNoAuth == true)
    }

    @Test("Unknown flags and invalid values are rejected")
    func unknownFlagAndInvalidValuesRejected() {
        #expect(throws: CLIOptions.ParseError.unknownFlag("--unknown-flag")) {
            _ = try CLIOptions.parse(["--unknown-flag"])
        }
        #expect(throws: CLIOptions.ParseError.self) {
            _ = try CLIOptions.parse(["--port", "70000"])
        }
        #expect(throws: CLIOptions.ParseError.self) {
            _ = try CLIOptions.parse(["--port", "8000", "--unix-socket", "/tmp/ml-a/s.sock"])
        }
        #expect(throws: CLIOptions.ParseError.self) {
            _ = try CLIOptions.parse(["--unix-socket", String(repeating: "a", count: 105)])
        }
        #expect(throws: CLIOptions.ParseError.self) {
            _ = try CLIOptions.parse(["--simulate-exit", "1"])
        }
        #expect(throws: CLIOptions.ParseError.self) {
            _ = try CLIOptions.parse(["--reasoning", "maybe"])
        }
    }

    @Test("Ready handshake emits strict single-line JSON with explicit nulls")
    func readyHandshakeEncodesExplicitNullsAndSingleLine() throws {
        let tcpHandshake = ReadyHandshake(ready: true, port: 54321, unixSocket: nil, protocolVersion: "1.0", pid: 999)
        let tcpData = try tcpHandshake.jsonLineData()
        let tcpStr = try #require(String(data: tcpData, encoding: .utf8))
        #expect(tcpStr.hasSuffix("\n"))
        #expect(tcpStr.filter { $0 == "\n" }.count == 1)
        let tcpObj = try #require(JSONSerialization.jsonObject(with: tcpData) as? [String: Any])
        #expect(tcpObj["ready"] as? Bool == true)
        #expect(tcpObj["port"] as? Int == 54321)
        #expect(tcpObj["unixSocket"] is NSNull)
        #expect(tcpObj["protocolVersion"] as? String == "1.0")
        #expect(tcpObj["pid"] as? Int == 999)

        let udsHandshake = ReadyHandshake(ready: true, port: nil, unixSocket: "/tmp/ml-x/s.sock", protocolVersion: "1.0", pid: 999)
        let udsData = try udsHandshake.jsonLineData()
        let udsObj = try #require(JSONSerialization.jsonObject(with: udsData) as? [String: Any])
        #expect(udsObj["port"] is NSNull)
        #expect(udsObj["unixSocket"] as? String == "/tmp/ml-x/s.sock")
    }

    @Test("Reads Bearer token on stdin line 1 and detects stdin EOF")
    func readBearerTokenFromPipeAndDetectEOF() throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        defer {
            Darwin.close(fds[0])
            if fds[1] >= 0 { Darwin.close(fds[1]) }
        }

        let secret = "super-secret-token-12345\n"
        _ = secret.withCString { ptr in
            Darwin.write(fds[1], ptr, strlen(ptr))
        }

        let token = try LifecycleMonitor.readBearerTokenLine(from: fds[0])
        #expect(token == "super-secret-token-12345")

        let eofSem = DispatchSemaphore(value: 0)
        let monitor = LifecycleMonitor()
        monitor.start(stdinFd: fds[0], watchStdinEOF: true, parentPid: nil, watchSignals: false) { reason in
            if reason == .stdinEOF {
                eofSem.signal()
            }
        }
        defer { monitor.stop() }

        Darwin.close(fds[1])
        fds[1] = -1
        #expect(eofSem.wait(timeout: .now() + .seconds(2)) == .success)
    }

    @Test("Pure-Swift SHA-256 matches FIPS 180-4 test vector")
    func pureSHA256KnownVector() {
        let digest = PureSHA256.hex(Data("abc".utf8))
        #expect(digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
