// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CMetallibDigest
import CryptoKit
import Darwin
import Foundation
import Metal

/// Standard process exit codes defined by ML-ADR-0003.
public enum ServerExitCode: Int32, Sendable, Equatable, CaseIterable {
    /// Normal exit, including stdin EOF, parent process exit, or clean signal shutdown.
    case normal = 0
    /// Invalid CLI arguments, missing/malformed stdin token, or contract version mismatch.
    case badArguments = 2
    /// Model directory or weight shard hash verification failed.
    case modelVerificationFailed = 3
    /// mlx.metallib SHA-256 self-check failed.
    case metallibCheckFailed = 4
    /// Unified memory precheck failed or OOM / critical thermal state.
    case memoryPrecheckFailed = 5
    /// Unrecoverable Metal or inference engine error.
    case engineError = 6

    public var summary: String {
        switch self {
        case .normal:
            return "Normal exit"
        case .badArguments:
            return "Bad arguments or contract version mismatch"
        case .modelVerificationFailed:
            return "Model directory or weight shard verification failed"
        case .metallibCheckFailed:
            return "mlx.metallib SHA-256 self-check failed"
        case .memoryPrecheckFailed:
            return "Memory precheck failed or critical thermal pressure"
        case .engineError:
            return "Unrecoverable Metal or inference engine error"
        }
    }
}

public enum GuardError: Error, LocalizedError, Sendable {
    case metallibMissing(String)
    case metallibSymlinkRejected(String)
    case metallibDigestMismatch(expected: String, actual: String, path: String)
    case insufficientMemory(physicalBytes: UInt64, minimumGiB: Int)
    case criticalThermalState

    public var exitCode: ServerExitCode {
        switch self {
        case .metallibMissing, .metallibSymlinkRejected, .metallibDigestMismatch:
            return .metallibCheckFailed
        case .insufficientMemory, .criticalThermalState:
            return .memoryPrecheckFailed
        }
    }

    public var errorDescription: String? {
        switch self {
        case .metallibMissing(let path):
            return "Required colocated mlx.metallib missing at \(path)"
        case .metallibSymlinkRejected(let path):
            return "Refusing symlinked mlx.metallib at \(path)"
        case .metallibDigestMismatch(let expected, let actual, let path):
            return "mlx.metallib SHA-256 mismatch at \(path): expected \(expected), got \(actual)"
        case .insufficientMemory(let physical, let minGiB):
            let actualGiB = Double(physical) / Double(1024 * 1024 * 1024)
            return String(
                format: "Physical memory %.1f GiB is below the %d GiB local MLX floor (pass --allow-low-memory for tiny-model testing or use remote endpoint)",
                actualGiB,
                minGiB
            )
        case .criticalThermalState:
            return "Refusing local MLX inference under critical thermal pressure"
        }
    }
}

public struct MetallibCheckResult: Sendable, Equatable {
    public let expectedSHA256: String
    public let actualSHA256: String?
    public let metallibPath: String?
    public let verified: Bool
}

public struct RuntimeMemoryStatus: Sendable, Equatable {
    public let physicalMemoryBytes: UInt64
    public let physicalMemoryGiB: Double
    public let peakRSSBytes: UInt64
    public let swapUsedBytes: UInt64
    public let thermalState: ProcessInfo.ThermalState
    public let hasMetalDevice: Bool
}

/// Pre-load `mlx.metallib` TOCTOU digest check (ML-ADR-0004, exit 4) and
/// unified memory + thermal precheck (ML-ADR-0003 / ML-ADR-0005, exit 5).
public enum HardwareAndSecurityGuards {
    public static let defaultMinMemoryGiB = 24
    public static let gpuCacheLimitBytes = 512 * 1024 * 1024

    public static func embeddedMetallibSHA256() -> String {
        let raw = String(cString: macover_embedded_metallib_sha256())
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func currentExecutableDirectory() -> URL {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        if _NSGetExecutablePath(&buffer, &size) == 0 {
            let path = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let resolved = (path as NSString).resolvingSymlinksInPath
            return URL(fileURLWithPath: resolved).deletingLastPathComponent()
        }
        return URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    }

    /// Verifies `mlx.metallib` SHA-256 BEFORE initializing Metal / loading MLX shaders (ML-ADR-0004).
    /// When compiled without `MACOVER_METALLIB_SHA256` (e.g. `swift test` dev build), skips strict mismatch
    /// unless `overrideExpectedSHA256` or `metallibPathOverride` enforcement is provided.
    public static func verifyMetallibBeforeMetalLoad(
        overrideExpectedSHA256: String? = nil,
        metallibPathOverride: String? = nil
    ) throws -> MetallibCheckResult {
        let expected = (overrideExpectedSHA256 ?? embeddedMetallibSHA256())
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let defaultPath = currentExecutableDirectory().appendingPathComponent("mlx.metallib").path
        let candidatePath = metallibPathOverride ?? defaultPath

        guard !expected.isEmpty else {
            if FileManager.default.fileExists(atPath: candidatePath) {
                let actual = try sha256RegularFileNoFollow(atPath: candidatePath)
                return MetallibCheckResult(
                    expectedSHA256: "",
                    actualSHA256: actual,
                    metallibPath: candidatePath,
                    verified: false
                )
            }
            return MetallibCheckResult(
                expectedSHA256: "",
                actualSHA256: nil,
                metallibPath: nil,
                verified: false
            )
        }

        guard FileManager.default.fileExists(atPath: candidatePath) else {
            throw GuardError.metallibMissing(candidatePath)
        }
        let actual = try sha256RegularFileNoFollow(atPath: candidatePath)
        guard actual == expected else {
            throw GuardError.metallibDigestMismatch(expected: expected, actual: actual, path: candidatePath)
        }
        return MetallibCheckResult(
            expectedSHA256: expected,
            actualSHA256: actual,
            metallibPath: candidatePath,
            verified: true
        )
    }

    /// Checks physical unified memory and thermal pressure before loading weights (exit 5 on failure).
    public static func checkMemoryAndThermal(
        allowLowMemory: Bool,
        minMemoryGiB: Int = defaultMinMemoryGiB
    ) throws {
        let physical = ProcessInfo.processInfo.physicalMemory
        let minBytes = UInt64(max(1, minMemoryGiB)) * 1024 * 1024 * 1024
        if !allowLowMemory && physical < minBytes {
            throw GuardError.insufficientMemory(physicalBytes: physical, minimumGiB: minMemoryGiB)
        }
        if ProcessInfo.processInfo.thermalState == .critical && !allowLowMemory {
            throw GuardError.criticalThermalState
        }
    }

    public static func hasMetalGPUDevice() -> Bool {
        MTLCreateSystemDefaultDevice() != nil
    }

    public static func currentMemoryStatus() -> RuntimeMemoryStatus {
        let physical = ProcessInfo.processInfo.physicalMemory
        let physicalGiB = Double(physical) / Double(1024 * 1024 * 1024)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let peakRSS = UInt64(max(0, usage.ru_maxrss))

        var xsw = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        var swapUsed: UInt64 = 0
        if sysctlbyname("vm.swapusage", &xsw, &size, nil, 0) == 0 {
            swapUsed = xsw.xsu_used
        }

        return RuntimeMemoryStatus(
            physicalMemoryBytes: physical,
            physicalMemoryGiB: physicalGiB,
            peakRSSBytes: peakRSS,
            swapUsedBytes: swapUsed,
            thermalState: ProcessInfo.processInfo.thermalState,
            hasMetalDevice: hasMetalGPUDevice()
        )
    }

    /// Computes lowercase hex SHA-256 of a regular file opened with `O_RDONLY | O_NOFOLLOW`.
    public static func sha256RegularFileNoFollow(atPath path: String) throws -> String {
        var st = stat()
        if Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            throw GuardError.metallibSymlinkRejected(path)
        }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP {
                throw GuardError.metallibSymlinkRejected(path)
            }
            throw GuardError.metallibMissing(path)
        }
        defer { Darwin.close(fd) }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                hasher.update(data: buffer[0..<count])
            } else if count == 0 {
                break
            } else {
                if errno == EINTR { continue }
                throw GuardError.metallibMissing(path)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
