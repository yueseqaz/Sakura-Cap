import AppKit
import CoreML
import CoreText
import Vision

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
        let shortest = min(image.width, image.height)
        guard shortest > 0 else { return image }
        let scale = min(6, max(1, Int(ceil(120.0 / Double(shortest)))))
        guard scale > 1, max(image.width, image.height) * scale <= 4096,
              let context = CGContext(data: nil, width: image.width * scale,
                                      height: image.height * scale, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width * scale, height: image.height * scale))
        return context.makeImage() ?? image
    }

    static func recognize(_ image: CGImage) async -> Outcome {
        await recognizeLines(image).plainText
    }

    static func recognizeLines(_ image: CGImage) async -> LinesOutcome {
        await Task.detached(priority: .userInitiated) {
            OCRWorker.recognize(image)
        }.value
    }

    // Only the short-lived worker may initialize Vision's text runtime. Selecting
    // CPU compute stages does not prevent TextRecognition from using E5RT inside
    // the same process (confirmed by CPU + automatic failures in system logs).
    static func recognizeInWorker(_ image: CGImage) -> LinesOutcome {
        let prepared = preparedImage(image)
        let preferred = Backend.preferred
        do {
            let text = try readText(from: prepared, backend: preferred)
            return .lines(text)
        } catch {
            Log.app.error("OCR \(preferred.rawValue, privacy: .public) 失败: \(describe(error), privacy: .public) image=\(image.width)x\(image.height, privacy: .public)")
        }

        let fallback = preferred.fallback
        do {
            let text = try readText(from: prepared, backend: fallback)
            Log.app.notice("OCR \(fallback.rawValue, privacy: .public) 重试成功")
            return .lines(text)
        } catch {
            Log.app.error("OCR \(fallback.rawValue, privacy: .public) 重试失败: \(describe(error), privacy: .public)")
        }
        // Revision 2 still supports Chinese + English in accurate mode; do
        // not use .fast as a fallback, since it does not support Chinese.
        do {
            let text = try readText(from: prepared, backend: .cpu, revision: VNRecognizeTextRequestRevision2)
            Log.app.notice("OCR revision 2 CPU 重试成功")
            return .lines(text)
        } catch {
            Log.app.error("OCR revision 2 CPU 重试失败: \(describe(error), privacy: .public)")
            return .failed(error)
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
        do {
            switch OCRWorker.recognize(image) {
            case .failed(let error): throw error
            case .lines: Log.app.debug("OCR 预热完成")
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
