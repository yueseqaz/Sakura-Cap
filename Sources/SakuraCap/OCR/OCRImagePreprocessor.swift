// [INPUT]: 依赖 CoreGraphics/AppKit 读取像素并生成 Vision 切片。
// [OUTPUT]: 提供小图放大补齐、长图补边与重叠切片，以及切片坐标回映原始图。
// [POS]: OCR 与条码识别的前处理层，worker 在调用 Vision 前统一走这里。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import CoreGraphics

enum OCRImagePreprocessor {
    struct Slice {
        let image: CGImage
        let sliceSize: CGSize
        let cropOrigin: CGPoint
        let baseSize: CGSize
        let originalSize: CGSize
        let scale: CGFloat
        let baseOffset: CGPoint

        /// 将切片内归一化（左上原点）坐标回映到原始图片归一化坐标。
        func originalNormalizedRect(fromSliceNormalized rect: CGRect) -> CGRect? {
            guard sliceSize.width > 0, sliceSize.height > 0,
                  baseSize.width > 0, baseSize.height > 0,
                  originalSize.width > 0, originalSize.height > 0,
                  scale > 0 else { return nil }
            let baseX = rect.minX * sliceSize.width + cropOrigin.x
            let baseY = rect.minY * sliceSize.height + cropOrigin.y
            let baseW = rect.width * sliceSize.width
            let baseH = rect.height * sliceSize.height
            let origX = (baseX - baseOffset.x) / scale
            let origY = (baseY - baseOffset.y) / scale
            let origW = baseW / scale
            let origH = baseH / scale
            let rect = CGRect(x: origX / originalSize.width,
                              y: origY / originalSize.height,
                              width: origW / originalSize.width,
                              height: origH / originalSize.height)
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let clipped = rect.intersection(unit)
            guard !clipped.isNull, clipped.width > 0.001, clipped.height > 0.001 else { return nil }
            return clipped
        }
    }

    struct Prepared {
        let baseImage: CGImage
        let slices: [Slice]
        let originalSize: CGSize
    }

    /// 预生成基础图与识别切片：
    /// - 小图放大到约 120px 最短边（最多 6x），四周用采样到的同色补边；
    /// - 长竖图只在上下补边，长横图不补边；
    /// - 长短边比 >6 时按长边切成重叠条带，避免整张超高图直接送 Vision；
    /// - 其余正常图片保持单切片。
    static func prepare(_ image: CGImage) -> Prepared {
        let originalW = image.width, originalH = image.height
        guard originalW > 0, originalH > 0 else {
            let slice = Slice(image: image, sliceSize: .zero, cropOrigin: .zero,
                              baseSize: .zero, originalSize: .zero, scale: 1, baseOffset: .zero)
            return Prepared(baseImage: image, slices: [slice], originalSize: .zero)
        }
        let originalSize = CGSize(width: originalW, height: originalH)
        let maxSide = max(originalW, originalH)
        let minSide = min(originalW, originalH)
        let aspect = CGFloat(maxSide) / CGFloat(minSide)

        var scale: CGFloat = 1
        var offset = CGPoint.zero
        var baseW = originalW
        var baseH = originalH
        var padSmall = false
        var padVertical = false

        if aspect > 6 {
            // 长图：只对竖长图上下补边，避免 Vision 把贴边文字当成被裁断。
            if originalH > originalW {
                padVertical = true
                let pad = max(16, min(64, originalW / 16))
                offset = CGPoint(x: 0, y: CGFloat(pad))
                baseH = originalH + pad * 2
            }
        } else if minSide <= 200 {
            padSmall = true
            let factor = max(2, Int(ceil(120.0 / Double(minSide))))
            scale = CGFloat(min(6, factor))
            let pad = max(12, min(64, Int(Double(minSide) * 0.08 * Double(scale))))
            let maxScaledSide = max(1, 4096 - 2 * pad)
            if CGFloat(maxSide) * scale > CGFloat(maxScaledSide) {
                scale = max(1, CGFloat(maxScaledSide) / CGFloat(maxSide))
            }
            let scaledW = max(1, Int((CGFloat(originalW) * scale).rounded()))
            let scaledH = max(1, Int((CGFloat(originalH) * scale).rounded()))
            offset = CGPoint(x: CGFloat(pad), y: CGFloat(pad))
            baseW = scaledW + pad * 2
            baseH = scaledH + pad * 2
        }

        let base: CGImage
        if scale == 1 && offset == .zero {
            base = image
        } else {
            let bg = borderColor(of: image)
            guard let context = CGContext(data: nil, width: baseW, height: baseH,
                                          bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                let slice = Slice(image: image, sliceSize: originalSize, cropOrigin: .zero,
                                  baseSize: originalSize, originalSize: originalSize,
                                  scale: 1, baseOffset: .zero)
                return Prepared(baseImage: image, slices: [slice], originalSize: originalSize)
            }
            context.setFillColor(bg)
            context.fill(CGRect(x: 0, y: 0, width: baseW, height: baseH))
            context.interpolationQuality = .high
            let drawSize = CGSize(width: CGFloat(originalW) * scale, height: CGFloat(originalH) * scale)
            context.draw(image, in: CGRect(origin: offset, size: drawSize))
            base = context.makeImage() ?? image
        }

        let baseSize = CGSize(width: base.width, height: base.height)
        let baseAspect = CGFloat(max(base.width, base.height)) / CGFloat(max(1, min(base.width, base.height)))
        var slices: [Slice] = []

        if baseAspect > 6 {
            if base.height > base.width {
                slices = verticalSlices(base: base, baseSize: baseSize, originalSize: originalSize,
                                        scale: scale, baseOffset: offset)
            } else {
                slices = horizontalSlices(base: base, baseSize: baseSize, originalSize: originalSize,
                                          scale: scale, baseOffset: offset)
            }
        }
        if slices.isEmpty {
            slices = [Slice(image: base, sliceSize: baseSize, cropOrigin: .zero,
                            baseSize: baseSize, originalSize: originalSize,
                            scale: scale, baseOffset: offset)]
        }
        _ = padSmall; _ = padVertical
        return Prepared(baseImage: base, slices: slices, originalSize: originalSize)
    }

    private static func verticalSlices(base: CGImage, baseSize: CGSize, originalSize: CGSize,
                                       scale: CGFloat, baseOffset: CGPoint) -> [Slice] {
        let short = CGFloat(base.width)
        let long = CGFloat(base.height)
        let target = max(short * 2.5, 360)
        let sliceLength = max(1, min(4096, min(long * 0.75, target)))
        let overlap = min(sliceLength * 0.4, max(32, sliceLength * 0.1))
        let step = max(1, sliceLength - overlap)
        var slices: [Slice] = []
        var y: CGFloat = 0
        while y < long - 0.5 {
            let length = min(sliceLength, long - y)
            let rect = CGRect(x: 0, y: y, width: baseSize.width, height: length).integral
            if let crop = base.cropping(to: rect) {
                slices.append(Slice(image: crop,
                                    sliceSize: CGSize(width: rect.width, height: rect.height),
                                    cropOrigin: rect.origin, baseSize: baseSize,
                                    originalSize: originalSize, scale: scale, baseOffset: baseOffset))
            }
            if y + length >= long - 0.5 { break }
            y += CGFloat(step)
        }
        return slices
    }

    private static func horizontalSlices(base: CGImage, baseSize: CGSize, originalSize: CGSize,
                                         scale: CGFloat, baseOffset: CGPoint) -> [Slice] {
        let short = CGFloat(base.height)
        let long = CGFloat(base.width)
        let target = max(short * 2.5, 360)
        let sliceLength = max(1, min(4096, min(long * 0.75, target)))
        let overlap = min(sliceLength * 0.4, max(32, sliceLength * 0.1))
        let step = max(1, sliceLength - overlap)
        var slices: [Slice] = []
        var x: CGFloat = 0
        while x < long - 0.5 {
            let length = min(sliceLength, long - x)
            let rect = CGRect(x: x, y: 0, width: length, height: baseSize.height).integral
            if let crop = base.cropping(to: rect) {
                slices.append(Slice(image: crop,
                                    sliceSize: CGSize(width: rect.width, height: rect.height),
                                    cropOrigin: rect.origin, baseSize: baseSize,
                                    originalSize: originalSize, scale: scale, baseOffset: baseOffset))
            }
            if x + length >= long - 0.5 { break }
            x += CGFloat(step)
        }
        return slices
    }

    /// 采样图片边缘平均色作为补边颜色，保持与截图背景一致。
    private static func borderColor(of image: CGImage) -> CGColor {
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let sampled: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(data: base, width: size, height: size,
                                          bitsPerComponent: 8, bytesPerRow: size * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard sampled else { return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) }
        var r = 0, g = 0, b = 0, count = 0
        for y in 0..<size {
            for x in 0..<size where x == 0 || y == 0 || x == size - 1 || y == size - 1 {
                let offset = (y * size + x) * 4
                r += Int(pixels[offset])
                g += Int(pixels[offset + 1])
                b += Int(pixels[offset + 2])
                count += 1
            }
        }
        guard count > 0 else { return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1) }
        return CGColor(srgbRed: CGFloat(r) / CGFloat(count * 255),
                       green: CGFloat(g) / CGFloat(count * 255),
                       blue: CGFloat(b) / CGFloat(count * 255),
                       alpha: 1)
    }
}
