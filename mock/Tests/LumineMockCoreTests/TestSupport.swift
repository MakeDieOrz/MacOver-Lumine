// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation
import LumineMockCore

/// Minimal Darwin-socket HTTP/1.1 test client supporting both TCP (127.0.0.1) and Unix Domain Sockets.
enum TestHTTPClient {
    struct RawResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data

        func jsonObject() throws -> [String: Any] {
            let obj = try JSONSerialization.jsonObject(with: body, options: [])
            guard let dict = obj as? [String: Any] else {
                throw NSError(domain: "TestHTTPClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected JSON object"])
            }
            return dict
        }
    }

    static func sendTCP(
        port: UInt16,
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) throws -> RawResponse {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else {
            throw NSError(domain: "TestHTTPClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "TCP connect failed (errno=\(errno))"])
        }
        return try exchange(fd: fd, host: "127.0.0.1:\(port)", method: method, path: path, headers: headers, body: body)
    }

    static func sendUnix(
        socketPath: String,
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) throws -> RawResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in utf8.enumerated() where i < raw.count - 1 {
                raw[i] = b
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            throw NSError(domain: "TestHTTPClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unix connect failed for \(socketPath) (errno=\(errno))"])
        }
        return try exchange(fd: fd, host: "localhost", method: method, path: path, headers: headers, body: body)
    }

    private static func exchange(
        fd: Int32,
        host: String,
        method: String,
        path: String,
        headers: [String: String],
        body: Data
    ) throws -> RawResponse {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var reqText = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n"
        if !body.isEmpty {
            reqText += "Content-Length: \(body.count)\r\n"
        }
        for (k, v) in headers {
            reqText += "\(k): \(v)\r\n"
        }
        reqText += "\r\n"

        var reqData = Data(reqText.utf8)
        reqData.append(body)
        try HTTPCodec.writeAll(reqData, to: fd)

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: "TestHTTPClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "recv failed (errno=\(errno))"])
            }
            if n == 0 { break }
            raw.append(buf, count: n)
        }

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = raw.range(of: sep),
              let headerStr = String(data: raw[..<range.lowerBound], encoding: .utf8)
        else {
            throw NSError(domain: "TestHTTPClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "Malformed HTTP response"])
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        let statusParts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: true)
        guard statusParts.count >= 2, let code = Int(statusParts[1]) else {
            throw NSError(domain: "TestHTTPClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "Malformed status line"])
        }

        var respHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            respHeaders[k] = v
        }

        return RawResponse(statusCode: code, headers: respHeaders, body: Data(raw[range.upperBound...]))
    }
}

/// Shared SASH test request builder.
enum TestFixtures {
    /// 1x1 transparent PNG base64 (68 bytes decoded).
    static let samplePNGDataURL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="

    static func validChatBody(
        systemPrompt: String = "You are a deterministic test agent.\n<instruction>Walk forward</instruction>",
        imageURL: String = samplePNGDataURL,
        actionOnly: Bool? = nil,
        includeReasoningContext: Bool? = nil
    ) -> Data {
        var payload: [String: Any] = [
            "model": "macover-lumine-mock",
            "messages": [
                [
                    "role": "system",
                    "content": systemPrompt,
                ],
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "image_url",
                            "image_url": ["url": imageURL],
                        ],
                    ],
                ],
            ],
        ]
        if let actionOnly {
            payload["action_only"] = actionOnly
        }
        if let includeReasoningContext {
            payload["include_reasoning_context"] = includeReasoningContext
        }
        return try! JSONSerialization.data(withJSONObject: payload, options: [])
    }

    static func shortTempSocketPath(prefix: String = "ml") -> (dir: String, socket: String) {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let dir = "/tmp/\(prefix)-\(suffix)"
        return (dir, "\(dir)/s.sock")
    }
}
