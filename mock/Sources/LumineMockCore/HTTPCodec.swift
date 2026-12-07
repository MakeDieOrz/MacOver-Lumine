// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Darwin
import Foundation

/// Parsed HTTP/1.1 request.
public struct HTTPRequest: Sendable, Equatable {
    public let method: String
    public let rawTarget: String
    public let path: String
    public let version: String
    /// Lowercased header names -> header values.
    public let headers: [String: String]
    public let body: Data

    public init(
        method: String,
        rawTarget: String,
        path: String,
        version: String = "HTTP/1.1",
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.rawTarget = rawTarget
        self.path = path
        self.version = version
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// HTTP/1.1 response ready to serialize over a POSIX socket.
public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [(String, String)]
    public let body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String? = nil,
        headers: [(String, String)] = [],
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase ?? Self.defaultReasonPhrase(for: statusCode)
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        lhs.statusCode == rhs.statusCode
            && lhs.reasonPhrase == rhs.reasonPhrase
            && lhs.body == rhs.body
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public static func json(statusCode: Int = 200, body: Data, extraHeaders: [(String, String)] = []) -> HTTPResponse {
        var hdrs: [(String, String)] = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
        ]
        hdrs.append(contentsOf: extraHeaders)
        return HTTPResponse(statusCode: statusCode, headers: hdrs, body: body)
    }

    public static func jsonError(
        statusCode: Int,
        message: String,
        type: String,
        code: String
    ) -> HTTPResponse {
        let payload: [String: Any] = [
            "detail": message,
            "error": [
                "message": message,
                "type": type,
                "code": code,
            ],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        return HTTPResponse.json(statusCode: statusCode, body: data)
    }

    public func serialize() -> Data {
        var headerText = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\n"
        var hasContentLength = false
        var hasConnection = false
        for (k, v) in headers {
            let lower = k.lowercased()
            if lower == "content-length" { hasContentLength = true }
            if lower == "connection" { hasConnection = true }
            headerText += "\(k): \(v)\r\n"
        }
        if !hasContentLength {
            headerText += "Content-Length: \(body.count)\r\n"
        }
        if !hasConnection {
            headerText += "Connection: close\r\n"
        }
        headerText += "\r\n"

        var out = Data(headerText.utf8)
        out.append(body)
        return out
    }

    public static func defaultReasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "Error"
        }
    }
}

/// Pure-Swift HTTP/1.1 socket reader & writer (handles split packets, chunked encoding, Expect: 100-continue).
public enum HTTPCodec {
    public static let maxHeaderBytes: Int = 64 * 1024
    public static let maxBodyBytes: Int = 32 * 1024 * 1024 // 32 MiB for high-res base64 frames

    public enum CodecError: Error, Sendable, Equatable {
        case eof
        case malformedRequest(String)
        case payloadTooLarge
        case ioError(Int32)
    }

    public static func readRequest(from fd: Int32) throws -> HTTPRequest {
        var buffer = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // "\r\n\r\n"
        var chunk = [UInt8](repeating: 0, count: 16384)
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw CodecError.ioError(errno)
            }
            if n == 0 {
                if buffer.isEmpty { throw CodecError.eof }
                throw CodecError.malformedRequest("Connection closed before HTTP headers completed")
            }
            buffer.append(chunk, count: n)
            if let range = buffer.range(of: delimiter) {
                headerEndRange = range
                break
            }
            if buffer.count > maxHeaderBytes {
                throw CodecError.payloadTooLarge
            }
        }

        guard let headerEnd = headerEndRange else {
            throw CodecError.malformedRequest("Missing header terminator")
        }

        let headerData = buffer[..<headerEnd.lowerBound]
        var bodyBuffer = Data(buffer[headerEnd.upperBound...])

        guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            throw CodecError.malformedRequest("Invalid header encoding")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw CodecError.malformedRequest("Empty request line")
        }

        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 2 else {
            throw CodecError.malformedRequest("Malformed request line: \(requestLine)")
        }

        let method = String(requestParts[0]).uppercased()
        let rawTarget = String(requestParts[1])
        let version = requestParts.count >= 3 ? String(requestParts[2]) : "HTTP/1.1"
        let path: String
        if let qIdx = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[..<qIdx])
        } else {
            path = rawTarget
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else {
                throw CodecError.malformedRequest("Malformed header line")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key], !existing.isEmpty {
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }

        // Honor Expect: 100-continue (used by curl for POST bodies > 1 KiB)
        if let expect = headers["expect"], expect.lowercased().contains("100-continue") {
            let cont = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
            try writeAll(cont, to: fd)
        }

        let finalBody: Data
        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            finalBody = try readChunkedBody(fd: fd, initial: bodyBuffer)
        } else if let clStr = headers["content-length"] {
            guard let contentLength = Int(clStr.trimmingCharacters(in: .whitespaces)), contentLength >= 0 else {
                throw CodecError.malformedRequest("Invalid Content-Length: \(clStr)")
            }
            if contentLength > maxBodyBytes {
                throw CodecError.payloadTooLarge
            }
            while bodyBuffer.count < contentLength {
                let remaining = contentLength - bodyBuffer.count
                let toRead = min(chunk.count, remaining)
                let n = Darwin.recv(fd, &chunk, toRead, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CodecError.ioError(errno)
                }
                if n == 0 {
                    throw CodecError.malformedRequest("Unexpected EOF while reading body")
                }
                bodyBuffer.append(chunk, count: n)
            }
            finalBody = Data(bodyBuffer.prefix(contentLength))
        } else {
            finalBody = Data()
        }

        return HTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: path,
            version: version,
            headers: headers,
            body: finalBody
        )
    }

    private static func readChunkedBody(fd: Int32, initial: Data) throws -> Data {
        var raw = initial
        var decoded = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        let crlf = Data([0x0D, 0x0A])

        func ensureBytes(_ minCount: Int) throws {
            while raw.count < minCount {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CodecError.ioError(errno)
                }
                if n == 0 {
                    throw CodecError.malformedRequest("Unexpected EOF in chunked body")
                }
                raw.append(buf, count: n)
                if decoded.count + raw.count > maxBodyBytes + 65536 {
                    throw CodecError.payloadTooLarge
                }
            }
        }

        while true {
            var lineRange = raw.range(of: crlf)
            while lineRange == nil {
                try ensureBytes(raw.count + 1)
                lineRange = raw.range(of: crlf)
            }
            guard let lr = lineRange else {
                throw CodecError.malformedRequest("Invalid chunk size line")
            }
            let sizeLineData = raw[..<lr.lowerBound]
            raw.removeSubrange(..<lr.upperBound)

            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                throw CodecError.malformedRequest("Non-ASCII chunk size")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16), chunkSize >= 0 else {
                throw CodecError.malformedRequest("Invalid chunk size '\(sizeLine)'")
            }
            if chunkSize == 0 {
                return decoded
            }
            if decoded.count + chunkSize > maxBodyBytes {
                throw CodecError.payloadTooLarge
            }
            try ensureBytes(chunkSize + 2)
            decoded.append(raw.prefix(chunkSize))
            raw.removeFirst(chunkSize)
            if raw.prefix(2) == crlf {
                raw.removeFirst(2)
            } else {
                throw CodecError.malformedRequest("Missing CRLF after chunk payload")
            }
        }
    }

    public static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.send(fd, base.advanced(by: written), rawBuf.count - written, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CodecError.ioError(errno)
                }
                if n == 0 {
                    throw CodecError.eof
                }
                written += n
            }
        }
    }
}
