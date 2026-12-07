// Apache-2.0 — POSIX O_NOFOLLOW filesystem hashing and strict tree validation.

import CryptoKit
import Darwin
import Foundation

public struct VerifiedFileEntry: Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let size: UInt64
    public let mode: String
}

public enum SecureFS {
    /// Writes bytes directly to a file with explicit POSIX mode (e.g. 0o600 for private keys).
    public static func writeFile(data: Data, to url: URL, mode: mode_t) throws {
        let path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw Ed25519ToolError.ioError("Failed to open '\(path)' for writing: \(posixErrorString(errno))")
        }
        defer { close(fd) }

        if fchmod(fd, mode) != 0 {
            throw Ed25519ToolError.ioError("Failed to set permissions on '\(path)': \(posixErrorString(errno))")
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Ed25519ToolError.ioError("Failed to write '\(path)': \(posixErrorString(errno))")
                }
                offset += written
            }
        }
    }

    /// Validates that a relative path from manifest.json has no traversal, empty components, or absolute prefix.
    public static func validateRelativePath(_ path: String) throws -> [String] {
        guard !path.isEmpty else {
            throw Ed25519ToolError.invalidBundlePath("Empty path in manifest.")
        }
        if path.hasPrefix("/") || path.hasPrefix("\\") || path.contains("\\") || path.contains("\0") {
            throw Ed25519ToolError.invalidBundlePath("Illegal path '\(path)' in manifest.")
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." {
                throw Ed25519ToolError.invalidBundlePath("Illegal path segment in '\(path)'.")
            }
        }
        return segments
    }

    /// Walks `bundleDir` without ever following symlinks (`lstat`/`fstatat`/`openat(..., O_NOFOLLOW)`),
    /// rejects any symlink, non-regular file, extra untracked file/directory, missing file, size/mode mismatch,
    /// or SHA-256 mismatch.
    public static func verifyBundleTree(
        bundleDir: URL,
        expectedFiles: [ManifestFile]
    ) throws -> [String: VerifiedFileEntry] {
        var expectedByPath: [String: ManifestFile] = [:]
        var allowedDirs: Set<String> = []

        for file in expectedFiles {
            let segments = try validateRelativePath(file.path)
            if expectedByPath[file.path] != nil {
                throw Ed25519ToolError.manifestValidationFailed("Duplicate file entry '\(file.path)' in manifest.")
            }
            guard isValidHex(file.sha256, length: 64) else {
                throw Ed25519ToolError.manifestValidationFailed("Invalid SHA-256 hex for '\(file.path)': '\(file.sha256)'.")
            }
            guard parseOctalMode(file.mode) != nil else {
                throw Ed25519ToolError.manifestValidationFailed("Invalid octal mode for '\(file.path)': '\(file.mode)'.")
            }
            expectedByPath[file.path] = file

            if segments.count > 1 {
                var prefix = ""
                for idx in 0..<(segments.count - 1) {
                    prefix = prefix.isEmpty ? segments[idx] : "\(prefix)/\(segments[idx])"
                    allowedDirs.insert(prefix)
                }
            }
        }

        // Reject if bundleDir leaf itself is a symlink or not a directory.
        let bundlePath = bundleDir.path
        var rootStat = stat()
        guard lstat(bundlePath, &rootStat) == 0 else {
            throw Ed25519ToolError.ioError("Cannot lstat bundle directory '\(bundlePath)': \(posixErrorString(errno))")
        }
        let rootType = rootStat.st_mode & S_IFMT
        if rootType == S_IFLNK {
            throw Ed25519ToolError.symlinkDetected(bundlePath)
        }
        guard rootType == S_IFDIR else {
            throw Ed25519ToolError.invalidBundlePath("Bundle path '\(bundlePath)' is not a directory.")
        }

        let rootFD = open(bundlePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            throw Ed25519ToolError.ioError("Cannot open bundle directory '\(bundlePath)' with O_NOFOLLOW: \(posixErrorString(errno))")
        }
        defer { close(rootFD) }

        var verified: [String: VerifiedFileEntry] = [:]
        try walkDirectory(
            dirFD: rootFD,
            relativePrefix: "",
            expectedByPath: expectedByPath,
            allowedDirs: allowedDirs,
            verified: &verified
        )

        for expected in expectedFiles {
            if verified[expected.path] == nil {
                throw Ed25519ToolError.missingFile(expected.path)
            }
        }

        return verified
    }

    private static func walkDirectory(
        dirFD: Int32,
        relativePrefix: String,
        expectedByPath: [String: ManifestFile],
        allowedDirs: Set<String>,
        verified: inout [String: VerifiedFileEntry]
    ) throws {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else {
            throw Ed25519ToolError.ioError("dup() failed while scanning bundle: \(posixErrorString(errno))")
        }
        guard let dirStream = fdopendir(dupFD) else {
            let err = errno
            close(dupFD)
            throw Ed25519ToolError.ioError("fdopendir() failed while scanning bundle: \(posixErrorString(err))")
        }
        defer { closedir(dirStream) }

        while true {
            errno = 0
            guard let entryPtr = readdir(dirStream) else {
                if errno != 0 {
                    throw Ed25519ToolError.ioError("readdir() failed: \(posixErrorString(errno))")
                }
                break
            }

            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr -> String in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cstr in
                    String(cString: cstr)
                }
            }
            if name == "." || name == ".." {
                continue
            }

            let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Ed25519ToolError.ioError("fstatat() failed on '\(relPath)': \(posixErrorString(errno))")
            }

            let fileType = st.st_mode & S_IFMT
            switch fileType {
            case S_IFLNK:
                throw Ed25519ToolError.symlinkDetected(relPath)

            case S_IFDIR:
                guard allowedDirs.contains(relPath) else {
                    throw Ed25519ToolError.untrackedDirectory(relPath)
                }
                let subFD = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard subFD >= 0 else {
                    if errno == ELOOP {
                        throw Ed25519ToolError.symlinkDetected(relPath)
                    }
                    throw Ed25519ToolError.ioError("openat() failed on directory '\(relPath)': \(posixErrorString(errno))")
                }
                defer { close(subFD) }
                try walkDirectory(
                    dirFD: subFD,
                    relativePrefix: relPath,
                    expectedByPath: expectedByPath,
                    allowedDirs: allowedDirs,
                    verified: &verified
                )

            case S_IFREG:
                guard let expected = expectedByPath[relPath] else {
                    throw Ed25519ToolError.untrackedFile(relPath)
                }
                let entry = try hashAndVerifyRegularFile(
                    dirFD: dirFD,
                    name: name,
                    relPath: relPath,
                    expected: expected
                )
                verified[relPath] = entry

            default:
                throw Ed25519ToolError.unsupportedFileType(relPath)
            }
        }
    }

    private static func hashAndVerifyRegularFile(
        dirFD: Int32,
        name: String,
        relPath: String,
        expected: ManifestFile
    ) throws -> VerifiedFileEntry {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw Ed25519ToolError.symlinkDetected(relPath)
            }
            throw Ed25519ToolError.ioError("openat(O_NOFOLLOW) failed on '\(relPath)': \(posixErrorString(errno))")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw Ed25519ToolError.ioError("fstat() failed on '\(relPath)': \(posixErrorString(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw Ed25519ToolError.unsupportedFileType(relPath)
        }

        let actualMode = UInt16(st.st_mode & 0o7777)
        if let expectedMode = parseOctalMode(expected.mode), actualMode != expectedMode {
            let actualModeStr = String(format: "%04o", actualMode)
            throw Ed25519ToolError.fileModeMismatch(
                path: relPath,
                expected: expected.mode,
                actual: actualModeStr
            )
        }

        let statSize = UInt64(max(0, st.st_size))
        if statSize != expected.size {
            throw Ed25519ToolError.fileSizeMismatch(
                path: relPath,
                expected: expected.size,
                actual: statSize
            )
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var totalBytes: UInt64 = 0

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return read(fd, base, ptr.count)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw Ed25519ToolError.ioError("read() failed on '\(relPath)': \(posixErrorString(errno))")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += UInt64(bytesRead)
            hasher.update(data: buffer[0..<bytesRead])
        }

        if totalBytes != expected.size {
            throw Ed25519ToolError.fileSizeMismatch(
                path: relPath,
                expected: expected.size,
                actual: totalBytes
            )
        }

        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if digestHex != expected.sha256.lowercased() {
            throw Ed25519ToolError.fileHashMismatch(
                path: relPath,
                expected: expected.sha256.lowercased(),
                actual: digestHex
            )
        }

        return VerifiedFileEntry(
            path: relPath,
            sha256: digestHex,
            size: totalBytes,
            mode: String(format: "%04o", actualMode)
        )
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> (sha256: String, size: UInt64) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw Ed25519ToolError.symlinkDetected(url.path)
            }
            throw Ed25519ToolError.ioError("open(O_NOFOLLOW) failed on '\(url.path)': \(posixErrorString(errno))")
        }
        defer { close(fd) }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var totalBytes: UInt64 = 0

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return read(fd, base, ptr.count)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw Ed25519ToolError.ioError("read() failed on '\(url.path)': \(posixErrorString(errno))")
            }
            if bytesRead == 0 { break }
            totalBytes += UInt64(bytesRead)
            hasher.update(data: buffer[0..<bytesRead])
        }

        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digestHex, totalBytes)
    }

    public static func parseOctalMode(_ str: String) -> UInt16? {
        guard (3...4).contains(str.count), str.allSatisfy({ $0 >= "0" && $0 <= "7" }) else {
            return nil
        }
        return UInt16(str, radix: 8)
    }

    public static func isValidHex(_ str: String, length: Int) -> Bool {
        guard str.count == length else { return false }
        return str.allSatisfy { ch in
            (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f") || (ch >= "A" && ch <= "F")
        }
    }

    public static func posixErrorString(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}
