// Copyright (c) 2026 MakeDieOrz Contributors
// Licensed under the Apache License, Version 2.0.

import CoreGraphics
import Foundation
import ImageIO
import MLX
import MLXLMCommon

/// CPU `uint8` anti-aliased Catmull-Rom (`a = -0.5`) image preprocessor matching
/// HuggingFace `Qwen2VLImageProcessorFast` / PyTorch `BICUBIC` (`antialias=True`).
/// Deliberately avoids `CoreImage` / `Qwen3VLProcessor` resizing (ML-ADR-0005).
public enum CatmullRomPreprocessor {
    public struct PreprocessorConfig: Sendable, Codable {
        public let patchSize: Int
        public let temporalPatchSize: Int
        public let mergeSize: Int
        public let imageMean: [Float]
        public let imageStd: [Float]
        public let minPixels: Int
        public let maxPixels: Int

        public init(
            patchSize: Int = 16,
            temporalPatchSize: Int = 2,
            mergeSize: Int = 2,
            imageMean: [Float] = [0.5, 0.5, 0.5],
            imageStd: [Float] = [0.5, 0.5, 0.5],
            minPixels: Int = 65_536,
            maxPixels: Int = 16_777_216
        ) {
            self.patchSize = patchSize
            self.temporalPatchSize = temporalPatchSize
            self.mergeSize = mergeSize
            self.imageMean = imageMean
            self.imageStd = imageStd
            self.minPixels = minPixels
            self.maxPixels = maxPixels
        }

        public static func load(from url: URL) throws -> PreprocessorConfig {
            let data = try Data(contentsOf: url)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return PreprocessorConfig()
            }
            let size = json["size"] as? [String: Any]
            let patchSize = (json["patch_size"] as? Int) ?? 16
            let temporalPatchSize = (json["temporal_patch_size"] as? Int) ?? 2
            let mergeSize = (json["merge_size"] as? Int) ?? 2
            let mean = (json["image_mean"] as? [NSNumber])?.map { $0.floatValue } ?? [0.5, 0.5, 0.5]
            let std = (json["image_std"] as? [NSNumber])?.map { $0.floatValue } ?? [0.5, 0.5, 0.5]
            let minPixels =
                (json["min_pixels"] as? Int)
                ?? (size?["min_pixels"] as? Int)
                ?? (size?["shortest_edge"] as? Int)
                ?? 65_536
            let maxPixels =
                (json["max_pixels"] as? Int)
                ?? (size?["max_pixels"] as? Int)
                ?? (size?["longest_edge"] as? Int)
                ?? 16_777_216
            return PreprocessorConfig(
                patchSize: patchSize,
                temporalPatchSize: temporalPatchSize,
                mergeSize: mergeSize,
                imageMean: mean.count == 3 ? mean : [0.5, 0.5, 0.5],
                imageStd: std.count == 3 ? std : [0.5, 0.5, 0.5],
                minPixels: minPixels,
                maxPixels: maxPixels
            )
        }
    }

    public struct DecodedImage: Sendable, Equatable {
        public let width: Int
        public let height: Int
        /// Packed RGB `uint8` row-major buffer (`height * width * 3` bytes).
        public let rgb: [UInt8]

        public init(width: Int, height: Int, rgb: [UInt8]) {
            self.width = width
            self.height = height
            self.rgb = rgb
        }
    }

    public struct PreparedFrame: @unchecked Sendable {
        public let resizedRGB: DecodedImage
        public let patches: MLXArray
        public let gridTHW: THW
        public let imageTokenCount: Int
    }

    /// Decode base64 data URL or raw base64 PNG/JPEG image into sRGB packed RGB `uint8` bytes.
    public static func decodeDataURLToRGB(_ urlString: String) throws -> DecodedImage {
        let base64Part: String
        if urlString.hasPrefix("data:") {
            guard let comma = urlString.firstIndex(of: ",") else {
                throw PreprocessorError.invalidDataURL
            }
            base64Part = String(urlString[urlString.index(after: comma)...])
        } else {
            base64Part = urlString
        }
        guard let rawData = Data(base64Encoded: base64Part, options: [.ignoreUnknownCharacters]),
              !rawData.isEmpty else {
            throw PreprocessorError.invalidBase64
        }
        return try decodeImageDataToRGB(rawData)
    }

    /// Decode raw PNG/JPEG/TIFF bytes via ImageIO into sRGB packed RGB `uint8` bytes.
    public static func decodeImageDataToRGB(_ data: Data) throws -> DecodedImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw PreprocessorError.decodeFailed
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw PreprocessorError.decodeFailed
        }

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw PreprocessorError.decodeFailed
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        let drew = rgba.withUnsafeMutableBytes { bufPtr -> Bool in
            guard let ctx = CGContext(
                data: bufPtr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: srgb,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else {
            throw PreprocessorError.decodeFailed
        }

        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        let pixelCount = width * height
        rgba.withUnsafeBufferPointer { src in
            rgb.withUnsafeMutableBufferPointer { dst in
                for i in 0..<pixelCount {
                    dst[i * 3] = src[i * 4]
                    dst[i * 3 + 1] = src[i * 4 + 1]
                    dst[i * 3 + 2] = src[i * 4 + 2]
                }
            }
        }
        return DecodedImage(width: width, height: height, rgb: rgb)
    }

    /// HuggingFace `Qwen2VLImageProcessorFast.smart_resize` target dimensions.
    public static func smartResize(
        height: Int,
        width: Int,
        factor: Int = 32,
        minPixels: Int = 65_536,
        maxPixels: Int = 16_777_216
    ) throws -> (height: Int, width: Int) {
        guard height > 0, width > 0, factor > 0 else {
            throw PreprocessorError.invalidDimensions(width: width, height: height)
        }
        let aspect = Double(max(height, width)) / Double(min(height, width))
        guard aspect <= 200.0 else {
            throw PreprocessorError.invalidAspectRatio(aspect)
        }

        func roundToFactor(_ value: Int) -> Int {
            max(factor, Int((Double(value) / Double(factor)).rounded(.toNearestOrEven)) * factor)
        }

        var hBar = roundToFactor(height)
        var wBar = roundToFactor(width)
        if hBar * wBar > maxPixels {
            let beta = (Double(height * width) / Double(maxPixels)).squareRoot()
            hBar = max(factor, Int(floor(Double(height) / beta / Double(factor))) * factor)
            wBar = max(factor, Int(floor(Double(width) / beta / Double(factor))) * factor)
        } else if hBar * wBar < minPixels {
            let beta = (Double(minPixels) / Double(height * width)).squareRoot()
            hBar = Int(ceil(Double(height) * beta / Double(factor))) * factor
            wBar = Int(ceil(Double(width) * beta / Double(factor))) * factor
        }
        return (height: max(factor, hBar), width: max(factor, wBar))
    }

    /// Keys Catmull-Rom cubic kernel (`a = -0.5`).
    @inline(__always)
    public static func catmullRomWeight(_ distance: Double) -> Double {
        let x = abs(distance)
        if x < 1.0 {
            return ((1.5 * x - 2.5) * x) * x + 1.0
        } else if x < 2.0 {
            return ((-0.5 * x + 2.5) * x - 4.0) * x + 2.0
        }
        return 0.0
    }

    /// Anti-aliased separable bicubic (`a = -0.5`) resize on CPU operating on exact `uint8` pixels.
    public static func resizeBicubicAntialiasUint8(
        _ image: DecodedImage,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> DecodedImage {
        guard targetWidth > 0, targetHeight > 0 else {
            throw PreprocessorError.invalidDimensions(width: targetWidth, height: targetHeight)
        }
        if image.width == targetWidth && image.height == targetHeight {
            return image
        }

        let srcW = image.width
        let srcH = image.height
        let xWeights = computeResampleWeights(srcSize: srcW, dstSize: targetWidth)
        let yWeights = computeResampleWeights(srcSize: srcH, dstSize: targetHeight)

        // Horizontal pass into Float64 intermediate preserves precision before vertical pass + uint8 rounding.
        var horiz = [Double](repeating: 0.0, count: srcH * targetWidth * 3)
        image.rgb.withUnsafeBufferPointer { src in
            horiz.withUnsafeMutableBufferPointer { dst in
                for y in 0..<srcH {
                    let rowSrcBase = y * srcW * 3
                    let rowDstBase = y * targetWidth * 3
                    for dx in 0..<targetWidth {
                        let span = xWeights[dx]
                        var r = 0.0
                        var g = 0.0
                        var b = 0.0
                        for i in 0..<span.weights.count {
                            let sx = span.start + i
                            let w = span.weights[i]
                            let idx = rowSrcBase + sx * 3
                            r += Double(src[idx]) * w
                            g += Double(src[idx + 1]) * w
                            b += Double(src[idx + 2]) * w
                        }
                        let outIdx = rowDstBase + dx * 3
                        dst[outIdx] = r
                        dst[outIdx + 1] = g
                        dst[outIdx + 2] = b
                    }
                }
            }
        }

        var outRGB = [UInt8](repeating: 0, count: targetHeight * targetWidth * 3)
        horiz.withUnsafeBufferPointer { hBuf in
            outRGB.withUnsafeMutableBufferPointer { dst in
                for dy in 0..<targetHeight {
                    let span = yWeights[dy]
                    let rowDstBase = dy * targetWidth * 3
                    for dx in 0..<targetWidth {
                        var r = 0.0
                        var g = 0.0
                        var b = 0.0
                        for i in 0..<span.weights.count {
                            let sy = span.start + i
                            let w = span.weights[i]
                            let idx = (sy * targetWidth + dx) * 3
                            r += hBuf[idx] * w
                            g += hBuf[idx + 1] * w
                            b += hBuf[idx + 2] * w
                        }
                        let outIdx = rowDstBase + dx * 3
                        dst[outIdx] = clampUint8(r)
                        dst[outIdx + 1] = clampUint8(g)
                        dst[outIdx + 2] = clampUint8(b)
                    }
                }
            }
        }

        return DecodedImage(width: targetWidth, height: targetHeight, rgb: outRGB)
    }

    /// Full preprocessing pipeline: anti-aliased Catmull-Rom uint8 resize -> normalization -> Qwen3VL patchify.
    public static func prepareFrame(
        image: DecodedImage,
        config: PreprocessorConfig = PreprocessorConfig(),
        maxPixelsOverride: Int? = nil
    ) throws -> PreparedFrame {
        let factor = config.patchSize * config.mergeSize
        let maxPx = maxPixelsOverride ?? config.maxPixels
        let target = try smartResize(
            height: image.height,
            width: image.width,
            factor: factor,
            minPixels: config.minPixels,
            maxPixels: maxPx
        )
        let resized = try resizeBicubicAntialiasUint8(
            image,
            targetWidth: target.width,
            targetHeight: target.height
        )

        let height = resized.height
        let width = resized.width
        let mean0 = config.imageMean[0]
        let mean1 = config.imageMean[1]
        let mean2 = config.imageMean[2]
        let invStd0 = 1.0 / (255.0 * config.imageStd[0])
        let invStd1 = 1.0 / (255.0 * config.imageStd[1])
        let invStd2 = 1.0 / (255.0 * config.imageStd[2])
        let meanNorm0 = mean0 / config.imageStd[0]
        let meanNorm1 = mean1 / config.imageStd[1]
        let meanNorm2 = mean2 / config.imageStd[2]

        let patchSize = config.patchSize
        let mergeSize = config.mergeSize
        let temporalPatchSize = config.temporalPatchSize
        let gridT = 1
        let gridH = height / patchSize
        let gridW = width / patchSize
        let mergeH = gridH / mergeSize
        let mergeW = gridW / mergeSize
        let numPatches = gridT * gridH * gridW
        let patchDim = 3 * temporalPatchSize * patchSize * patchSize

        // Normalize into Float32 CHW and duplicate across temporal_patch_size, then patchify matching QwenVL.patchify:
        // transpose order (gridT, mergeH, mergeW, mergeH_sub, mergeW_sub, channel, t_sub, patchH, patchW).
        var flat = [Float](repeating: 0, count: numPatches * patchDim)
        resized.rgb.withUnsafeBufferPointer { src in
            flat.withUnsafeMutableBufferPointer { dst in
                var outOffset = 0
                for mh in 0..<mergeH {
                    for mw in 0..<mergeW {
                        for sh in 0..<mergeSize {
                            for sw in 0..<mergeSize {
                                let py0 = (mh * mergeSize + sh) * patchSize
                                let px0 = (mw * mergeSize + sw) * patchSize
                                for c in 0..<3 {
                                    let scale = c == 0 ? invStd0 : (c == 1 ? invStd1 : invStd2)
                                    let bias = c == 0 ? meanNorm0 : (c == 1 ? meanNorm1 : meanNorm2)
                                    for _ in 0..<temporalPatchSize {
                                        for ph in 0..<patchSize {
                                            let rowStart = ((py0 + ph) * width + px0) * 3 + c
                                            for pw in 0..<patchSize {
                                                let pxVal = Float(src[rowStart + pw * 3])
                                                dst[outOffset] = pxVal * scale - bias
                                                outOffset += 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let patches = MLXArray(flat, [numPatches, patchDim])
        let thw = THW(gridT, gridH, gridW)
        let imageTokenCount = (gridT * gridH * gridW) / (mergeSize * mergeSize)
        return PreparedFrame(
            resizedRGB: resized,
            patches: patches,
            gridTHW: thw,
            imageTokenCount: imageTokenCount
        )
    }

    // MARK: - Private Resampling Helpers

    private struct WeightSpan {
        let start: Int
        let weights: [Double]
    }

    private static func computeResampleWeights(srcSize: Int, dstSize: Int) -> [WeightSpan] {
        let scale = Double(dstSize) / Double(srcSize)
        let filterScale = scale < 1.0 ? 1.0 / scale : 1.0
        let support = 2.0 * filterScale
        let invFilterScale = 1.0 / filterScale

        var spans: [WeightSpan] = []
        spans.reserveCapacity(dstSize)
        for dst in 0..<dstSize {
            let center = (Double(dst) + 0.5) / scale - 0.5
            let xmin = max(0, Int(floor(center - support + 0.5)))
            let xmax = min(srcSize - 1, Int(floor(center + support + 0.5)))
            var weights: [Double] = []
            weights.reserveCapacity(max(1, xmax - xmin + 1))
            var total = 0.0
            for src in xmin...xmax {
                let w = catmullRomWeight((Double(src) - center) * invFilterScale)
                weights.append(w)
                total += w
            }
            if total != 0.0 {
                let inv = 1.0 / total
                for i in 0..<weights.count {
                    weights[i] *= inv
                }
            } else {
                let clamped = min(max(Int(center.rounded()), 0), srcSize - 1)
                spans.append(WeightSpan(start: clamped, weights: [1.0]))
                continue
            }
            spans.append(WeightSpan(start: xmin, weights: weights))
        }
        return spans
    }

    @inline(__always)
    private static func clampUint8(_ value: Double) -> UInt8 {
        if value <= 0.0 { return 0 }
        if value >= 255.0 { return 255 }
        return UInt8(value.rounded(.toNearestOrEven))
    }
}

public enum PreprocessorError: Error, LocalizedError, Sendable {
    case invalidDataURL
    case invalidBase64
    case decodeFailed
    case invalidDimensions(width: Int, height: Int)
    case invalidAspectRatio(Double)

    public var errorDescription: String? {
        switch self {
        case .invalidDataURL:
            return "Malformed image data URL"
        case .invalidBase64:
            return "Invalid base64 image payload"
        case .decodeFailed:
            return "Failed to decode image frame"
        case .invalidDimensions(let w, let h):
            return "Invalid image dimensions \(w)x\(h)"
        case .invalidAspectRatio(let ratio):
            return "Unsupported image aspect ratio \(ratio)"
        }
    }
}
