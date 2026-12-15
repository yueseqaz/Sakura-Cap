import CoreGraphics
import Foundation
import AppKit

// 合成场景：一张长页面 + 固定顶栏 / 底部输入框，按步滚动喂给 ScrollingCaptureStitcher。
// 不需要屏幕录制权限，用来验证匹配、固定区域识别和条带拼接。

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print((ok ? "✅ " : "❌ ") + message)
    if !ok { failures += 1 }
}

let pageWidth = 400
let pageHeight = 3000
let viewport = 600
let headerHeight = 60
let footerHeight = 60
let contentHeight = viewport - headerHeight - footerHeight
let step = 150

func makePage() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: pageWidth * pageHeight * 4)
    for y in 0..<pageHeight {
        // 用哈希做非周期纹理：真实页面不会每 N 行重复，周期纹理会制造位移歧义
        var hash = UInt32(truncatingIfNeeded: y &* 2_654_435_761)
        hash ^= hash >> 13
        let base = 40 + Int(hash % 170)
        for x in 0..<pageWidth {
            let i = (y * pageWidth + x) * 4
            let stripe = (x * 7) % 70
            bytes[i] = UInt8(min(255, base + stripe / 2))
            bytes[i + 1] = UInt8(min(255, base))
            bytes[i + 2] = UInt8(max(0, base - stripe / 2))
            bytes[i + 3] = 255
        }
    }
    return bytes
}

func image(_ bytes: [UInt8], _ width: Int, _ height: Int) -> CGImage {
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false,
                   intent: .defaultIntent)!
}

let page = makePage()

/// 截一屏：中间显示页面的 [offset, offset + contentHeight)，顶栏和底栏固定。
func viewportImage(offset: Int, chrome: Bool) -> CGImage {
    var out = [UInt8](repeating: 255, count: pageWidth * viewport * 4)
    for y in 0..<viewport {
        for x in 0..<pageWidth {
            let i = (y * pageWidth + x) * 4
            if chrome, y < headerHeight {
                out[i] = 40; out[i + 1] = 90; out[i + 2] = 160; out[i + 3] = 255
            } else if chrome, y >= viewport - footerHeight {
                out[i] = 200; out[i + 1] = 60; out[i + 2] = 60; out[i + 3] = 255
            } else {
                let srcY = min(pageHeight - 1, offset + (chrome ? y - headerHeight : y))
                let s = (srcY * pageWidth + x) * 4
                out[i] = page[s]; out[i + 1] = page[s + 1]; out[i + 2] = page[s + 2]; out[i + 3] = 255
            }
        }
    }
    return image(out, pageWidth, viewport)
}

func run(chrome: Bool, steps: Int) -> (stitcher: ScrollingCaptureStitcher, outcomes: [ScrollingCaptureStitchOutcome]) {
    let stitcher = ScrollingCaptureStitcher()
    var outcomes: [ScrollingCaptureStitchOutcome] = []
    if let first = stitcher.start(with: viewportImage(offset: 0, chrome: chrome)) {
        outcomes.append(first.outcome)
    }
    for index in 1...steps {
        let offset = index * step
        let update = stitcher.append(
            viewportImage(offset: offset, chrome: chrome),
            maxOutputHeight: 32768,
            expectedSignedDeltaPixels: -step
        )
        if let update { outcomes.append(update.outcome) }
    }
    return (stitcher, outcomes)
}

func rgba(_ image: CGImage) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let ctx = CGContext(data: &bytes, width: image.width, height: image.height,
                        bitsPerComponent: 8, bytesPerRow: image.width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return bytes
}

// 场景一：没有固定顶栏/底栏，纯滚动
do {
    let steps = 8
    let (stitcher, outcomes) = run(chrome: false, steps: steps)
    let deltas = outcomes.compactMap { outcome -> Int? in
        if case .appended(let delta) = outcome { return delta }
        return nil
    }
    check(deltas.count == steps, "无固定栏：每步都拼接成功（\(deltas.count)/\(steps)）")
    check(deltas.allSatisfy { $0 == step }, "无固定栏：位移都等于滚动距离 \(step)（\(deltas)）")
    let expectedContent = viewport + steps * step
    check(abs(stitcher.outputHeight - expectedContent) <= step, "无固定栏：输出高度 \(stitcher.outputHeight) 接近期望 \(expectedContent)")
    guard let merged = stitcher.mergedImage() else {
        check(false, "无固定栏：能生成合并图")
        exit(1)
    }
    let actual = rgba(merged)
    var maxDiff = 0
    for y in 0..<min(merged.height, expectedContent) {
        for x in stride(from: 0, to: pageWidth, by: 9) {
            let a = (y * pageWidth + x) * 4
            let b = a
            maxDiff = max(maxDiff, abs(Int(actual[a]) - Int(page[b])))
        }
    }
    check(maxDiff <= 12, "无固定栏：合并图像素与页面一致（最大差 \(maxDiff)）")
}

// 场景二：顶部固定工具栏 + 底部固定输入框
do {
    let steps = 8
    let (stitcher, outcomes) = run(chrome: true, steps: steps)
    let deltas = outcomes.compactMap { outcome -> Int? in
        if case .appended(let delta) = outcome { return delta }
        return nil
    }
    check(deltas.count == steps, "固定栏：每步都拼接成功（\(deltas.count)/\(steps)）")
    check(deltas.allSatisfy { $0 == step }, "固定栏：位移不被顶栏/底栏带偏（\(deltas)）")
    guard let merged = stitcher.mergedImage() else {
        check(false, "固定栏：能生成合并图")
        exit(1)
    }
    let expectedContent = contentHeight + steps * step
    check(abs(stitcher.outputHeight - headerHeight - expectedContent) <= step,
          "固定栏：内容高度 \(stitcher.outputHeight - headerHeight) 接近期望 \(expectedContent)")
    let actual = rgba(merged)
    // 跳过顶部工具栏，逐行比对内容区
    var maxDiff = 0
    let contentStart = headerHeight
    let contentRows = min(stitcher.outputHeight - headerHeight, expectedContent)
    for row in stride(from: 0, to: contentRows, by: 11) {
        let y = contentStart + row
        guard y < merged.height else { break }
        let pageY = row
        for x in stride(from: 0, to: pageWidth, by: 9) {
            let a = (y * pageWidth + x) * 4
            let b = (pageY * pageWidth + x) * 4
            maxDiff = max(maxDiff, abs(Int(actual[a]) - Int(page[b])))
        }
    }
    check(maxDiff <= 24, "固定栏：内容区与页面一致（最大差 \(maxDiff)）")
    // 底部只有一段输入框
    let footerRow = merged.height - 10
    let footerPixel = (footerRow * pageWidth + 20) * 4
    check(actual[footerPixel] > 150 && actual[footerPixel + 1] < 100, "固定栏：底部保留一段输入框")
}

// 场景三：手动滚动不要求固定步长 / 停稳，任意位移都应确认
do {
    let stitcher = ScrollingCaptureStitcher()
    var outcomes: [ScrollingCaptureStitchOutcome] = []
    if let first = stitcher.start(with: viewportImage(offset: 0, chrome: false)) {
        outcomes.append(first.outcome)
    }
    var offset = 0
    let steps = [40, 300, 90, 250, 120, 200]
    for delta in steps {
        offset += delta
        if let update = stitcher.append(
            viewportImage(offset: offset, chrome: false),
            maxOutputHeight: 32768,
            expectedSignedDeltaPixels: -delta
        ) {
            outcomes.append(update.outcome)
        }
    }
    let deltas = outcomes.compactMap { outcome -> Int? in
        if case .appended(let delta) = outcome { return delta }
        return nil
    }
    check(deltas == steps, "变速滚动：任意位移都能拼接（\(deltas)）")
}

// 场景四：一次提交合并多帧桥接（用户快速滚动时环里的中间帧）
do {
    let stitcher = ScrollingCaptureStitcher()
    _ = stitcher.start(with: viewportImage(offset: 0, chrome: false))
    let offsets = [40, 90, 170, 260]
    let images = offsets.map { viewportImage(offset: $0, chrome: false) }
    let (update, accepted) = stitcher.appendBurst(
        images,
        maxOutputHeight: 32768,
        expectedSignedDeltaPixels: -260,
        renderMergedImage: false,
        settled: true
    )
    if case .appended(let delta) = update?.outcome {
        check(delta == 260, "多帧桥接：一次提交跨 260px（\(delta)）")
        check(accepted == images.count - 1, "多帧桥接：采用最新帧（\(String(describing: accepted))）")
    } else {
        check(false, "多帧桥接：应成功拼接（\(String(describing: update?.outcome))）")
    }
}

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
