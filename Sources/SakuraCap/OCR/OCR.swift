import AppKit
import CoreML
import CoreText
import ImageIO
import Vision
import VisionKit

/// 用系统 Vision 做离线文字识别（截图 OCR）。
enum OCR {
    /// 识别结果：区分「没识别到字」和「识别引擎出错」，
    /// 否则 macOS 的 TextRecognition/ANE 异常会伪装成「未识别到文字」，很难排查。
    enum Outcome {
        case text(String)
        case empty
        case failed(Error)
    }

    struct Line: Codable {
        let text: String
        /// Normalized image coordinates with a top-left origin.
        let bounds: CGRect
    }

    enum LinesOutcome {
        case lines([Line])
        case failed(Error)

        var plainText: Outcome {
            switch self {
            case .lines(let lines):
                return lines.isEmpty ? .empty : .text(lines.map(\.text).joined(separator: "\n"))
            case .failed(let error):
                return .failed(error)
            }
        }
    }

    private enum Backend: String {
        case automatic, cpu

        static var preferred: Self {
            // TextRecognition's E5RT path can fail repeatedly on macOS 26 and later.
            if #available(macOS 26.0, *) { return .cpu }
            return .automatic
        }

        var fallback: Self { self == .cpu ? .automatic : .cpu }
    }

    private enum ConfigurationError: Error { case cpuUnavailable }

    static func preparedImage(_ image: CGImage) -> CGImage {
        OCRImagePreprocessor.prepare(image).baseImage
    }

    static func recognize(_ image: CGImage) async -> Outcome {
        await recognizeLines(image).plainText
    }

    static func recognizeLines(_ image: CGImage) async -> LinesOutcome {
        let outcome = await Task.detached(priority: .userInitiated) {
            OCRWorker.recognize(image)
        }.value
        switch outcome {
        case .lines(let lines):
            if !lines.isEmpty { return outcome }
            // 主 Vision 结果为空时用系统 Live Text 兜底，尽量不让用户空手而归。
            if let fallback = await liveTextLines(image), !fallback.isEmpty {
                Log.app.notice("OCR 主识别为空，改用 Live Text 兜底")
                return .lines(fallback)
            }
            return outcome
        case .failed(let error):
            if let fallback = await liveTextLines(image), !fallback.isEmpty {
                Log.app.notice("OCR 主识别失败，改用 Live Text 兜底")
                return .lines(fallback)
            }
            return .failed(error)
        }
    }

    /// VisionKit Live Text 兜底：只取 transcript，不依赖 mediaanalysisd 的框图。
    private static func liveTextLines(_ image: CGImage) async -> [Line]? {
        guard #available(macOS 13.0, *), ImageAnalyzer.isSupported else { return nil }
        do {
            let analyzer = ImageAnalyzer()
            var configuration = ImageAnalyzer.Configuration(.text)
            configuration.locales = ["zh-Hans", "zh-Hant", "en-US"]
            let analysis = try await analyzer.analyze(image, orientation: .up, configuration: configuration)
            let transcript = analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { return [] }
            let parts = transcript
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !parts.isEmpty else { return [] }
            let count = CGFloat(parts.count)
            // Live Text 的 transcript 不暴露逐行边框；给顺序化估算框以便结果窗口可排版。
            return parts.enumerated().map { index, text in
                Line(text: text, bounds: CGRect(x: 0.02,
                                                y: CGFloat(index) / count,
                                                width: 0.96,
                                                height: 1 / count))
            }
        } catch {
            Log.app.error("Live Text 兜底失败: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // Only the persistent worker may initialize Vision's text runtime. Selecting
    // CPU compute stages does not prevent TextRecognition from using E5RT inside
    // the same process (confirmed by CPU + automatic failures in system logs).
    static func recognizeInWorker(_ image: CGImage) -> LinesOutcome {
        let prepared = OCRImagePreprocessor.prepare(image)
        var merged: [Line] = []
        var lastError: Error?
        var succeeded = false
        for slice in prepared.slices {
            do {
                let lines = try readTextWithFallback(from: slice.image)
                let mapped = lines.compactMap { line -> Line? in
                    guard let bounds = slice.originalNormalizedRect(fromSliceNormalized: line.bounds) else { return nil }
                    let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return Line(text: text, bounds: bounds)
                }
                merged.append(contentsOf: mapped)
                succeeded = true
            } catch {
                lastError = error
                Log.app.error("OCR 切片失败: \(describe(error), privacy: .public) slice=\(slice.image.width)x\(slice.image.height, privacy: .public)")
            }
        }
        if !succeeded, let lastError { return .failed(lastError) }
        let deduplicated = deduplicate(merged)
        return .lines(OCRTextFormatter.readingOrder(deduplicated))
    }

    private static func readTextWithFallback(from image: CGImage) throws -> [Line] {
        let preferred = Backend.preferred
        do {
            return try readText(from: image, backend: preferred)
        } catch {
            Log.app.error("OCR \(preferred.rawValue, privacy: .public) 失败: \(describe(error), privacy: .public) image=\(image.width)x\(image.height, privacy: .public)")
        }

        let fallback = preferred.fallback
        do {
            let lines = try readText(from: image, backend: fallback)
            Log.app.notice("OCR \(fallback.rawValue, privacy: .public) 重试成功")
            return lines
        } catch {
            Log.app.error("OCR \(fallback.rawValue, privacy: .public) 重试失败: \(describe(error), privacy: .public)")
        }
        // Revision 2 still supports Chinese + English in accurate mode; do
        // not use .fast as a fallback, since it does not support Chinese.
        do {
            let lines = try readText(from: image, backend: .cpu, revision: VNRecognizeTextRequestRevision2)
            Log.app.notice("OCR revision 2 CPU 重试成功")
            return lines
        } catch {
            Log.app.error("OCR revision 2 CPU 重试失败: \(describe(error), privacy: .public)")
            throw error
        }
    }

    private static func readText(from image: CGImage, backend: Backend, revision: Int? = nil) throws -> [Line] {
        let request = try makeRequest(backend: backend, revision: revision)
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            let rect = observation.boundingBox
            return Line(text: text, bounds: CGRect(x: rect.minX, y: 1 - rect.maxY,
                                                  width: rect.width, height: rect.height))
        }
    }

    /// 去重切片重叠区域里重复识别的同一行；保留文字更完整的一条。
    private static func deduplicate(_ lines: [Line]) -> [Line] {
        var result: [Line] = []
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let index = result.firstIndex(where: { intersectionOverUnion($0.bounds, line.bounds) > 0.35 }) {
                let existing = result[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count > existing.count { result[index] = line }
            } else {
                result.append(line)
            }
        }
        return result
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - intersectionArea
        return union > 0 ? intersectionArea / union : 0
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) code=\(ns.code): \(ns.localizedDescription)"
    }

    static func prewarm() {
        guard let context = CGContext(data: nil, width: 256, height: 128, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 128))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 24, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "识别 OCR", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                           .foregroundColor: CGColor(gray: 0, alpha: 1)]
        ))
        context.textPosition = CGPoint(x: 18, y: 53)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return }
        let started = Date()
        do {
            switch OCRWorker.recognize(image) {
            case .failed(let error): throw error
            case .lines: Log.app.debug("OCR 预热完成，耗时 \(Date().timeIntervalSince(started), privacy: .public)s")
            }
        } catch {
            Log.app.error("OCR 预热失败: \(describe(error), privacy: .public)")
        }
    }

    private static func makeRequest(backend: Backend, revision: Int? = nil) throws -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        if let revision { request.revision = revision }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        if backend == .cpu {
            if #available(macOS 14.0, *) {
                let stages = try request.supportedComputeStageDevices
                guard !stages.isEmpty else { throw ConfigurationError.cpuUnavailable }
                for (stage, devices) in stages {
                    let cpu = devices.first { device in
                        if case .cpu = device { return true }
                        return false
                    }
                    guard let cpu else {
                        throw ConfigurationError.cpuUnavailable
                    }
                    request.setComputeDevice(cpu, for: stage)
                }
            } else {
                request.usesCPUOnly = true
            }
        }
        return request
    }
}
