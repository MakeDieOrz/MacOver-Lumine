// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import LumineMockCore
import Testing

@Suite("HTTP Transport (TCP & Unix Domain Socket)")
struct HTTPTransportTests {
    @Test("TCP serving enforces Bearer auth, single-concurrency 409, and /reset")
    func tcpServingAuthResetAndConcurrency409() throws {
        let token = "tok-tcp-409-test"
        let deck = FixtureLoader.builtInInstantDeck()
        let config = MockSessionEngine.Configuration(
            deck: deck,
            reasoning: false,
            bearerToken: token,
            simulateDelayMs: 250
        )
        let engine = MockSessionEngine(config: config)
        let server = SocketHTTPServer(transport: .tcp(host: "127.0.0.1", port: 0)) { req in
            engine.handle(req)
        }
        let endpoint = try server.start()
        defer { server.stop() }

        guard case .tcp(_, let port) = endpoint else {
            Issue.record("Expected TCP endpoint")
            return
        }
        #expect(port > 0)

        // 401 without auth
        let unauth = try TestHTTPClient.sendTCP(port: port, method: "GET", path: "/health")
        #expect(unauth.statusCode == 401)

        // 200 /health with auth
        let authHeaders = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
        let health = try TestHTTPClient.sendTCP(port: port, method: "GET", path: "/health", headers: authHeaders)
        #expect(health.statusCode == 200)
        let healthJSON = try health.jsonObject()
        #expect(healthJSON["reasoning"] as? Bool == false)
        #expect(healthJSON["protocolVersion"] as? String == "1.0")
        let caps = try #require(healthJSON["capabilities"] as? [String: Bool])
        #expect(caps["action_only"] == true)

        // Concurrent 409 test: launch first request (holds slot 250ms), send second immediately
        let firstDone = DispatchSemaphore(value: 0)
        let firstStatusBox = LockedBox<Int>()
        DispatchQueue.global().async {
            let resp = try? TestHTTPClient.sendTCP(
                port: port,
                method: "POST",
                path: "/v1/chat/completions",
                headers: authHeaders,
                body: TestFixtures.validChatBody()
            )
            firstStatusBox.set(resp?.statusCode ?? -1)
            firstDone.signal()
        }

        Thread.sleep(forTimeInterval: 0.06)

        // /health must still respond 200 with busy == true while slot is held
        let busyHealth = try TestHTTPClient.sendTCP(port: port, method: "GET", path: "/health", headers: authHeaders)
        #expect(busyHealth.statusCode == 200)
        #expect(try busyHealth.jsonObject()["busy"] as? Bool == true)

        // Concurrent /v1/chat/completions MUST receive 409 Conflict immediately
        let conflict = try TestHTTPClient.sendTCP(
            port: port,
            method: "POST",
            path: "/v1/chat/completions",
            headers: authHeaders,
            body: TestFixtures.validChatBody()
        )
        #expect(conflict.statusCode == 409)
        let conflictJSON = try conflict.jsonObject()
        #expect(conflictJSON["detail"] as? String == "Model inference slot is busy")

        #expect(firstDone.wait(timeout: .now() + .seconds(3)) == .success)
        #expect(firstStatusBox.get() == 200)

        // POST /reset succeeds once idle
        let resetResp = try TestHTTPClient.sendTCP(port: port, method: "POST", path: "/reset", headers: authHeaders)
        #expect(resetResp.statusCode == 200)
        let resetJSON = try resetResp.jsonObject()
        #expect(resetJSON["status"] as? String == "ok")
        #expect(resetJSON["cached_turns"] as? Int == 0)
    }

    @Test("Unix Domain Socket creates 0700 dir/socket, serves reasoning mode, and unlinks on stop")
    func unixDomainSocketServingPermissionsAndCleanup() throws {
        let (dirPath, sockPath) = TestFixtures.shortTempSocketPath(prefix: "ml-uds")
        defer { try? FileManager.default.removeItem(atPath: dirPath) }

        let token = "tok-uds-secret"
        let deck = FixtureLoader.builtInReasoningDeck()
        let config = MockSessionEngine.Configuration(
            deck: deck,
            reasoning: true,
            bearerToken: token
        )
        let engine = MockSessionEngine(config: config)
        let server = SocketHTTPServer(transport: .unixSocket(path: sockPath)) { req in
            engine.handle(req)
        }
        let endpoint = try server.start()
        #expect(endpoint == .unixSocket(path: sockPath))

        // Verify 0700 permissions on created dir and socket file
        var dirStat = stat()
        #expect(Darwin.lstat(dirPath, &dirStat) == 0)
        #expect((dirStat.st_mode & 0o777) == 0o700)

        var sockStat = stat()
        #expect(Darwin.lstat(sockPath, &sockStat) == 0)
        #expect((sockStat.st_mode & S_IFMT) == S_IFSOCK)
        #expect((sockStat.st_mode & 0o777) == 0o700)

        let authHeaders = ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
        let health = try TestHTTPClient.sendUnix(socketPath: sockPath, method: "GET", path: "/health", headers: authHeaders)
        #expect(health.statusCode == 200)
        #expect(try health.jsonObject()["reasoning"] as? Bool == true)

        let chat = try TestHTTPClient.sendUnix(
            socketPath: sockPath,
            method: "POST",
            path: "/v1/chat/completions",
            headers: authHeaders,
            body: TestFixtures.validChatBody(includeReasoningContext: true)
        )
        #expect(chat.statusCode == 200)
        let chatJSON = try chat.jsonObject()
        #expect(chatJSON["reasoning_context"] != nil)

        // Stop server -> socket must be unlinked cleanly
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: sockPath))
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}
