// Apache-2.0 — macOS codesign verification and CDHash extraction (ML-ADR-0004).

import Foundation

public struct CodesignInfo: Sendable, Equatable {
    public let cdhash: String
    public let hasHardenedRuntime: Bool
    public let rawOutput: String
}

public enum CodesignVerifier {
    private static let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")

    /// Runs `codesign --verify --strict --verbose=2` and `codesign -dvvv` on `executableURL`,
    /// returning the parsed CDHash and whether Hardened Runtime (`runtime`) is enabled.
    public static func verifyAndInspect(executableURL: URL) throws -> CodesignInfo {
        let verifyResult = try runProcess(
            executable: codesignURL,
            arguments: ["--verify", "--strict", "--verbose=2", executableURL.path]
        )
        guard verifyResult.terminationStatus == 0 else {
            let detail = [verifyResult.stderr, verifyResult.stdout]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw Ed25519ToolError.codesignVerificationFailed(
                path: executableURL.path,
                detail: "codesign --verify failed (exit \(verifyResult.terminationStatus)): \(detail)"
            )
        }

        let inspectResult = try runProcess(
            executable: codesignURL,
            arguments: ["-dvvv", executableURL.path]
        )
        guard inspectResult.terminationStatus == 0 else {
            let detail = [inspectResult.stderr, inspectResult.stdout]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw Ed25519ToolError.codesignVerificationFailed(
                path: executableURL.path,
                detail: "codesign -dvvv failed (exit \(inspectResult.terminationStatus)): \(detail)"
            )
        }

        let combined = [inspectResult.stderr, inspectResult.stdout]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        guard let parsed = parseCodesignOutput(combined) else {
            throw Ed25519ToolError.codesignVerificationFailed(
                path: executableURL.path,
                detail: "Could not parse CDHash from codesign -dvvv output."
            )
        }
        return parsed
    }

    /// Parses `CDHash=<hex>` and Hardened Runtime flag from `codesign -dvvv` output.
    public static func parseCodesignOutput(_ output: String) -> CodesignInfo? {
        var foundCDHash: String?
        var hasRuntime = false

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("CDHash=") {
                let value = String(line.dropFirst("CDHash=".count)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    foundCDHash = value.lowercased()
                }
            } else if line.hasPrefix("CodeDirectory "), let flagsRange = line.range(of: "flags=") {
                let tail = line[flagsRange.upperBound...]
                if let openParen = tail.firstIndex(of: "("), let closeParen = tail[openParen...].firstIndex(of: ")") {
                    let inside = tail[tail.index(after: openParen)..<closeParen]
                    let tokens = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    if tokens.contains("runtime") {
                        hasRuntime = true
                    }
                }
            }
        }

        guard let cdhash = foundCDHash else {
            return nil
        }
        return CodesignInfo(cdhash: cdhash, hasHardenedRuntime: hasRuntime, rawOutput: output)
    }

    private struct ProcessOutput: Sendable {
        let terminationStatus: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcess(executable: URL, arguments: [String]) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw Ed25519ToolError.ioError("Failed to launch \(executable.path): \(error.localizedDescription)")
        }

        let group = DispatchGroup()
        let stdoutBox = DataBox()
        let stderrBox = DataBox()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.set(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrBox.set(stderrPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        let stdoutStr = String(data: stdoutBox.get(), encoding: .utf8) ?? ""
        let stderrStr = String(data: stderrBox.get(), encoding: .utf8) ?? ""
        return ProcessOutput(
            terminationStatus: process.terminationStatus,
            stdout: stdoutStr,
            stderr: stderrStr
        )
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
