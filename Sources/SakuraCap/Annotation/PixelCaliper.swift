// [INPUT]: 依赖 CoreGraphics 位图与标注画布像素坐标。
// [OUTPUT]: 提供四向像素卡尺测距结果、RGBA 像素采样器与边界扫描算法。
// [POS]: 标注画布测量工具的核心像素分析层，对齐 MSnip 的像素卡尺并支持前端 CSS 换算展示。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import CoreGraphics
import Foundation

/// 四向像素卡尺测距结果（物理像素坐标，左上角原点）。
struct PixelCaliperResult: Equatable {
    let originX: Int
    let originY: Int
    /// 左/右/上/下四个方向上距离最近色差边界的内侧终点像素坐标（含自身）。
    let leftPx: Int
    let rightPx: Int
    let topPx: Int
    let bottomPx: Int
    let hitLeft: Bool
    let hitRight: Bool
    let hitTop: Bool
    let hitBottom: Bool

    var widthPx: Int { max(1, rightPx - leftPx + 1) }
    var heightPx: Int { max(1, bottomPx - topPx + 1) }
}

/// 一次性把 CGImage 栅格化为紧凑 RGBA8 缓冲，供鼠标移动时零拷贝采样。
final class PixelSampler {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0, w <= 32_768, h <= 32_768 else { return nil }
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        let rendered = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress,
                                          width: w,
                                          height: h,
                                          bitsPerComponent: 8,
                                          bytesPerRow: w * 4,
                                          space: colorSpace,
                                          bitmapInfo: bitmapInfo.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard rendered else { return nil }
        self.width = w
        self.height = h
        self.pixels = buffer
    }

    /// 从物理像素 (px, py) 向左右上下扫描，遇到色差边界即停。
    func measure(atX px: Int, y py: Int,
                 originThreshold: Int = 26,
                 stepThreshold: Int = 22) -> PixelCaliperResult? {
        guard width >= 2, height >= 2 else { return nil }
        let cx = min(max(0, px), width - 1)
        let cy = min(max(0, py), height - 1)
        return pixels.withUnsafeBufferPointer { buf in
            let rowBytes = width * 4
            let originIndex = (cy * width + cx) * 4
            let r0 = Int(buf[originIndex])
            let g0 = Int(buf[originIndex + 1])
            let b0 = Int(buf[originIndex + 2])

            func cast(dx: Int, dy: Int) -> (coord: Int, hit: Bool) {
                var x = cx
                var y = cy
                var prevR = r0, prevG = g0, prevB = b0
                let step = dx != 0 ? 4 : rowBytes
                var index = originIndex
                while true {
                    let nx = x + dx
                    let ny = y + dy
                    if nx < 0 || nx >= width || ny < 0 || ny >= height {
                        return (dx != 0 ? x : y, false)
                    }
                    index += step
                    let r = Int(buf[index])
                    let g = Int(buf[index + 1])
                    let b = Int(buf[index + 2])
                    let diffOrigin = abs(r - r0) + abs(g - g0) + abs(b - b0)
                    let diffStep = abs(r - prevR) + abs(g - prevG) + abs(b - prevB)
                    if diffOrigin >= originThreshold || diffStep >= stepThreshold {
                        return (dx != 0 ? x : y, true)
                    }
                    x = nx
                    y = ny
                    prevR = r; prevG = g; prevB = b
                }
            }

            let left = cast(dx: -1, dy: 0)
            let right = cast(dx: 1, dy: 0)
            let top = cast(dx: 0, dy: -1)
            let bottom = cast(dx: 0, dy: 1)
            return PixelCaliperResult(
                originX: cx,
                originY: cy,
                leftPx: left.coord,
                rightPx: right.coord,
                topPx: top.coord,
                bottomPx: bottom.coord,
                hitLeft: left.hit,
                hitRight: right.hit,
                hitTop: top.hit,
                hitBottom: bottom.hit
            )
        }
    }

    func hexString(px: Int, py: Int) -> String {
        let x = min(max(0, px), width - 1)
        let y = min(max(0, py), height - 1)
        let index = (y * width + x) * 4
        return String(format: "#%02X%02X%02X", Int(pixels[index]), Int(pixels[index + 1]), Int(pixels[index + 2]))
    }
}
