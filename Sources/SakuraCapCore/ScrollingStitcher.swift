// [INPUT]: 依赖 CoreGraphics 与 ScrollingMatch 的灰度/模糊工具。
// [OUTPUT]: 提供长截图的垂直匹配、固定页眉页脚与侧栏检测、条带拼接与合并图。
// [POS]: 长截图核心逻辑，主程序与离线回归脚本共用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import CoreGraphics

public enum ScrollingStitchOutcome: Equatable, Sendable {
    case initialized
    case appended(delta: Int)
    case ignoredNoMovement(boundary: Bool)
    case alignmentFailed
    case heightLimit
}

/// 一帧的采样结果：灰度只保留窄条，原图仅用于裁条带。
public struct ScrollingFrame {
    public let image: CGImage
    public let gray: [UInt8]
    public let sampleWidth: Int
    public let height: Int

    public init(image: CGImage, sampleWidth: Int = 96) {
        self.image = image
        let raw = ScrollingMatch.gray(image, sampleWidth: sampleWidth)
        self.sampleWidth = sampleWidth
        self.height = raw.isEmpty ? 0 : raw.count / sampleWidth
        self.gray = ScrollingMatch.blurVertical(raw, width: sampleWidth, height: height)
    }
}

public struct ScrollingMatchResult: Sendable {
    public let delta: Int
    public let confident: Bool
    public let reason: String
}

/// 按 Rockshot 的思路实现：
/// - 固定页眉/页脚与静态侧栏用多帧投票识别，只在内容区比对；
/// - 候选位移用整段重叠逐行验证，空白页按滚轮预期距离前进；
/// - 底部保留一段"未确认尾部"，等它滚上来再提交，页脚只在末尾出现一次。
public final class ScrollingStitcher {
    public let sampleWidth: Int
    public let maxHeight: Int
    private let minDelta = 6
    /// 底部至少留多少像素不提交：固定输入框、滚动条、渐隐都在这段里
    private let minimumClearance = 80

    private struct Strip {
        let image: CGImage
        let height: Int
    }

    private var strips: [Strip] = []
    public private(set) var outputHeight = 0
    public private(set) var width = 0
    private var lastFrame: ScrollingFrame?
    private var previousFrame: ScrollingFrame?
    private var mergedCache: CGImage?

    private var headVotes: [Int] = []
    private var footVotes: [Int] = []
    private var leftVotes: [Int] = []
    private var rightVotes: [Int] = []
    private var voteRounds = 0
    private let freezeRounds = 8
    public private(set) var headerBand = 0
    public private(set) var footerBand = 0
    public private(set) var leftBand = 0
    public private(set) var rightBand = 0

    public init(sampleWidth: Int = 96, maxHeight: Int = 32768) {
        self.sampleWidth = sampleWidth
        self.maxHeight = maxHeight
    }

    public func reset() {
        strips.removeAll()
        outputHeight = 0
        width = 0
        lastFrame = nil
        previousFrame = nil
        mergedCache = nil
        headVotes = []; footVotes = []; leftVotes = []; rightVotes = []
        voteRounds = 0
        headerBand = 0; footerBand = 0; leftBand = 0; rightBand = 0
    }

    // MARK: - 匹配

    /// 当前帧与上一提交帧在内容区是否基本没有变化（用于判断到底/未移动）。
    public func isUnchanged(_ next: ScrollingFrame) -> Bool {
        guard let prev = lastFrame, prev.height == next.height, next.height > 8 else { return false }
        let h = next.height
        let top = min(h / 3, max(headerBand, Int(Double(h) * 0.04)))
        let bottom = min(h / 3, max(footerBand, Int(Double(h) * 0.04)))
        let left = min(sampleWidth / 2, max(leftBand, 2))
        let right = min(sampleWidth / 2, max(rightBand, 2))
        let contentBottom = max(top + 4, h - bottom)
        let columns = max(2, sampleWidth - left - right)
        var visible = 0, same = 0
        var y = top
        while y < contentBottom {
            if rowContrast(prev.gray, row: y * sampleWidth, left: left, columns: columns) >= 10 {
                visible += 1
                if rowDifference(prev.gray, y * sampleWidth, next.gray, y * sampleWidth,
                                 left: left, columns: columns) <= 12 {
                    same += 1
                }
            }
            y += 2
        }
        guard visible >= 3 else {
            // 低对比度页面（大面积纯色/渐变）：没有可投票的对比行时退回平均像素差判断
            var sum = 0, count = 0
            var y = top
            while y < contentBottom {
                let row = y * sampleWidth
                for x in stride(from: left, to: left + columns, by: 2) {
                    sum += abs(Int(prev.gray[row + x]) - Int(next.gray[row + x]))
                    count += 1
                }
                y += 2
            }
            return count > 0 && Double(sum) / Double(count) <= 6
        }
        return Double(same) / Double(visible) >= 0.9
    }

    /// 只做匹配，不落库：手动模式用它显示"还要滚多少"。
    public func match(_ next: ScrollingFrame, expectedDelta: Int? = nil) -> ScrollingMatchResult {
        guard let prev = lastFrame, prev.height == next.height, next.height > 8 else {
            return ScrollingMatchResult(delta: 0, confident: false, reason: "no-base")
        }
        if isUnchanged(next) {
            return ScrollingMatchResult(delta: 0, confident: false, reason: "no-movement")
        }
        let h = next.height
        let top = min(h / 3, max(headerBand, Int(Double(h) * 0.04)))
        let bottom = min(h / 3, max(footerBand, Int(Double(h) * 0.04)))
        let left = min(sampleWidth / 2, max(leftBand, 2))
        let right = min(sampleWidth / 2, max(rightBand, 2))
        let contentTop = top
        let contentBottom = max(contentTop + 4, h - bottom)
        let columns = max(2, sampleWidth - left - right)

        var low = minDelta
        var high = h - contentTop - 8
        if let expectedDelta, expectedDelta > 8 {
            low = max(minDelta, Int(Double(expectedDelta) * 0.5))
            high = min(high, Int(Double(expectedDelta) * 1.6))
        }
        guard high > low else {
            return ScrollingMatchResult(delta: 0, confident: false, reason: "range")
        }

        var best = (delta: 0, agree: 0.0, contrast: 0, diff: Double.infinity)
        var delta = low
        while delta <= high {
            let limit = contentBottom - delta
            guard limit > contentTop + 6 else { break }
            var contrastRows = 0, agreeRows = 0
            var diffSum = 0, diffCount = 0
            var y = contentTop
            while y < limit {
                let rowPrev = (y + delta) * sampleWidth
                let rowNext = y * sampleWidth
                if rowContrast(prev.gray, row: rowPrev, left: left, columns: columns) >= 14 {
                    contrastRows += 1
                    let diff = rowDifference(prev.gray, rowPrev, next.gray, rowNext, left: left, columns: columns)
                    diffSum += diff
                    diffCount += 1
                    if diff <= 24 { agreeRows += 1 }
                }
                y += 2
            }
            if contrastRows >= 3 {
                let agree = Double(agreeRows) / Double(contrastRows)
                let diff = diffCount > 0 ? Double(diffSum) / Double(diffCount) : Double.infinity
                if agree > best.agree + 0.001 || (abs(agree - best.agree) <= 0.001 && diff < best.diff) {
                    best = (delta, agree, contrastRows, diff)
                }
            }
            delta += 2
        }

        if best.contrast < 3 {
            // 空白页：没有可判定的内容，按预期距离前进（最多一屏）
            if let expectedDelta, expectedDelta > minDelta, expectedDelta < h - contentTop {
                return ScrollingMatchResult(delta: expectedDelta, confident: true, reason: "blank")
            }
            return ScrollingMatchResult(delta: 0, confident: false, reason: "blank")
        }
        if best.agree >= 0.5 {
            return ScrollingMatchResult(delta: best.delta, confident: true, reason: "verified")
        }
        if best.delta == 0 { return ScrollingMatchResult(delta: 0, confident: false, reason: "no-movement") }
        return ScrollingMatchResult(delta: best.delta, confident: false, reason: "weak")
    }

    /// 提交一帧；匹配不可靠时保留上一帧等待下一次。
    public func append(_ frame: ScrollingFrame, expectedDelta: Int? = nil) -> ScrollingStitchOutcome {
        guard frame.height > 8 else { return .alignmentFailed }
        if lastFrame == nil {
            let h = frame.height
            let clearance = min(h / 3, minimumClearance)
            let keep = max(1, h - clearance)
            strips = [Strip(image: crop(frame.image, y: 0, height: keep), height: keep)]
            width = frame.image.width
            outputHeight = keep
            lastFrame = frame
            previousFrame = nil
            mergedCache = nil
            return .initialized
        }
        let match = match(frame, expectedDelta: expectedDelta)
        guard match.confident else {
            return match.reason == "no-movement"
                ? .ignoredNoMovement(boundary: expectedDelta == nil)
                : .alignmentFailed
        }
        let delta = match.delta
        guard delta >= minDelta else { return .ignoredNoMovement(boundary: false) }
        guard outputHeight + delta <= maxHeight else { return .heightLimit }

        // 先投票再裁条带：第二段起就能按已识别的页脚前进
        if let prev = lastFrame { vote(for: prev, and: frame, delta: delta) }
        let h = frame.height
        let clearance = min(h / 3, max(footerBand, minimumClearance))
        let stripTop = h - clearance - delta
        guard stripTop >= min(headerBand, h / 4) + 4 else {
            return .alignmentFailed // 重叠太少，等下一次
        }
        let height = delta
        strips.append(Strip(image: crop(frame.image, y: stripTop, height: height), height: height))
        outputHeight += height
        previousFrame = lastFrame
        lastFrame = frame
        mergedCache = nil
        return .appended(delta: height)
    }

    // MARK: - 输出

    public func mergedImage() -> CGImage? {
        if let mergedCache { return mergedCache }
        guard outputHeight > 0, width > 0, let last = lastFrame else { return nil }
        let footer = footerImage()
        let tail = tailImage()
        let total = outputHeight + (tail?.height ?? 0) + (footer == nil ? 0 : footerBand)
        guard let ctx = CGContext(data: nil, width: width, height: total,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        var yFromTop = 0
        for strip in strips {
            let drawY = total - yFromTop - strip.height
            ctx.draw(strip.image, in: CGRect(x: 0, y: CGFloat(drawY), width: CGFloat(width), height: CGFloat(strip.height)))
            yFromTop += strip.height
        }
        if let tail {
            let drawY = total - yFromTop - tail.height
            ctx.draw(tail.image, in: CGRect(x: 0, y: CGFloat(drawY), width: CGFloat(width), height: CGFloat(tail.height)))
            yFromTop += tail.height
        }
        if let footer {
            ctx.draw(footer, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(footerBand)))
        }
        mergedCache = ctx.makeImage()
        return mergedCache
    }

    public func previewImage(maxPixelWidth: CGFloat) -> CGImage? {
        guard let merged = mergedImage(), CGFloat(merged.width) > maxPixelWidth else { return mergedImage() }
        let scale = maxPixelWidth / CGFloat(merged.width)
        let h = max(1, Int((CGFloat(merged.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: Int(maxPixelWidth), height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return mergedImage() }
        ctx.interpolationQuality = .low
        ctx.draw(merged, in: CGRect(x: 0, y: 0, width: maxPixelWidth, height: CGFloat(h)))
        return ctx.makeImage()
    }

    /// 撤销最后一段：恢复上一帧作为匹配基准，避免丢掉锚点。
    public func undo() -> Bool {
        guard strips.count > 1, let previous = previousFrame else { return false }
        let removed = strips.removeLast()
        outputHeight -= removed.height
        lastFrame = previous
        previousFrame = nil
        mergedCache = nil
        return true
    }

    // MARK: - 内部

    /// 尚未提交的尾部：最后一帧底部、页脚之上的内容。
    private func tailImage() -> Strip? {
        guard let last = lastFrame else { return nil }
        let clearance = min(last.height / 3, max(footerBand, minimumClearance))
        let top = last.height - clearance
        let end = last.height - footerBand
        guard end > top else { return nil }
        guard let image = last.image.cropping(to: CGRect(x: 0, y: top, width: last.image.width, height: end - top)) else { return nil }
        return Strip(image: image, height: end - top)
    }

    private func footerImage() -> CGImage? {
        guard footerBand > 0, let last = lastFrame, last.image.height >= footerBand else { return nil }
        return last.image.cropping(to: CGRect(x: 0, y: last.image.height - footerBand,
                                              width: last.image.width, height: footerBand))
    }

    private func crop(_ image: CGImage, y: Int, height: Int) -> CGImage {
        let rect = CGRect(x: 0, y: y, width: image.width, height: max(1, height)).integral
        return image.cropping(to: rect) ?? image
    }

    private func rowContrast(_ gray: [UInt8], row: Int, left: Int, columns: Int) -> Int {
        var lo = 255, hi = 0
        for x in 0..<columns {
            let value = Int(gray[row + left + x])
            if value < lo { lo = value }
            if value > hi { hi = value }
        }
        return hi - lo
    }

    private func rowDifference(_ a: [UInt8], _ ra: Int, _ b: [UInt8], _ rb: Int, left: Int, columns: Int) -> Int {
        var sum = 0
        for x in 0..<columns { sum += abs(Int(a[ra + left + x]) - Int(b[rb + left + x])) }
        return sum / max(1, columns)
    }

    /// 固定行判据：这行在滚动后本应变化（页面上方还有内容），却和上一帧完全一样。
    /// 纯色工具栏也能识别，空白区域不会误判（它滚动前后本来就一样）。
    private func vote(for prev: ScrollingFrame, and next: ScrollingFrame, delta: Int) {
        guard prev.height == next.height, delta > 4 else { return }
        let h = prev.height
        let w = sampleWidth
        if headVotes.count != h {
            headVotes = Array(repeating: 0, count: h)
            footVotes = Array(repeating: 0, count: h)
        }
        if leftVotes.count != w {
            leftVotes = Array(repeating: 0, count: w)
            rightVotes = Array(repeating: 0, count: w)
        }
        func wouldChange(row y: Int) -> Bool {
            // 底部 delta 行在滚动后是新露出来的内容，本来就和上一帧不同；
            // 它们若和上一帧一模一样，说明是固定底栏。
            if y + delta >= h { return true }
            return rowDifference(prev.gray, y * w, prev.gray, (y + delta) * w, left: 2, columns: w - 4) > 10
        }
        func unchanged(row: Int) -> Bool {
            rowDifference(prev.gray, row * w, next.gray, row * w, left: 2, columns: w - 4) <= 10
        }

        for y in 0..<max(1, h / 3) where wouldChange(row: y) && unchanged(row: y) { headVotes[y] += 1 }
        for y in (h - h / 3)..<h where wouldChange(row: y) && unchanged(row: y) { footVotes[y] += 1 }

        let top = h / 4, bottom = max(top + 4, h - h / 4)
        func columnStatic(_ x: Int) -> Bool {
            var changed = 0, same = 0, count = 0
            for y in stride(from: top, to: bottom - delta, by: 4) {
                let a = Int(prev.gray[y * w + x])
                let shifted = Int(prev.gray[(y + delta) * w + x])
                let b = Int(next.gray[y * w + x])
                if abs(a - shifted) > 10 { changed += 1 }
                if abs(a - b) <= 10 { same += 1 }
                count += 1
            }
            guard count > 0 else { return false }
            return Double(changed) / Double(count) > 0.4 && Double(same) / Double(count) > 0.7
        }
        for x in 0..<max(1, w * 45 / 100) where columnStatic(x) { leftVotes[x] += 1 }
        for x in max(0, w - w * 45 / 100)..<w where columnStatic(x) { rightVotes[x] += 1 }

        voteRounds += 1
        guard voteRounds >= 2, voteRounds <= freezeRounds else { return }
        let need = max(2, Int(ceil(Double(voteRounds) * 0.6)))
        var band = 0
        while band < h / 3, headVotes[band] >= need { band += 1 }
        headerBand = max(headerBand, band)
        band = 0
        while band < h / 3, footVotes[h - 1 - band] >= need { band += 1 }
        footerBand = max(footerBand, band)
        let columnNeed = max(2, Int(ceil(Double(voteRounds) * 0.7)))
        band = 0
        while band < w * 45 / 100, leftVotes[band] >= columnNeed { band += 1 }
        leftBand = max(leftBand, band)
        band = 0
        while band < w * 45 / 100, rightVotes[w - 1 - band] >= columnNeed { band += 1 }
        rightBand = max(rightBand, band)
    }
}
