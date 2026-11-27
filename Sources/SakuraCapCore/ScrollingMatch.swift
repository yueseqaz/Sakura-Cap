import CoreGraphics

/// 长截图垂直重叠匹配纯算法，供主程序与单元测试共享。
public enum ScrollingMatch {
    public static func gray(_ image: CGImage, sampleWidth: Int = 60) -> [UInt8] {
        let height = image.height
        guard height > 0, let ctx = CGContext(data: nil, width: sampleWidth, height: height,
                                              bitsPerComponent: 8, bytesPerRow: sampleWidth,
                                              space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: height))
        guard let data = ctx.data else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: sampleWidth * height))
    }

    /// 在 next 里找到 prev 底部的重叠。
    /// 返回 (shift, score, score0)：shift=0 表示没滚动/没把握；score0 是 shift=0 的静止基线。
    /// 逐行打分后取截尾均值（去掉最差 25% 的行），固定顶栏/悬浮元素不再左右总分。
    public static func bestVerticalShift(prev: [UInt8], next: [UInt8], width: Int, height: Int) -> (shift: Int, score: Int, score0: Int) {
        guard !prev.isEmpty, !next.isEmpty, prev.count >= width * height, next.count >= width * height else { return (0, .max, .max) }
        let maxShift = Int(Double(height) * 0.75) // 允许更快滚动（至少 25% 重叠）
        var bestShift = 0
        var bestScore = Int.max
        var score0 = Int.max
        var shift = 0 // 从 0 开始，静止画面才能正确匹配为 0
        while shift <= maxShift {
            var rowScores: [Int] = []
            // Ignore the extreme bottom/top bands where fixed toolbars and
            // chat composers commonly stay pinned during scrolling.
            var y = max(shift, Int(Double(height) * 0.10))
            let endY = Int(Double(height) * 0.88)
            while y < endY {
                let py = y * width
                let ny = (y - shift) * width
                var diff = 0
                var x = 0
                while x < width {
                    diff += abs(Int(prev[py + x]) - Int(next[ny + x]))
                    x += 1
                }
                rowScores.append(diff / width)
                y += 6
            }
            if !rowScores.isEmpty {
                rowScores.sort()
                let keep = max(1, rowScores.count * 3 / 4)
                let score = rowScores.prefix(keep).reduce(0, +) / keep
                if shift == 0 { score0 = score }
                if score < bestScore { bestScore = score; bestShift = shift }
            }
            shift += 2
        }
        return (bestShift, bestScore, score0)
    }

    /// 纵向均值模糊（5-tap）：洗掉 Retina 非整数滚动落点造成的亚像素差。
    /// 不模糊的话，半像素位移的匹配分数会超过阈值、被误判成"没滚动"。
    public static func blurVertical(_ g: [UInt8], width: Int, height: Int, radius: Int = 2) -> [UInt8] {
        guard height > 2 * radius + 1 else { return g }
        var out = [UInt8](repeating: 0, count: g.count)
        for y in 0..<height {
            let lo = max(0, y - radius)
            let hi = min(height - 1, y + radius)
            for x in 0..<width {
                var sum = 0
                for yy in lo...hi { sum += Int(g[yy * width + x]) }
                out[y * width + x] = UInt8(sum / (hi - lo + 1))
            }
        }
        return out
    }

    public static func isReliable(match: (shift: Int, score: Int, score0: Int), height: Int) -> Bool {
        guard match.shift >= 3, match.shift < height - 8 else { return false }
        return match.score <= 10 || match.score < match.score0 - match.score
    }
}
