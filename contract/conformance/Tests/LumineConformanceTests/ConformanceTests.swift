import Darwin
import Foundation
import XCTest
@testable import LumineConformanceCore

final class ConformanceTests: XCTestCase {
    private func repoContractDir() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LumineConformanceTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // conformance
            .deletingLastPathComponent() // contract
            .standardizedFileURL
    }

    func testSHA256KnownVector() {
        XCTAssertEqual(
            SHA256Digest.hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testJSONValueBoolNotInteger() throws {
        let parsed = try JSONValue.parse(string: #"{"b":true,"i":1,"f":1.5,"z":false,"n":0}"#)
        XCTAssertEqual(parsed["b"]?.jsonTypeName, "boolean")
        XCTAssertEqual(parsed["i"]?.jsonTypeName, "integer")
        XCTAssertEqual(parsed["f"]?.jsonTypeName, "number")
        XCTAssertEqual(parsed["z"]?.jsonTypeName, "boolean")
        XCTAssertEqual(parsed["n"]?.jsonTypeName, "integer")
        XCTAssertFalse(parsed["b"]!.jsonEquals(parsed["i"]!))
        XCTAssertFalse(parsed["z"]!.jsonEquals(parsed["n"]!))

        let intSchema = try JSONValue.parse(string: #"{"type":"integer"}"#)
        XCTAssertTrue(JSONSchemaValidator.validate(parsed["i"]!, against: intSchema).isEmpty)
        XCTAssertFalse(JSONSchemaValidator.validate(parsed["b"]!, against: intSchema).isEmpty)
        XCTAssertFalse(JSONSchemaValidator.validate(parsed["f"]!, against: intSchema).isEmpty)
    }

    func testActionGrammarValidAndInvalid() throws {
        let validInstant = "<|action_start|>120 -15 0<|action_sep|> W<|action_sep|> W Shift<|action_sep|><|action_sep|> LB<|action_sep|> One<|action_sep|><|action_end|>"
        let p1 = try ActionGrammar.parseAndValidate(validInstant, requireExactSixSlices: true, forbidThought: true)
        XCTAssertNil(p1.thought)
        XCTAssertEqual(p1.dx, 120)
        XCTAssertEqual(p1.dy, -15)
        XCTAssertEqual(p1.wheel, 0)
        XCTAssertEqual(p1.keySlices, [["W"], ["W", "Shift"], [], ["LB"], ["One"], []])

        let validReasoning = "<|thought_start|>Replan route.<|thought_end|>" + validInstant
        let p2 = try ActionGrammar.parseAndValidate(validReasoning, requireExactSixSlices: true, forbidThought: false)
        XCTAssertEqual(p2.thought, "Replan route.")
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate(validReasoning, requireExactSixSlices: true, forbidThought: true))

        // Forbidden native Qwen3.5 <think>
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate("<think>bad</think>" + validInstant))
        // Wrong slice count (5 instead of 6)
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate("<|action_start|>0 0 0<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|>"))
        // Unsupported key name
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate("<|action_start|>0 0 0<|action_sep|> INVALID_KEY<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|>"))
        // Out of bounds mouse delta
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate("<|action_start|>99999 0 0<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|>"))
        // Trailing text
        XCTAssertThrowsError(try ActionGrammar.parseAndValidate(validInstant + " extra"))
    }

    func testOfflineValidationAgainstRepoContract() {
        let suite = ConformanceSuite(contractDir: repoContractDir(), quiet: true)
        suite.runOfflineValidation()
        XCTAssertEqual(suite.failed, 0, "Offline validation failures: \(suite.failures)")
        XCTAssertEqual(suite.passed, 11)
    }

    func testHTTPWireClientOverTCPAndChunkedResponse() throws {
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { Darwin.close(serverFD) }

        var opt: Int32 = 1
        _ = Darwin.setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 4), 0)

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(serverFD, $0, &addrLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        XCTAssertGreaterThan(port, 0)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.recv(clientFD, &buf, buf.count, 0)
                let reqStr = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
                let hasAuth = reqStr.contains("Authorization: Bearer secret-test-tok")
                let body = hasAuth ? "{\"status\":\"ok\"}" : "{\"detail\":\"no\"}"
                let hexLen = String(body.utf8.count, radix: 16)
                let rawResp = "HTTP/1.1 \(hasAuth ? 200 : 401) OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n\(hexLen)\r\n\(body)\r\n0\r\n\r\n"
                rawResp.withCString { cstr in
                    _ = Darwin.send(clientFD, cstr, strlen(cstr), 0)
                }
                Darwin.close(clientFD)
            }
            served.signal()
        }

        let client = HTTPWireClient(transport: .tcp(host: "127.0.0.1", port: port, basePath: ""), token: "secret-test-tok")
        let resp = try client.request(method: "GET", path: "/health")
        _ = served.wait(timeout: .now() + 2.0)

        XCTAssertEqual(resp.statusCode, 200)
        XCTAssertEqual(resp.json?["status"]?.stringValue, "ok")
    }

    func testHTTPWireClientOverShortUnixDomainSocket() throws {
        let (sockDir, sockPath) = try TempSocketHelper.makeShortSocketPath()
        defer { try? FileManager.default.removeItem(at: sockDir) }

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { Darwin.close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 4), 0)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD >= 0 {
                var buf = [UInt8](repeating: 0, count: 4096)
                _ = Darwin.recv(clientFD, &buf, buf.count, 0)
                let body = "{\"status\":\"ok\",\"kv_seq\":0,\"cached_turns\":0}"
                let rawResp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                rawResp.withCString { cstr in
                    _ = Darwin.send(clientFD, cstr, strlen(cstr), 0)
                }
                Darwin.close(clientFD)
            }
            served.signal()
        }

        let client = HTTPWireClient(transport: .unixSocket(path: sockPath), token: "uds-tok")
        let resp = try client.request(method: "POST", path: "/reset")
        _ = served.wait(timeout: .now() + 2.0)

        XCTAssertEqual(resp.statusCode, 200)
        XCTAssertEqual(resp.json?["status"]?.stringValue, "ok")
        XCTAssertEqual(resp.json?["cached_turns"]?.intValue, 0)
    }

    func testUpstreamWeightsManifestValidatesAgainstIndexSchema() throws {
        let repoRoot = repoContractDir().deletingLastPathComponent()
        let upstreamURL = repoRoot.appendingPathComponent("packaging/upstream-weights.json")
        let indexSchemaURL = repoContractDir().appendingPathComponent("schemas/index.schema.json")

        let weightsData = try Data(contentsOf: upstreamURL)
        let weightsValue = try JSONValue.parse(data: weightsData)
        let schema = try JSONValue.parse(data: Data(contentsOf: indexSchemaURL))

        let sampleIndex: JSONValue = .object([
            "schemaVersion": .string("1.0"),
            "id": .string("lumine"),
            "keyId": .string("key-2026-01"),
            "generatedAt": .string("2026-12-08T00:00:00Z"),
            "notAfter": .string("2027-03-08T00:00:00Z"),
            "latest": .string("0.3.0-beta.1"),
            "versions": .array([
                .object([
                    "version": .string("0.3.0-beta.1"),
                    "protocolVersion": .string("1.0"),
                    "minHostVersion": .string("1.2.2"),
                    "arch": .string("arm64"),
                    "archiveUrl": .string("https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.3.0-beta.1/macover-lumine-0.3.0-beta.1-arm64.tar.gz"),
                    "archiveSha256": .string(String(repeating: "a", count: 64)),
                    "archiveSize": .integer(12345),
                    "manifestUrl": .string("https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.3.0-beta.1/manifest.json"),
                    "manifestSigUrl": .string("https://github.com/MakeDieOrz/MacOver-Lumine/releases/download/v0.3.0-beta.1/manifest.json.sig"),
                    "manifestSha256": .string(String(repeating: "b", count: 64)),
                    "cdhashes": .array([.string(String(repeating: "c", count: 40))]),
                    "publishedAt": .string("2026-12-08T00:00:00Z"),
                    "channel": .string("beta")
                ])
            ]),
            "revoked": .object([
                "versions": .array([]),
                "cdhashes": .array([]),
                "keyIds": .array([])
            ]),
            "weights": weightsValue
        ])

        let errors = JSONSchemaValidator.validate(sampleIndex, against: schema)
        XCTAssertTrue(errors.isEmpty, "Schema errors on packaging/upstream-weights.json: \(errors)")
    }
}
