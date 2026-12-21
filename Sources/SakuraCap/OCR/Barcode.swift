// [INPUT]: 依赖 Vision 与 OCRImagePreprocessor/OCRWorker，解析二维码及 Wi-Fi 内容。
// [OUTPUT]: 提供多码边界、链接判定、Wi-Fi 二维码解析与后台 worker 条码识别。
// [POS]: OCR 模块的条码识别入口，供截图、标注与结果窗口复用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import CoreGraphics
import Vision

/// 用系统 Vision 识别图片中的二维码 / 条形码。
enum Barcode {
    struct Code: Codable, Equatable {
        let payload: String
        /// 归一化原始图片坐标（左上原点）。
        let bounds: CGRect
    }

    struct WiFiInfo: Equatable {
        let ssid: String
        let password: String
        let security: String
        let hidden: Bool
    }

    /// 返回去重后的码内容（可能多个）。
    static func detect(_ image: CGImage) async -> [String] {
        await detectDetailed(image).map(\.payload)
    }

    /// 返回带位置的去重码内容，供多码气泡与结果窗口使用。
    static func detectDetailed(_ image: CGImage) async -> [Code] {
        await Task.detached(priority: .userInitiated) {
            OCRWorker.detectBarcodes(image)
        }.value
    }

    /// 只在 worker 子进程内调用，避免 Vision 条码运行时污染主进程。
    static func detectInWorker(_ image: CGImage) -> [Code] {
        let prepared = OCRImagePreprocessor.prepare(image)
        var results: [Code] = []
        var seen = Set<String>()
        for slice in prepared.slices {
            let request = VNDetectBarcodesRequest()
            let handler = VNImageRequestHandler(cgImage: slice.image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                Log.app.error("条码切片识别失败: \(error.localizedDescription, privacy: .public)")
                continue
            }
            for observation in request.results ?? [] {
                guard let value = observation.payloadStringValue, !value.isEmpty,
                      seen.insert(value).inserted else { continue }
                let rect = observation.boundingBox
                let normalized = CGRect(x: rect.minX, y: 1 - rect.maxY,
                                        width: rect.width, height: rect.height)
                guard let mapped = slice.originalNormalizedRect(fromSliceNormalized: normalized) else { continue }
                results.append(Code(payload: value, bounds: mapped))
            }
        }
        return results.sorted {
            if abs($0.bounds.midY - $1.bounds.midY) > 0.05 { return $0.bounds.midY < $1.bounds.midY }
            return $0.bounds.minX < $1.bounds.minX
        }
    }

    /// 从二维码内容里解析出可打开的 http(s) 链接（容忍首尾空白 / 缺 scheme）
    static func webURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return nil }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return url
        }
        let host = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        if host.contains("."), let url = URL(string: "https://" + trimmed), url.host != nil {
            return url
        }
        return nil
    }

    /// 解析 `WIFI:T:WPA;S:ssid;P:password;H:true;;` 格式的二维码。
    static func parseWiFi(_ raw: String) -> WiFiInfo? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.uppercased().hasPrefix("WIFI:") else { return nil }
        let body = String(trimmed.dropFirst(5))
        var components: [String] = []
        var token = ""
        var escaping = false
        for character in body {
            if escaping {
                token.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if character == ";" {
                components.append(token)
                token = ""
            } else {
                token.append(character)
            }
        }
        if escaping { token.append("\\") }
        if !token.isEmpty { components.append(token) }
        var map: [String: String] = [:]
        for component in components where !component.isEmpty {
            guard let colon = component.firstIndex(of: ":") else { continue }
            let key = String(component[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let value = String(component[component.index(after: colon)...])
            map[key] = value
        }
        guard let ssid = map["S"], !ssid.isEmpty else { return nil }
        let hiddenValue = (map["H"] ?? "").lowercased()
        return WiFiInfo(ssid: ssid,
                        password: map["P"] ?? "",
                        security: map["T"] ?? "",
                        hidden: hiddenValue == "true" || hiddenValue == "1")
    }
}
