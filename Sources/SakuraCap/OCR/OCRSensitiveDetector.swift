// [INPUT]: 依赖 Vision OCR 结果与 CoreImage 增强滤镜。
// [OUTPUT]: 检测邮箱、手机号、银行卡与 API Key 等敏感字段并返回归一化遮盖区域。
// [POS]: OCR 的自动脱敏检测器，原图与增强图各识别一遍后取并集。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import CoreImage
import CoreGraphics
import Foundation

enum OCRSensitiveDetector {
    struct Region {
        let kind: String
        /// 归一化原始图片坐标（左上原点）。
        let bounds: CGRect
    }

    private struct Pattern {
        let kind: String
        let regex: NSRegularExpression
        let group: Int
        let validate: ((String) -> Bool)?
    }

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private static let patterns: [Pattern] = {
        let definitions: [(String, String, Int, ((String) -> Bool)?)] = [
            ("email", #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, 0, nil),
            // OCR 常把 @ 认成 0：同样按邮箱遮盖，避免同一邮箱一处认对、另一处漏网。
            ("email", #"[A-Za-z0-9._%+\-]+[0@][A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, 0, nil),
            ("phone", #"(?<![0-9])1[3-9][0-9][ -]?[0-9]{4}[ -]?[0-9]{4}(?![0-9])"#, 0, nil),
            ("phone", #"(?<![0-9])0[0-9]{2,3}[- ]?[0-9]{7,8}(?![0-9])"#, 0, nil),
            ("phone", #"(?<![0-9])\+[0-9]{1,3}[ -]?[0-9]{6,14}(?![0-9])"#, 0, nil),
            ("phone", #"(?<![0-9])\([0-9]{3}\)[ -]?[0-9]{3}[- ][0-9]{4}(?![0-9])"#, 0, nil),
            ("card", #"(?<![0-9])(?:[0-9][ -]?){12,18}[0-9](?![0-9])"#, 0, { luhnValid($0) }),
            ("secret", #"(?:sk|pk|rk)-(?:proj-)?[A-Za-z0-9_-]{16,}"#, 0, nil),
            ("secret", #"AKIA[0-9A-Z]{16}"#, 0, nil),
            ("secret", #"gh[pousr]_[A-Za-z0-9]{20,}"#, 0, nil),
            ("secret", #"github_pat_[A-Za-z0-9_]{20,}"#, 0, nil),
            ("secret", #"AIza[0-9A-Za-z_\-]{20,}"#, 0, nil),
            ("secret", #"xox[baprs]-[A-Za-z0-9\-]{10,}"#, 0, nil),
            ("secret", #"eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, 0, nil),
            ("secret", #"(?i)Bearer[ \t]+([A-Za-z0-9._~+/=\-]{8,})"#, 1, nil),
            ("secret", #"(?i)(?:api[_ -]?key|secret|password|passwd|access[_ -]?token|auth[_ -]?token|private[_ -]?key)\s*[:=：]\s*["'`]?([A-Za-z0-9_\-./+=!@#$%^&*]{6,})["'`]?"#, 1, nil)
        ]
        return definitions.compactMap { kind, pattern, group, validate in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return Pattern(kind: kind, regex: regex, group: group, validate: validate)
        }
    }()

    /// 离线检测：扫描原图与增强图，合并去重后返回待遮盖区域。
    static func detect(in image: CGImage) async -> [Region] {
        var allLines: [OCR.Line] = []
        switch await OCR.recognizeLines(image) {
        case .lines(let lines): allLines.append(contentsOf: lines)
        case .failed(let error):
            Log.app.error("脱敏原图 OCR 失败: \(error.localizedDescription, privacy: .public)")
        }
        if let enhanced = enhancedImage(image) {
            switch await OCR.recognizeLines(enhanced) {
            case .lines(let lines): allLines.append(contentsOf: lines)
            case .failed(let error):
                Log.app.error("脱敏增强图 OCR 失败: \(error.localizedDescription, privacy: .public)")
            }
        }
        return detect(lines: allLines)
    }

    /// 从已识别的文字行里匹配敏感字段并换算为归一化框。
    static func detect(lines: [OCR.Line]) -> [Region] {
        var regions: [Region] = []
        for line in lines {
            let ns = line.text as NSString
            let total = ns.length
            guard total > 0, line.bounds.width > 0, line.bounds.height > 0 else { continue }
            for pattern in patterns {
                let matches = pattern.regex.matches(in: line.text, range: NSRange(location: 0, length: total))
                for match in matches {
                    guard pattern.group < match.numberOfRanges else { continue }
                    let range = match.range(at: pattern.group)
                    guard range.location != NSNotFound, range.length > 0 else { continue }
                    let value = ns.substring(with: range)
                    if let validate = pattern.validate, !validate(value) { continue }
                    guard let box = normalizedBox(range: range, in: line, total: total) else { continue }
                    if regions.contains(where: { overlapRatio($0.bounds, box) > 0.5 }) { continue }
                    regions.append(Region(kind: pattern.kind, bounds: box))
                }
            }
        }
        return regions.sorted {
            if abs($0.bounds.midY - $1.bounds.midY) > 0.01 { return $0.bounds.midY < $1.bounds.midY }
            return $0.bounds.minX < $1.bounds.minX
        }
    }

    /// 对比度增强图：与原图保持相同像素尺寸，归一化坐标可直接共用。
    static func enhancedImage(_ image: CGImage) -> CGImage? {
        guard let filter = CIFilter(name: "CIColorControls") else { return nil }
        let input = CIImage(cgImage: image)
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(1.6, forKey: kCIInputContrastKey)
        filter.setValue(0.04, forKey: kCIInputBrightnessKey)
        filter.setValue(0.0, forKey: kCIInputSaturationKey)
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return ciContext.createCGImage(output, from: input.extent)
    }

    private static func normalizedBox(range: NSRange, in line: OCR.Line, total: Int) -> CGRect? {
        let startFraction = CGFloat(range.location) / CGFloat(total)
        let endFraction = CGFloat(range.location + range.length) / CGFloat(total)
        let lineBox = line.bounds
        var box = CGRect(x: lineBox.minX + lineBox.width * startFraction,
                         y: lineBox.minY,
                         width: lineBox.width * max(0.02, endFraction - startFraction),
                         height: lineBox.height)
        box = box.insetBy(dx: -max(0.002, lineBox.height * 0.15),
                          dy: -lineBox.height * 0.15)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clipped = box.intersection(unit)
        guard !clipped.isNull, clipped.width > 0.001, clipped.height > 0.001 else { return nil }
        return clipped
    }

    private static func overlapRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let smaller = min(a.width * a.height, b.width * b.height)
        return smaller > 0 ? (intersection.width * intersection.height) / smaller : 0
    }

    private static func luhnValid(_ raw: String) -> Bool {
        let digits = raw.compactMap { $0.wholeNumberValue }
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        for (index, digit) in digits.reversed().enumerated() {
            if index % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}
