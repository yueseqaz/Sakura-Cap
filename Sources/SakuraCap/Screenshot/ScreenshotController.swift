import AppKit
import ScreenCaptureKit

/// 单帧截图（复用屏幕录制权限）：全屏或框选区域。
/// - 截图 → 打开标注编辑器
/// - OCR → 识别文字并复制到剪贴板
@MainActor
final class ScreenshotController {
    static let shared = ScreenshotController()

    private enum ScreenshotError: LocalizedError {
        case unsupported
        case displayMissing
        case windowEmpty
        var errorDescription: String? {
            switch self {
            case .unsupported: return L("截图需要 macOS 14 或更高版本")
            case .displayMissing: return L("找不到该显示器")
            case .windowEmpty: return L("选中的窗口没有可截图的内容")
            }
        }
    }

    func captureDisplay(_ id: CGDirectDisplayID) {
        Task { await openEditor(displayID: id, region: nil) }
    }

    func captureRegion(_ region: RegionSelection) {
        Task { await openEditor(displayID: region.displayID, region: region) }
    }

    /// 触发截图时先把整屏冻结下来，之后框选直接从冻结图裁切，不再二次抓屏。
    func captureFrozenScreens() async -> [CGDirectDisplayID: CGImage] {
        guard #available(macOS 14.0, *) else { return [:] }
        let screens = NSScreen.screens
        let hidden = Self.hideOwnFloatingWindows()
        defer { Self.restoreOwnFloatingWindows(hidden) }
        var result: [CGDirectDisplayID: CGImage] = [:]
        for screen in screens {
            if let image = try? await captureImage(displayID: screen.displayID, region: nil) {
                result[screen.displayID] = image
            }
        }
        return result
    }

    /// 从冻结的整屏图里裁出选区（sckRect 为屏内左上原点逻辑点）。
    func croppedFrozenImage(
        _ image: CGImage,
        displayID: CGDirectDisplayID,
        region: RegionSelection
    ) -> CGImage? {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return nil }
        let scaleX = CGFloat(image.width) / max(screen.frame.width, 1)
        let scaleY = CGFloat(image.height) / max(screen.frame.height, 1)
        let rect = CGRect(
            x: region.sckRect.minX * scaleX,
            y: region.sckRect.minY * scaleY,
            width: region.sckRect.width * scaleX,
            height: region.sckRect.height * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        return image.cropping(to: rect)
    }

    func openCaptured(_ image: CGImage) {
        let name = FileName.make(ext: "png")
        AnnotationEditorController.shared.open(image: image, suggestedName: name, source: .newCapture)
    }

    /// 抓屏前临时收起自家浮窗（摄像头预览、提示条、按键显示、HUD 等），避免截进画面。
    static func hideOwnFloatingWindows() -> [NSWindow] {
        let hidden = NSApp.windows.filter { window in
            let className = NSStringFromClass(type(of: window))
            return window.isVisible
                && !className.contains("StatusBar")
                && window.level.rawValue >= NSWindow.Level.floating.rawValue
                && !(window is InlineScreenshotWindow)
                && !(window is SelectionOverlayWindow)
        }
        hidden.forEach { $0.orderOut(nil) }
        return hidden
    }

    static func restoreOwnFloatingWindows(_ windows: [NSWindow]) {
        windows.forEach { window in
            if window.isVisible == false { window.orderFrontRegardless() }
        }
    }

    /// Captures the complete window selected by the system sharing picker and
    /// sends it through the same annotation/save flow as other screenshots.
    @available(macOS 14.0, *)
    func captureWindow(_ filter: SCContentFilter, name: String) {
        Task { await openEditor(windowFilter: filter, name: name) }
    }

    func ocrDisplay(_ id: CGDirectDisplayID) {
        Task { await recognize(displayID: id, region: nil) }
    }

    func ocrRegion(_ region: RegionSelection) {
        Task { await recognize(displayID: region.displayID, region: region) }
    }

    func qrRegion(_ region: RegionSelection) {
        Task { await recognizeCode(displayID: region.displayID, region: region) }
    }

    func translateRegion(_ region: RegionSelection) {
        Task { await translate(displayID: region.displayID, region: region) }
    }

    /// OCR 翻译：识别 → 交给统一的翻译窗口（执行逻辑在 TranslationViewModel）
    private func translate(displayID: CGDirectDisplayID, region: RegionSelection?) async {
        guard #available(macOS 14.0, *) else { showError(ScreenshotError.unsupported); return }
        do {
            let image = try await captureImage(displayID: displayID, region: region)
            switch await OCR.recognizeLines(image) {
            case .lines(let lines):
                guard !lines.isEmpty else { showMessage(L("未识别到文字")); return }
                let text = OCRTextFormatter.format(lines: lines, mode: AppSettings.shared.ocrLayout)
                TranslationPresenter.shared.present(original: text, autoTranslate: true)
            case .failed(let error):
                showOCRFailureAlert(error)
            }
        } catch {
            showError(error)
        }
    }

    private func openEditor(displayID: CGDirectDisplayID, region: RegionSelection?) async {
        guard #available(macOS 14.0, *) else { showError(ScreenshotError.unsupported); return }
        do {
            let image = try await captureImage(displayID: displayID, region: region)
            let name = FileName.make(ext: "png")
            AnnotationEditorController.shared.open(image: image, suggestedName: name, source: .newCapture)
        } catch {
            showError(error)
        }
    }

    @available(macOS 14.0, *)
    private func openEditor(windowFilter filter: SCContentFilter, name: String) async {
        do {
            let image = try await captureImage(windowFilter: filter)
            let suggestedName = "\(FileName.base()) - \(FileName.sanitize(name)).png"
            AnnotationEditorController.shared.open(image: image,
                                                   suggestedName: suggestedName,
                                                   source: .newCapture)
        } catch {
            showError(error)
        }
    }

    private func recognize(displayID: CGDirectDisplayID, region: RegionSelection?) async {
        guard #available(macOS 14.0, *) else { showError(ScreenshotError.unsupported); return }
        do {
            let image = try await captureImage(displayID: displayID, region: region)
            let screen = NSScreen.screens.first { $0.displayID == displayID }
            let scaleX: CGFloat
            let scaleY: CGFloat
            if let region, region.sckRect.width > 0, region.sckRect.height > 0 {
                scaleX = max(CGFloat(region.pixelWidth) / region.sckRect.width, 1)
                scaleY = max(CGFloat(region.pixelHeight) / region.sckRect.height, 1)
            } else if let screen, screen.frame.width > 0, screen.frame.height > 0 {
                scaleX = max(CGFloat(image.width) / screen.frame.width, 1)
                scaleY = max(CGFloat(image.height) / screen.frame.height, 1)
            } else {
                scaleX = 1
                scaleY = 1
            }
            let logicalSize = CGSize(width: CGFloat(image.width) / scaleX,
                                     height: CGFloat(image.height) / scaleY)
            OCRResultPresenter.shared.recognizeAndPresent(
                image: image,
                logicalSize: logicalSize,
                screenSize: screen?.frame.size,
                notifyCopy: true,
                onEmpty: { [weak self] in self?.showMessage(L("未识别到文字")) },
                onFailure: { error in showOCRFailureAlert(error) }
            )
        } catch {
            showError(error)
        }
    }

    private func recognizeCode(displayID: CGDirectDisplayID, region: RegionSelection?) async {
        guard #available(macOS 14.0, *) else { showError(ScreenshotError.unsupported); return }
        do {
            let image = try await captureImage(displayID: displayID, region: region)
            let codes = await Barcode.detectDetailed(image)
            guard !codes.isEmpty else {
                showMessage(L("未识别到二维码 / 条形码"))
                return
            }
            let payloads = codes.map(\.payload)
            let text = payloads.joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            CompletionNotifier.shared.postCopiedText(count: text.count)

            // 单个 http(s) 链接时，toast 末尾给一个「打开」按钮
            let link = payloads.compactMap { Barcode.webURL(from: $0) }.first
            Log.app.notice("二维码识别: count=\(codes.count, privacy: .public) link=\(link?.absoluteString ?? "nil", privacy: .public)")
            if let link {
                Toast.show(title: L("识别成功，已复制到剪贴板"), detail: payloads[0], actionTitle: L("打开")) {
                    NSWorkspace.shared.open(link)
                }
            } else {
                Toast.show(title: L("识别成功，已复制到剪贴板"), detail: payloads[0])
            }
            // 多码或 Wi-Fi 码打开带气泡的原图窗口，便于逐个查看、提取密码与打开链接。
            if codes.count > 1 || payloads.contains(where: { Barcode.parseWiFi($0) != nil }) {
                OCRResultPresenter.shared.presentBarcodes(image: image, codes: codes)
            }
        } catch {
            showError(error)
        }
    }

    /// 从二维码内容里解析出可打开的 http(s) 链接（容忍首尾空白 / 缺 scheme）
    static func webURL(from raw: String) -> URL? {
        Barcode.webURL(from: raw)
    }

    @available(macOS 14.0, *)
    func captureImage(displayID: CGDirectDisplayID, region: RegionSelection?) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenshotError.displayMissing
        }
        // Full-screen and region screenshots should use the display's native pixel
        // path. SCK can fall back to logical-point sampling on some Retina setups,
        // which makes downloaded builds appear soft even though the editor scales
        // the image correctly. Camera Preview is intentionally excluded from stills.
        if let image = Self.nativeDisplayImage(displayID: displayID, region: region) {
            Log.app.debug("原生像素截图: \(image.width)x\(image.height, privacy: .public)")
            return image
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        if let region {
            // Capture the same local point rect used by the selection overlay.
            // Keeping the crop in ScreenCaptureKit's coordinate space avoids
            // the global/local origin mismatch that caused region drift.
            config.sourceRect = region.sckRect
            config.width = max(2, region.pixelWidth)
            config.height = max(2, region.pixelHeight)
        } else {
            config.width = Int((filter.contentRect.width * scale).rounded())
            config.height = Int((filter.contentRect.height * scale).rounded())
        }
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    @available(macOS 14.0, *)
    func captureImage(windowFilter filter: SCContentFilter) async throws -> CGImage {
        let scale = CGFloat(filter.pointPixelScale)
        let width = Int((filter.contentRect.width * scale).rounded())
        let height = Int((filter.contentRect.height * scale).rounded())
        guard width > 0, height > 0 else { throw ScreenshotError.windowEmpty }

        let config = SCStreamConfiguration()
        // The window filter already limits the source to the selected window.
        // Keeping sourceRect at zero matches window recording and avoids applying
        // the window's point origin a second time.
        config.sourceRect = .zero
        config.width = width
        config.height = height
        config.showsCursor = false
        config.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard image.width > 0, image.height > 0 else { throw ScreenshotError.windowEmpty }
        Log.app.debug("窗口截图: \(image.width)x\(image.height, privacy: .public)")
        return image
    }

    private static func nativeDisplayImage(displayID: CGDirectDisplayID,
                                           region: RegionSelection) -> CGImage? {
        guard region.sckRect.width > 0, region.sckRect.height > 0 else { return nil }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) else { return nil }
        // 注意：这里不能用 DisplayPixelMetrics.scale！CGDisplayCreateImage 的 rect
        // 参数就是「点」单位，sckRect 也是点；乘上真实缩放（2x）反而会裁错区域。
        // 返回的 CGImage 天然是原生像素分辨率，无需手动换算。
        let scaleX = CGFloat(CGDisplayPixelsWide(displayID)) / max(screen.frame.width, 1)
        let scaleY = CGFloat(CGDisplayPixelsHigh(displayID)) / max(screen.frame.height, 1)
        guard scaleX > 0, scaleY > 0 else { return nil }
        let rect = CGRect(x: region.sckRect.minX * scaleX,
                          y: region.sckRect.minY * scaleY,
                          width: region.sckRect.width * scaleX,
                          height: region.sckRect.height * scaleY).integral
        return CGDisplayCreateImage(displayID, rect: rect)
    }

    private static func nativeDisplayImage(displayID: CGDirectDisplayID,
                                           region: RegionSelection?) -> CGImage? {
        if let region { return nativeDisplayImage(displayID: displayID, region: region) }
        return CGDisplayCreateImage(displayID)
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = L("截图失败")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: L("好"))
        runModalAlert(alert)
    }

    private func showMessage(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: L("好"))
        runModalAlert(alert)
    }
}
