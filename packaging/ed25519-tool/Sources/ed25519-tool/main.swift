// Apache-2.0 — CLI entrypoint for ed25519-tool (ML-ADR-0004).

import Ed25519ToolCore
import Foundation

private func printUsage(to handle: FileHandle = .standardError) {
    let text = """
    Usage: ed25519-tool <subcommand> [options]

    Subcommands:
      keygen        --out-dir <dir> --key-id <id>
      sign          --private-key <path> --input <path> --output <path>
      verify        --public-keys <json-array-path> --input <path> --sig <path>
      verify-bundle --index <path> --index-sig <path> --manifest <path> --manifest-sig <path> \\
                    --public-keys <path> --bundle-dir <path> [--now <iso8601>]
    """ + "\n"
    if let data = text.data(using: .utf8) {
        try? handle.write(contentsOf: data)
    }
}

private func parseOptions(_ args: [String], allowedFlags: Set<String>) throws -> [String: String] {
    var result: [String: String] = [:]
    var idx = 0
    while idx < args.count {
        let flag = args[idx]
        guard flag.hasPrefix("--") else {
            throw Ed25519ToolError.invalidArguments("Unexpected positional argument '\(flag)'.")
        }
        guard allowedFlags.contains(flag) else {
            throw Ed25519ToolError.invalidArguments("Unknown option '\(flag)'.")
        }
        guard idx + 1 < args.count else {
            throw Ed25519ToolError.invalidArguments("Missing value for option '\(flag)'.")
        }
        if result[flag] != nil {
            throw Ed25519ToolError.invalidArguments("Duplicate option '\(flag)'.")
        }
        result[flag] = args[idx + 1]
        idx += 2
    }
    return result
}

private func requireOption(_ options: [String: String], _ flag: String) throws -> String {
    guard let value = options[flag], !value.isEmpty else {
        throw Ed25519ToolError.invalidArguments("Missing required option '\(flag)'.")
    }
    return value
}

private func writeJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value)
    data.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func runCLI(arguments: [String]) -> Int32 {
    guard arguments.count >= 2 else {
        printUsage()
        return 2
    }

    let subcommand = arguments[1]
    if subcommand == "--help" || subcommand == "-h" || subcommand == "help" {
        printUsage(to: .standardOutput)
        return 0
    }

    let subArgs = Array(arguments.dropFirst(2))

    do {
        switch subcommand {
        case "keygen":
            let opts = try parseOptions(subArgs, allowedFlags: ["--out-dir", "--key-id"])
            let outDir = URL(fileURLWithPath: try requireOption(opts, "--out-dir"))
            let keyId = try requireOption(opts, "--key-id")
            let result = try Ed25519Operations.keygen(outDir: outDir, keyId: keyId)
            try writeJSON(result)
            return 0

        case "sign":
            let opts = try parseOptions(subArgs, allowedFlags: ["--private-key", "--input", "--output"])
            let privateKeyURL = URL(fileURLWithPath: try requireOption(opts, "--private-key"))
            let inputURL = URL(fileURLWithPath: try requireOption(opts, "--input"))
            let outputURL = URL(fileURLWithPath: try requireOption(opts, "--output"))
            let envelope = try Ed25519Operations.sign(
                privateKeyURL: privateKeyURL,
                inputURL: inputURL,
                outputURL: outputURL
            )
            try writeJSON(envelope)
            return 0

        case "verify":
            let opts = try parseOptions(subArgs, allowedFlags: ["--public-keys", "--input", "--sig"])
            let publicKeysURL = URL(fileURLWithPath: try requireOption(opts, "--public-keys"))
            let inputURL = URL(fileURLWithPath: try requireOption(opts, "--input"))
            let sigURL = URL(fileURLWithPath: try requireOption(opts, "--sig"))
            let result = try Ed25519Operations.verify(
                publicKeysURL: publicKeysURL,
                inputURL: inputURL,
                sigURL: sigURL
            )
            try writeJSON(result)
            return 0

        case "verify-bundle":
            let opts = try parseOptions(
                subArgs,
                allowedFlags: [
                    "--index",
                    "--index-sig",
                    "--manifest",
                    "--manifest-sig",
                    "--public-keys",
                    "--bundle-dir",
                    "--now",
                ]
            )
            let verifyOptions = VerifyBundleOptions(
                indexURL: URL(fileURLWithPath: try requireOption(opts, "--index")),
                indexSigURL: URL(fileURLWithPath: try requireOption(opts, "--index-sig")),
                manifestURL: URL(fileURLWithPath: try requireOption(opts, "--manifest")),
                manifestSigURL: URL(fileURLWithPath: try requireOption(opts, "--manifest-sig")),
                publicKeysURL: URL(fileURLWithPath: try requireOption(opts, "--public-keys")),
                bundleDirURL: URL(fileURLWithPath: try requireOption(opts, "--bundle-dir")),
                nowISO8601: opts["--now"]
            )
            let result = try Ed25519Operations.verifyBundle(verifyOptions)
            try writeJSON(result)
            return 0

        default:
            throw Ed25519ToolError.invalidArguments("Unknown subcommand '\(subcommand)'.")
        }
    } catch let error as Ed25519ToolError {
        let message = "error: \(error.localizedDescription)\n"
        if let data = message.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
        if case .invalidArguments = error {
            return 2
        }
        return 1
    } catch {
        let message = "error: \(error.localizedDescription)\n"
        if let data = message.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
        return 1
    }
}

exit(runCLI(arguments: CommandLine.arguments))
