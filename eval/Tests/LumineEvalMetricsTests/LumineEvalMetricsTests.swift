// Apache-2.0 — Swift Testing unit tests for LumineEvalMetrics (ML-ADR-0007).

import Foundation
import LumineEvalMetrics
import Testing

@Suite("ML-ADR-0007 Numerical Parity Gates")
struct LumineEvalMetricsTests {
    @Test("Preprocessing uint8 exact parity passes and 1-pixel diff fails")
    func preprocessingUint8PassAndFail() throws {
        let ok = try LumineEval.evaluatePreprocessingParity(
            refPixels: [0, 12, 128, 255],
            candPixels: [0, 12, 128, 255],
            refFirstTokenLogits: [3.0, 1.0, -0.5, 0.2],
            candFirstTokenLogits: [3.01, 0.99, -0.5, 0.2],
            mode: .uint8
        )
        #expect(ok.passed)
        #expect(ok.maxAbs == 0.0)
        #expect(ok.firstTokenKL < EvalThresholds.preprocessFirstTokenKLMax)

        let badPixel = try LumineEval.evaluatePreprocessingParity(
            refPixels: [10, 20, 30],
            candPixels: [10, 21, 30],
            refFirstTokenLogits: [2.0, 0.0],
            candFirstTokenLogits: [2.0, 0.0],
            mode: .uint8
        )
        #expect(!badPixel.passed)
        #expect(!badPixel.pixelPassed)
        #expect(badPixel.maxAbs == 1.0)
    }

    @Test("Preprocessing float32 1-LSB passes, >1-LSB fails, and KL >= 0.005 fails")
    func preprocessingFloatAndKLBreach() throws {
        let ulpHalf = LumineEval.float32ULP(0.5)
        let ok = try LumineEval.evaluatePreprocessingParity(
            refPixels: [0.5, 1.0],
            candPixels: [0.5 + ulpHalf, 1.0],
            refFirstTokenLogits: [2.0, 0.0],
            candFirstTokenLogits: [2.0, 0.0],
            mode: .float
        )
        #expect(ok.passed)

        let badFloat = try LumineEval.evaluatePreprocessingParity(
            refPixels: [0.5, 1.0],
            candPixels: [0.5 + 3.0 * ulpHalf, 1.0],
            refFirstTokenLogits: [2.0, 0.0],
            candFirstTokenLogits: [2.0, 0.0],
            mode: .float
        )
        #expect(!badFloat.passed)
        #expect(!badFloat.pixelPassed)

        let badKL = try LumineEval.evaluatePreprocessingParity(
            refPixels: [100, 200],
            candPixels: [100, 200],
            refFirstTokenLogits: [2.0, 0.0, 0.0],
            candFirstTokenLogits: [1.6, 0.3, 0.1],
            mode: .uint8
        )
        #expect(badKL.pixelPassed)
        #expect(!badKL.klPassed)
        #expect(!badKL.passed)
        #expect(badKL.firstTokenKL >= EvalThresholds.preprocessFirstTokenKLMax)
    }

    @Test("BF16 parity Top-1 >= 0.99 and mean KL < 0.02 pass and breach checks")
    func bf16ParityPassAndBreaches() throws {
        // 99/100 Top-1 agreement (99.0%) and tiny KL -> pass.
        let refPass = Array(repeating: [4.0, 1.0, 0.0], count: 99) + [[1.01, 1.00, 0.0]]
        let candPass = Array(repeating: [4.0, 1.0, 0.0], count: 99) + [[1.00, 1.01, 0.0]]
        let ok = try LumineEval.evaluateBF16Parity(refLogitsPerFrame: refPass, candLogitsPerFrame: candPass)
        #expect(ok.passed)
        #expect(abs(ok.top1Agreement - 0.99) < 1e-9)
        #expect(ok.meanKL < EvalThresholds.bf16MeanKLMax)

        // 98/100 Top-1 agreement (98.0% < 99.0%) -> fail.
        let refLowTop1 = Array(repeating: [4.0, 1.0, 0.0], count: 98) + Array(repeating: [1.01, 1.00, 0.0], count: 2)
        let candLowTop1 = Array(repeating: [4.0, 1.0, 0.0], count: 98) + Array(repeating: [1.00, 1.01, 0.0], count: 2)
        let badTop1 = try LumineEval.evaluateBF16Parity(refLogitsPerFrame: refLowTop1, candLogitsPerFrame: candLowTop1)
        #expect(!badTop1.top1Passed)
        #expect(!badTop1.passed)

        // 100% Top-1 agreement but mean KL >= 0.02 -> fail.
        let refHighKL = Array(repeating: [3.0, 0.0, 0.0], count: 10)
        let candHighKL = Array(repeating: [1.5, 1.0, 0.5], count: 10)
        let badKL = try LumineEval.evaluateBF16Parity(refLogitsPerFrame: refHighKL, candLogitsPerFrame: candHighKL)
        #expect(badKL.top1Passed)
        #expect(!badKL.klPassed)
        #expect(!badKL.passed)
        #expect(badKL.meanKL >= EvalThresholds.bf16MeanKLMax)
    }

    @Test("150-step BF16 drift passes, catches KL >= 0.03, and catches NaN/Inf")
    func bf16DriftPassBreachAndNonFinite() throws {
        let ref = Array(repeating: [3.0, 1.0, -1.0], count: 150)
        let candOK = Array(repeating: [2.95, 1.02, -0.98], count: 150)
        let ok = try LumineEval.evaluateBF16Drift(
            recomputeLogitsSteps: ref,
            sashLogitsSteps: candOK,
            minSteps: 150
        )
        #expect(ok.passed)
        #expect(!ok.hasNonFinite)
        #expect(ok.maxKL < EvalThresholds.bf16DriftKLMax)

        // Drift breach on step 150.
        var candDrift = candOK
        candDrift[149] = [1.0, 2.0, 0.0]
        let badDrift = try LumineEval.evaluateBF16Drift(
            recomputeLogitsSteps: ref,
            sashLogitsSteps: candDrift,
            minSteps: 150
        )
        #expect(!badDrift.passed)
        #expect(!badDrift.klPassed)
        #expect(badDrift.maxKL >= EvalThresholds.bf16DriftKLMax)

        // NaN injected at step 120.
        var candNaN = candOK
        candNaN[120] = [Double.nan, 1.0, -1.0]
        let badNaN = try LumineEval.evaluateBF16Drift(
            recomputeLogitsSteps: ref,
            sashLogitsSteps: candNaN,
            minSteps: 150
        )
        #expect(!badNaN.passed)
        #expect(badNaN.hasNonFinite)

        // Inf injected at step 149.
        var candInf = candOK
        candInf[149] = [Double.infinity, 1.0, -1.0]
        let badInf = try LumineEval.evaluateBF16Drift(
            recomputeLogitsSteps: ref,
            sashLogitsSteps: candInf,
            minSteps: 150
        )
        #expect(!badInf.passed)
        #expect(badInf.hasNonFinite)
    }

    @Test("AWQ mixed_4_6 quantization gates: grammar, 6-slice Jaccard, mouse MAE, cosine")
    func awqQuantizationGates() throws {
        let sixW = Array(repeating: ["W"], count: 6)
        let slicesRef = [["W"], ["W"], ["W", "SHIFT"], ["W"], [], []]
        let validRaw = "<|action_start|>100 20 0<|action_end|>"

        let ref = [
            ActionTurn(dx: 100, dy: 20, wheel: 0, keys: slicesRef, raw: validRaw),
            ActionTurn(dx: 0, dy: 0, wheel: 0, keys: Array(repeating: [], count: 6), raw: validRaw),
        ]
        let candOK = [
            ActionTurn(dx: 103, dy: 21, wheel: 0, keys: slicesRef, raw: validRaw),
            ActionTurn(dx: 0, dy: 0, wheel: 0, keys: Array(repeating: [], count: 6), raw: validRaw),
        ]
        let ok = try LumineEval.evaluateAWQQuantizationParity(refActions: ref, candActions: candOK)
        #expect(ok.passed)
        #expect(ok.grammarValidRate == 1.0)
        #expect(ok.keyJaccard == 1.0)
        #expect(ok.mouseMAEXY <= EvalThresholds.awqMouseMAEMaxPx)
        #expect(ok.mouseDirectionCosine >= EvalThresholds.awqMouseCosineMin)

        // Grammar invalid (unclosed action tag) -> fail.
        let badGrammar = try LumineEval.evaluateAWQQuantizationParity(
            refActions: [ActionTurn(dx: 10, dy: 0, keys: sixW, raw: validRaw)],
            candActions: [ActionTurn(dx: 10, dy: 0, keys: sixW, raw: "<|action_start|>10 0 0")]
        )
        #expect(!badGrammar.grammarPassed)
        #expect(!badGrammar.passed)

        // 5/6 slice Jaccard (0.8333 < 0.90) -> fail.
        let badJaccard = try LumineEval.evaluateAWQQuantizationParity(
            refActions: [ActionTurn(dx: 50, dy: 0, keys: sixW)],
            candActions: [ActionTurn(dx: 50, dy: 0, keys: [["W"], ["W"], ["W"], ["W"], ["W"], []])]
        )
        #expect(badJaccard.grammarPassed)
        #expect(!badJaccard.keyJaccardPassed)
        #expect(!badJaccard.passed)

        // Mouse MAE > 8 px -> fail.
        let badMAE = try LumineEval.evaluateAWQQuantizationParity(
            refActions: [ActionTurn(dx: 100, dy: 0, keys: sixW)],
            candActions: [ActionTurn(dx: 109, dy: 0, keys: sixW)]
        )
        #expect(!badMAE.mouseMAEPassed)
        #expect(!badMAE.passed)
        #expect(badMAE.mouseMAEDx == 9.0)

        // Mouse direction cosine < 0.96 (orthogonal 4px vector: passes MAE <= 8px, fails cosine) -> fail.
        let badCosine = try LumineEval.evaluateAWQQuantizationParity(
            refActions: [ActionTurn(dx: 4, dy: 0, keys: sixW)],
            candActions: [ActionTurn(dx: 0, dy: 4, keys: sixW)]
        )
        #expect(badCosine.mouseMAEPassed)
        #expect(!badCosine.mouseCosinePassed)
        #expect(!badCosine.passed)
        #expect(abs(badCosine.mouseDirectionCosine) < 1e-9)
    }

    @Test("Thermal throughput decay <= 20%, 1000-step soak memory, and 200-frame dataset manifest")
    func thermalSoakAndDatasetValidation() throws {
        let thermalOK = try LumineEval.evaluateThermalDecay(baselineThroughput: 5.0, sustainedThroughput: 4.0)
        #expect(thermalOK.passed)
        #expect(abs(thermalOK.throughputDecay - 0.20) < 1e-9)

        let thermalBad = try LumineEval.evaluateThermalDecay(baselineThroughput: 5.0, sustainedThroughput: 3.95)
        #expect(!thermalBad.passed)
        #expect(thermalBad.throughputDecay > EvalThresholds.thermalDecayMax)

        let stableRSS = (0..<1000).map { 8192.0 + Double($0 % 5) }
        let soakOK = try LumineEval.evaluateSoakMemory(rssMBSamples: stableRSS, minSteps: 1000)
        #expect(soakOK.passed)

        let leakingRSS = (0..<1000).map { 8192.0 + 0.5 * Double($0) }
        let soakBad = try LumineEval.evaluateSoakMemory(rssMBSamples: leakingRSS, minSteps: 1000)
        #expect(!soakBad.passed)

        // Verify dataset.schema.json parses cleanly and manifest validator enforces 100 PC + 100 iOS frames.
        let schemaURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("dataset.schema.json")
        let schemaData = try Data(contentsOf: schemaURL)
        let schemaObj = try #require(try JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        #expect(schemaObj["$schema"] as? String == "https://json-schema.org/draft/2020-12/schema")

        func makeFrames(count: Int) -> [DatasetFrame] {
            let cats = EvalThresholds.datasetCategories
            return (0..<count).map { i in
                let cat = cats[i % cats.count]
                return DatasetFrame(
                    frameIndex: i,
                    timestampMs: i * 200,
                    category: cat,
                    imagePath: String(format: "frames/f_%04d.png", i),
                    imageSha256: String(repeating: "a", count: 64),
                    width: 800,
                    height: 448,
                    forceThinking: cat == "force_thinking"
                )
            }
        }

        let summary = DatasetSummary(
            totalFrames: 200,
            pcFrames: 100,
            iosMacoverFrames: 100,
            categoryCounts: DatasetCategoryCounts(
                exploration: 40,
                camera_combat: 40,
                ui_click: 40,
                loading_black: 40,
                force_thinking: 40
            )
        )
        let validManifest = EvalDatasetManifest(
            datasetId: "lumine2-parity-v1",
            createdAt: "2026-12-07T00:00:00Z",
            summary: summary,
            sequences: [
                DatasetSequence(
                    sequenceId: "pc-seq-01",
                    source: "pc_reference",
                    gameId: "generic-arpg",
                    resolutionTier: "448p",
                    systemPromptSha256: String(repeating: "b", count: 64),
                    instruction: "Follow the main quest marker.",
                    frames: makeFrames(count: 100)
                ),
                DatasetSequence(
                    sequenceId: "ios-seq-01",
                    source: "ios_macover",
                    gameId: "generic-arpg",
                    resolutionTier: "448p",
                    systemPromptSha256: String(repeating: "b", count: 64),
                    instruction: "Follow the main quest marker.",
                    frames: makeFrames(count: 100)
                ),
            ]
        )
        let validCheck = LumineEval.validateDatasetManifest(validManifest)
        #expect(validCheck.valid, "Unexpected errors: \(validCheck.errors)")

        // Drop 1 frame from iOS -> must fail 200-frame invariant.
        let shortManifest = EvalDatasetManifest(
            datasetId: "lumine2-parity-v1",
            createdAt: "2026-12-07T00:00:00Z",
            summary: summary,
            sequences: [
                validManifest.sequences[0],
                DatasetSequence(
                    sequenceId: "ios-seq-01",
                    source: "ios_macover",
                    gameId: "generic-arpg",
                    resolutionTier: "448p",
                    systemPromptSha256: String(repeating: "b", count: 64),
                    instruction: "Follow the main quest marker.",
                    frames: Array(validManifest.sequences[1].frames.dropLast())
                ),
            ]
        )
        let invalidCheck = LumineEval.validateDatasetManifest(shortManifest)
        #expect(!invalidCheck.valid)
        #expect(!invalidCheck.errors.isEmpty)
    }

    @Test("Aggregate evaluateAllGates passes when every gate satisfies ML-ADR-0007")
    func aggregateAllGates() throws {
        let sixW = Array(repeating: ["W"], count: 6)
        let input = EvalReportInput(
            preprocessing: EvalReportInput.PreprocessingSection(
                mode: .uint8,
                floatLSBTol: nil,
                refPixels: [1, 2, 3],
                candPixels: [1, 2, 3],
                refFirstTokenLogits: [3.0, 0.0],
                candFirstTokenLogits: [3.0, 0.0]
            ),
            bf16Parity: EvalReportInput.BF16ParitySection(
                refLogitsPerFrame: Array(repeating: [3.0, 0.0], count: 10),
                candLogitsPerFrame: Array(repeating: [3.0, 0.0], count: 10)
            ),
            bf16Drift: EvalReportInput.BF16DriftSection(
                recomputeLogitsSteps: Array(repeating: [3.0, 0.0], count: 150),
                sashLogitsSteps: Array(repeating: [2.99, 0.01], count: 150),
                minSteps: 150
            ),
            awqQuantization: EvalReportInput.AWQSection(
                refActions: [ActionTurn(dx: 10, dy: 0, keys: sixW)],
                candActions: [ActionTurn(dx: 11, dy: 0, keys: sixW)]
            ),
            thermal: EvalReportInput.ThermalSection(
                baselineThroughput: 4.0,
                sustainedThroughput: 3.6,
                durationMinutes: 15.0
            ),
            soakMemory: EvalReportInput.SoakSection(
                rssMBSamples: Array(repeating: 8000.0, count: 1000),
                maxNetGrowthMB: 64.0,
                minSteps: 1000
            )
        )
        let output = try LumineEval.evaluateAllGates(input)
        #expect(output.passed)
        #expect(output.preprocessing?.passed == true)
        #expect(output.bf16Parity?.passed == true)
        #expect(output.bf16Drift?.passed == true)
        #expect(output.awqQuantization?.passed == true)
        #expect(output.thermal?.passed == true)
        #expect(output.soakMemory?.passed == true)
    }
}
