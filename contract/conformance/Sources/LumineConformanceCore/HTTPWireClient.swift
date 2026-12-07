import Darwin
import Foundation

public struct HTTPWireResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let bodyData: Data
    public let json: JSONValue?

    public var bodyString: String {
        String(data: bodyData, encoding: .utf8) ?? "<\(bodyData.count) binary bytes>"
    }
}

public enum AuthOverride: Sendable {
    case defaultToken
    case none
    case rawHeader(String)
}

public enum WireTransport: Sendable {
    case tcp(host: String, port: Int, basePath: String)
    case https(baseURL: URL)
    case unixSocket(path: String)
}

/// Zero-dependency HTTP/1.1 client over POSIX TCP sockets, POSIX Unix Domain Sockets, or HTTPS URLSession.
public struct HTTPWireClient: Sendable {
    public let transport: WireTransport
    public let token: String?
    public let timeoutSeconds: Double

    public init(transport: WireTransport, token: String? = nil, timeoutSeconds: Double = 15.0) {
        self.transport = transport
        self.token = token
        self.timeoutSeconds = timeoutSeconds
    }

    public static func fromBaseURL(_ baseURLString: String, token: String? = nil, timeoutSeconds: Double = 15.0) throws -> HTTPWireClient {
        guard let url = URL(string: baseURLString), let scheme = url.scheme?.lowercased(), let host = url.host else {
            throw ConformanceError("Invalid --base-url: \(baseURLString)")
        }
        if scheme == "https" {
            return HTTPWireClient(transport: .https(baseURL: url), token: token, timeoutSeconds: timeoutSeconds)
        }
        guard scheme == "http" else {
            throw ConformanceError("Unsupported URL scheme '\(scheme)' in \(baseURLString)")
        }
        let port = url.port ?? 80
        let basePath = url.path == "/" ? "" : url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedBase = basePath.isEmpty ? "" : "/\(basePath)"
        return HTTPWireClient(transport: .tcp(host: host, port: port, basePath: normalizedBase), token: token, timeoutSeconds: timeoutSeconds)
    }

    public func request(
        method: String,
        path: String,
        body: JSONValue? = nil,
        auth: AuthOverride = .defaultToken
    ) throws -> HTTPWireResponse {
        var headers: [(String, String)] = [
            ("Accept", "application/json"),
            ("Connection", "close"),
        ]
        let payloadData: Data?
        if let body = body {
            let encoded = try body.toJSONData(sortedKeys: false)
            payloadData = encoded
            headers.append(("Content-Type", "application/json"))
            headers.append(("Content-Length", String(encoded.count)))
        } else {
            payloadData = nil
            if method == "POST" || method == "PUT" || method == "PATCH" {
                headers.append(("Content-Length", "0"))
            }
        }

        switch auth {
        case .defaultToken:
            if let token = token {
                headers.append(("Authorization", "Bearer \(token)"))
            }
        case .none:
            break
        case .rawHeader(let value):
            headers.append(("Authorization", value))
        }

        switch transport {
        case .https(let baseURL):
            return try performHTTPS(baseURL: baseURL, method: method, path: path, headers: headers, body: payloadData)
        case .tcp(let host, let port, let basePath):
            let fd = try connectTCP(host: host, port: port)
            defer { Darwin.close(fd) }
            let fullPath = basePath + path
            return try performPOSIXHTTP(fd: fd, hostHeader: "\(host):\(port)", method: method, path: fullPath, headers: headers, body: payloadData)
        case .unixSocket(let socketPath):
            let fd = try connectUnixSocket(path: socketPath)
            defer { Darwin.close(fd) }
            return try performPOSIXHTTP(fd: fd, hostHeader: "localhost", method: method, path: path, headers: headers, body: payloadData)
        }
    }

    private func configureSocket(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let sec = Int(timeoutSeconds)
        let usec = Int32((timeoutSeconds - Double(sec)) * 1_000_000.0)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func connectTCP(host: String, port: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var res: UnsafeMutablePointer<addrinfo>?
        let rc = Darwin.getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let firstAddr = res else {
            let msg = String(cString: gai_strerror(rc))
            throw ConformanceError("getaddrinfo(\(host):\(port)) failed: \(msg)")
        }
        defer { Darwin.freeaddrinfo(firstAddr) }

        var lastErrno: Int32 = 0
        var curr: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let info = curr {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                configureSocket(fd)
                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return fd
                }
                lastErrno = errno
                Darwin.close(fd)
            } else {
                lastErrno = errno
            }
            curr = info.pointee.ai_next
        }
        throw ConformanceError("TCP connect to \(host):\(port) failed: \(String(cString: strerror(lastErrno)))")
    }

    private func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ConformanceError("socket(AF_UNIX) failed: \(String(cString: strerror(errno)))")
        }
        configureSocket(fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            throw ConformanceError("Unix socket path exceeds \(maxLen - 1)-byte limit: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.copyBytes(from: pathBytes)
            rawBuf[pathBytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ConformanceError("Unix connect to \(path) failed: \(String(cString: strerror(err)))")
        }
        return fd
    }

    private func sendAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let n = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw ConformanceError("Socket send failed: \(String(cString: strerror(errno)))")
                }
            }
        }
    }

    private func recvChunk(fd: Int32, maxBytes: Int = 8192) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.recv(fd, &buffer, maxBytes, 0)
            if n > 0 {
                return Data(buffer[0..<n])
            } else if n == 0 {
                return Data()
            } else if errno == EINTR {
                continue
            } else {
                throw ConformanceError("Socket recv failed: \(String(cString: strerror(errno)))")
            }
        }
    }

    private func performPOSIXHTTP(
        fd: Int32,
        hostHeader: String,
        method: String,
        path: String,
        headers: [(String, String)],
        body: Data?
    ) throws -> HTTPWireResponse {
        var reqHead = "\(method) \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\n"
        for (k, v) in headers {
            reqHead += "\(k): \(v)\r\n"
        }
        reqHead += "\r\n"
        var wireData = Data(reqHead.utf8)
        if let body = body {
            wireData.append(body)
        }
        try sendAll(fd: fd, data: wireData)

        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var rawBuffer = Data()
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let chunk = try recvChunk(fd: fd)
            if chunk.isEmpty {
                break
            }
            rawBuffer.append(chunk)
            headerEndRange = rawBuffer.range(of: delimiter)
        }

        guard let splitRange = headerEndRange else {
            throw ConformanceError("Incomplete HTTP response headers (\(rawBuffer.count) bytes received)")
        }

        let headerData = rawBuffer[..<splitRange.lowerBound]
        var bodyBuffer = Data(rawBuffer[splitRange.upperBound...])

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw ConformanceError("Invalid UTF-8 in HTTP response headers")
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw ConformanceError("Missing HTTP status line")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw ConformanceError("Malformed HTTP status line: '\(statusLine)'")
        }

        var respHeaders: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                respHeaders[k] = v
            }
        }

        let finalBody: Data
        if let te = respHeaders["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            while !isChunkedBodyComplete(bodyBuffer) {
                let chunk = try recvChunk(fd: fd)
                if chunk.isEmpty { break }
                bodyBuffer.append(chunk)
            }
            finalBody = try decodeChunked(bodyBuffer)
        } else if let clStr = respHeaders["content-length"], let expectedLen = Int(clStr) {
            while bodyBuffer.count < expectedLen {
                let chunk = try recvChunk(fd: fd)
                if chunk.isEmpty { break }
                bodyBuffer.append(chunk)
            }
            if bodyBuffer.count > expectedLen {
                finalBody = Data(bodyBuffer.prefix(expectedLen))
            } else {
                finalBody = bodyBuffer
            }
        } else {
            while true {
                let chunk = try recvChunk(fd: fd)
                if chunk.isEmpty { break }
                bodyBuffer.append(chunk)
            }
            finalBody = bodyBuffer
        }

        let parsedJSON: JSONValue? = finalBody.isEmpty ? nil : (try? JSONValue.parse(data: finalBody))
        return HTTPWireResponse(statusCode: statusCode, headers: respHeaders, bodyData: finalBody, json: parsedJSON)
    }

    private func isChunkedBodyComplete(_ data: Data) -> Bool {
        return data.range(of: Data("0\r\n\r\n".utf8)) != nil
    }

    private func decodeChunked(_ data: Data) throws -> Data {
        let crlf = Data([0x0D, 0x0A])
        var offset = data.startIndex
        var out = Data()
        while offset < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: offset..<data.endIndex) else {
                throw ConformanceError("Malformed chunked HTTP body: missing chunk size CRLF")
            }
            let sizeLine = String(data: data[offset..<lineEnd.lowerBound], encoding: .utf8) ?? ""
            let hexPart = sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16) else {
                throw ConformanceError("Invalid hex chunk size '\(sizeLine)'")
            }
            offset = lineEnd.upperBound
            if chunkSize == 0 {
                break
            }
            guard let chunkEnd = data.index(offset, offsetBy: chunkSize, limitedBy: data.endIndex) else {
                throw ConformanceError("Truncated chunked HTTP body")
            }
            out.append(data[offset..<chunkEnd])
            offset = chunkEnd
            if let trailingCRLF = data.range(of: crlf, in: offset..<data.endIndex), trailingCRLF.lowerBound == offset {
                offset = trailingCRLF.upperBound
            }
        }
        return out
    }

    private final class URLSessionBox: @unchecked Sendable {
        var result: Result<(Data, URLResponse), Error>?
    }

    private func performHTTPS(
        baseURL: URL,
        method: String,
        path: String,
        headers: [(String, String)],
        body: Data?
    ) throws -> HTTPWireResponse {
        let cleanBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let targetURL = URL(string: cleanBase + path) else {
            throw ConformanceError("Failed to construct HTTPS URL for path \(path)")
        }
        var req = URLRequest(url: targetURL, timeoutInterval: timeoutSeconds)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers where k.lowercased() != "connection" && k.lowercased() != "content-length" {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let sem = DispatchSemaphore(value: 0)
        let box = URLSessionBox()
        let task = URLSession.shared.dataTask(with: req) { data, response, error in
            if let error = error {
                box.result = .failure(error)
            } else if let data = data, let response = response {
                box.result = .success((data, response))
            } else {
                box.result = .failure(ConformanceError("Empty URLSession result"))
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            task.cancel()
            throw ConformanceError("HTTPS request timed out: \(method) \(path)")
        }
        switch box.result {
        case .success(let (data, response)):
            guard let httpResp = response as? HTTPURLResponse else {
                throw ConformanceError("Non-HTTP URLResponse")
            }
            var respHeaders: [String: String] = [:]
            for (k, v) in httpResp.allHeaderFields {
                respHeaders[String(describing: k).lowercased()] = String(describing: v)
            }
            let parsedJSON: JSONValue? = data.isEmpty ? nil : (try? JSONValue.parse(data: data))
            return HTTPWireResponse(statusCode: httpResp.statusCode, headers: respHeaders, bodyData: data, json: parsedJSON)
        case .failure(let err):
            throw ConformanceError("HTTPS request failed: \(err)")
        case .none:
            throw ConformanceError("HTTPS request produced no response")
        }
    }
}
