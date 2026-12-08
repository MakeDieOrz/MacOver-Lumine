// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import LumineSASHCore
import MLX
import UniformTypeIdentifiers

/// Pure-Swift M3 Go/No-Go benchmark runner (`ML-ADR-0008`, `ML-ADR-0005`).
enum LumineBenchCLI {
    static func run(_ args: [String]) -> Int32 {
        var modelDir: String?
        var resolution = "448p"
        var steps = 20
        var warmup = 2
        var prefillChunk = 256
        var allowLowMemory = false
        var jsonOut: String?

        var idx = 0
        func nextArg(_ flag: String) -> String? {
            idx += 1
            guard idx < args.count else {
                fputs("error: missing value for \(flag)\n", stderr)
                return nil
            }
            return args[idx]
        }

        while idx < args.count {
            let flag = args[idx]
            switch flag {
            case "--model-dir":
                guard let v = nextArg(flag) else { return 2 }
                modelDir = v
            case "--resolution":
                guard let v = nextArg(flag), v == "448p" || v == "540p" else {
                    fputs("error: --resolution must be 448p or 540p\n", stderr)
                    return 2
                }
                resolution = v
            case "--steps":
                guard let s = nextArg(flag), let v = Int(s), v >= 1 else { return 2 }
                steps = v
            case "--warmup":
                guard let s = nextArg(flag), let v = Int(s), v >= 0 else { return 2 }
                warmup = v
            case "--prefill-chunk":
                guard let s = nextArg(flag), let v = Int(s), v >= 16 else { return 2 }
                prefillChunk = v
            case "--allow-low-memory":
                allowLowMemory = true
            case "--json-out":
                guard let v = nextArg(flag) else { return 2 }
                jsonOut = v
            default:
                fputs("error: unknown argument \(flag)\n", stderr)
                return 2
            }
            idx += 1
        }

        guard let modelDir else {
            fputs("Usage: lumine-bench --model-dir <path> [--resolution 448p|540p] [--steps 20] [--warmup 2] [--prefill-chunk 256] [--allow-low-memory] [--json-out <file>]\n", stderr)
            return 2
        }

        do {
            try HardwareAndSecurityGuards.checkMemoryAndThermal(allowLowMemory: allowLowMemory)
            let verified = try WeightDirectoryVerifier.verify(modelDirPath: modelDir)
            let dims = resolution == "540p" ? (width: 960, height: 544) : (width: 800, height: 448)
            let maxPixels = dims.width * dims.height

            let engine = try SASHEngine(
                verifiedDir: verified,
                config: SASHEngine.Configuration(
                    reasoning: false,
                    actionWindowFrames: 36,
                    prefillChunkSize: prefillChunk,
                    maxImagePixelsOverride: maxPixels
                )
            )

            let frameURL = try makeSyntheticPNGDataURL(width: dims.width, height: dims.height)
            let systemPrompt = "You are a visual game agent benchmark harness.<instruction>Move forward</instruction>"

            Memory.peakMemory = 0
            var stepTotalsMs: [Double] = []
            var stepPrefillMs: [Double] = []
            var stepDecodeMs: [Double] = []

            for i in 0..<(warmup + steps) {
                let out = try engine.runChatCompletion(
                    systemPrompt: systemPrompt,
                    imageDataURL: frameURL,
                    maxTokens: 24,
                    temperature: 0.0,
                    actionOnly: true
                )
                if i >= warmup {
                    stepTotalsMs.append(out.timing.totalMs)
                    stepPrefillMs.append(out.timing.prefillMs)
                    stepDecodeMs.append(out.timing.decodeMs)
                }
            }

            let sortedTotals = stepTotalsMs.sorted()
            let p50 = percentile(sortedTotals, 0.50)
            let p95 = percentile(sortedTotals, 0.95)
            let memStatus = HardwareAndSecurityGuards.currentMemoryStatus()
            let mlxPeakBytes = Memory.peakMemory
            let peakGB = Double(max(memStatus.peakRSSBytes, UInt64(max(0, mlxPeakBytes)))) / Double(1024 * 1024 * 1024)

            let gatesPass = (p50 <= 450.0) && (p95 <= 600.0) && (peakGB <= 11.5) && (memStatus.swapUsedBytes == 0)

            let report: [String: Any] = [
                "resolution": resolution,
                "frameSize": "\(dims.width)x\(dims.height)",
                "steps": steps,
                "warmup": warmup,
                "prefillChunk": prefillChunk,
                "p50TotalMs": p50,
                "p95TotalMs": p95,
                "meanPrefillMs": stepPrefillMs.reduce(0, +) / Double(max(1, stepPrefillMs.count)),
                "meanDecodeMs": stepDecodeMs.reduce(0, +) / Double(max(1, stepDecodeMs.count)),
                "peakMemoryGiB": peakGB,
                "swapUsedBytes": memStatus.swapUsedBytes,
                "hasMetalGPU": memStatus.hasMetalDevice,
                "goNoGoGates": [
                    "p50Leq450ms": p50 <= 450.0,
                    "p95Leq600ms": p95 <= 600.0,
                    "peakLeq11_5GiB": peakGB <= 11.5,
                    "zeroSwap": memStatus.swapUsedBytes == 0,
                    "allRuntimeGatesPassed": gatesPass,
                ],
            ]

            let jsonData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            if let jsonOut {
                try jsonData.write(to: URL(fileURLWithPath: jsonOut), options: .atomic)
            }
            print(String(decoding: jsonData, as: UTF8.self))
            return 0
        } catch let err as GuardError {
            fputs("error: \(err.localizedDescription)\n", stderr)
            return err.exitCode.rawValue
        } catch {
            fputs("error: \(error)\n", stderr)
            return ServerExitCode.engineError.rawValue
        }
    }

    private static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let idx = min(sorted.count - 1, max(0, Int(ceil(q * Double(sorted.count))) - 1))
        return sorted[idx]
    }

    private static func makeSyntheticPNGDataURL(width: Int, height: Int) throws -> String {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                rgba[idx] = UInt8((x * 255) / max(1, width - 1))
                rgba[idx + 1] = UInt8((y * 255) / max(1, height - 1))
                rgba[idx + 2] = 96
                rgba[idx + 3] = 255
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let outData = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(outData, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "LumineBench", code: 1)
        }
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
        return "data:image/png;base64," + (outData as Data).base64EncodedString()
    }
}

Darwin.exit(LumineBenchCLI.run(Array(CommandLine.arguments.dropFirst())))
