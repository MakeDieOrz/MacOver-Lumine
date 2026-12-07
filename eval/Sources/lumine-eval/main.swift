// Apache-2.0 — CLI entrypoint for lumine-eval (ML-ADR-0007).

import Foundation
import LumineEvalMetrics

private struct ThresholdsSnapshot: Codable {
    let preprocessFirstTokenKLMax: Double
    let bf16Top1AgreementMin: Double
    let bf16MeanKLMax: Double
    let bf16DriftKLMax: Double
    let bf16DriftRequiredSteps: Int
    let awqGrammarValidMin: Double
    let awqKeyJaccardMin: Double
    let awqMouseMAEMaxPx: Double
    let awqMouseCosineMin: Double
    let thermalDecayMax: Double
    let soakRequiredSteps: Int
    let datasetTotalFrames: Int
    let datasetPCFrames: Int
    let datasetIOSFrames: Int
}

private func printUsage(to handle: FileHandle = .standardError) {
    let text = """
    Usage: lumine-eval <subcommand> [arguments]

    Subcommands:
      evaluate <report.json>             Evaluate all ML-ADR-0007 red-line gates in a report JSON
      validate-dataset <manifest.json>   Validate a 200-frame evaluation dataset manifest
      thresholds                         Print canonical ML-ADR-0007 thresholds as JSON
    """ + "\n"
    if let data = text.data(using: .utf8) {
        try? handle.write(contentsOf: data)
    }
}

private func writeJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value)
    data.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func runCLI(_ args: [String]) -> Int32 {
    guard args.count >= 2 else {
        printUsage()
        return 2
    }

    let subcommand = args[1]
    if subcommand == "-h" || subcommand == "--help" || subcommand == "help" {
        printUsage(to: .standardOutput)
        return 0
    }

    do {
        switch subcommand {
        case "thresholds":
            guard args.count == 2 else {
                printUsage()
                return 2
            }
            let snap = ThresholdsSnapshot(
                preprocessFirstTokenKLMax: EvalThresholds.preprocessFirstTokenKLMax,
                bf16Top1AgreementMin: EvalThresholds.bf16Top1AgreementMin,
                bf16MeanKLMax: EvalThresholds.bf16MeanKLMax,
                bf16DriftKLMax: EvalThresholds.bf16DriftKLMax,
                bf16DriftRequiredSteps: EvalThresholds.bf16DriftRequiredSteps,
                awqGrammarValidMin: EvalThresholds.awqGrammarValidMin,
                awqKeyJaccardMin: EvalThresholds.awqKeyJaccardMin,
                awqMouseMAEMaxPx: EvalThresholds.awqMouseMAEMaxPx,
                awqMouseCosineMin: EvalThresholds.awqMouseCosineMin,
                thermalDecayMax: EvalThresholds.thermalDecayMax,
                soakRequiredSteps: EvalThresholds.soakRequiredSteps,
                datasetTotalFrames: EvalThresholds.datasetTotalFrames,
                datasetPCFrames: EvalThresholds.datasetPCFrames,
                datasetIOSFrames: EvalThresholds.datasetIOSFrames
            )
            try writeJSON(snap)
            return 0

        case "evaluate":
            guard args.count == 3 else {
                printUsage()
                return 2
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
            let input = try JSONDecoder().decode(EvalReportInput.self, from: data)
            let output = try LumineEval.evaluateAllGates(input)
            try writeJSON(output)
            return output.passed ? 0 : 1

        case "validate-dataset":
            guard args.count == 3 else {
                printUsage()
                return 2
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
            let manifest = try JSONDecoder().decode(EvalDatasetManifest.self, from: data)
            let result = LumineEval.validateDatasetManifest(manifest)
            try writeJSON(result)
            return result.valid ? 0 : 1

        default:
            printUsage()
            return 2
        }
    } catch {
        let msg = "error: \(error.localizedDescription)\n"
        if let data = msg.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
        return 1
    }
}

exit(runCLI(CommandLine.arguments))
