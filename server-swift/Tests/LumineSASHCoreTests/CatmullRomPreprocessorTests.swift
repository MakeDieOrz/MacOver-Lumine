// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import Foundation
import Testing
@testable import LumineSASHCore

@Suite("Catmull-Rom Preprocessor Tests")
struct CatmullRomPreprocessorTests {
    @Test("smart_resize rounds to factor 32 and preserves valid aspect bounds")
    func smartResize() throws {
        let r448 = try CatmullRomPreprocessor.smartResize(height: 1080, width: 1920, factor: 32)
        #expect(r448.width % 32 == 0)
        #expect(r448.height % 32 == 0)

        let rSmall = try CatmullRomPreprocessor.smartResize(height: 120, width: 160, factor: 32, minPixels: 65_536)
        #expect(rSmall.width * rSmall.height >= 65_536)
        #expect(rSmall.width % 32 == 0 && rSmall.height % 32 == 0)
    }

    @Test("Catmull-Rom a=-0.5 anti-aliased uint8 resize preserves constant images bit-exact")
    func constantImageDC() throws {
        let src = CatmullRomPreprocessor.DecodedImage(
            width: 128,
            height: 96,
            rgb: Array(repeating: 173, count: 128 * 96 * 3)
        )
        let resized = try CatmullRomPreprocessor.resizeBicubicAntialiasUint8(src, targetWidth: 64, targetHeight: 32)
        #expect(resized.width == 64 && resized.height == 32)
        #expect(resized.rgb.allSatisfy { $0 == 173 })
    }

    @Test("prepareFrame outputs exact Qwen3VL patch shape [gridT*gridH*gridW, C*T*P*P]")
    func prepareFrameShape() throws {
        let w = 640
        let h = 448
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                rgb[idx] = UInt8((x * 255) / (w - 1))
                rgb[idx + 1] = UInt8((y * 255) / (h - 1))
                rgb[idx + 2] = 128
            }
        }
        let img = CatmullRomPreprocessor.DecodedImage(width: w, height: h, rgb: rgb)
        let prepared = try CatmullRomPreprocessor.prepareFrame(
            image: img,
            config: CatmullRomPreprocessor.PreprocessorConfig(
                patchSize: 16,
                temporalPatchSize: 2,
                mergeSize: 2,
                imageMean: [0.5, 0.5, 0.5],
                imageStd: [0.5, 0.5, 0.5],
                minPixels: 65_536,
                maxPixels: 800 * 448
            )
        )
        #expect(prepared.gridTHW.t == 1)
        #expect(prepared.patches.dim(0) == prepared.gridTHW.product)
        #expect(prepared.patches.dim(1) == 3 * 2 * 16 * 16)
        #expect(prepared.imageTokenCount == prepared.gridTHW.product / 4)
    }
}
