import AppKit

/// 选区结果的统一消化点：把各 SelectionPurpose 映射到对应动作——
/// 截图 / OCR / 二维码 / 对比 / 翻译 / 滚动截屏 / 问 AI（图 | 文）/ 录制选区。
/// StatusItemController 与热键只负责发起选择（beginSelection），结果统一路由到这里，
/// 避免入口与结果处理两头都要懂全部 purpose。
@MainActor
final class CaptureIntentCoordinator {
    static let shared = CaptureIntentCoordinator()

    private weak var controller: RecordingController?

    func attach(controller: RecordingController) {
        self.controller = controller
    }

    /// 接管选区回调（应用启动时调用一次）
    func beginObservingSelection() {
        SelectionController.shared.onPicked = { [weak self] result in
            self?.handlePicked(result)
        }
        // 取消选择不需要额外清理
        SelectionController.shared.onCancelled = { _ in }
    }

    /// 独立窗口截图选区：C 复制 / S 保存 / P 贴图 / T 识字 / Y 翻译，直接执行而不打开编辑器。
    private func handlePickedScreenshotShortcut(_ action: ScreenshotShortcutAction, result: SelectionResult) {
        switch action {
        case .ocr:
            SelectionController.shared.clearFrozenImages()
            switch result {
            case .display(let id): ScreenshotController.shared.ocrDisplay(id)
            case .region(let region): ScreenshotController.shared.ocrRegion(region)
            }
            return
        case .translate:
            SelectionController.shared.clearFrozenImages()
            if case .region(let region) = result {
                ScreenshotController.shared.translateRegion(region)
            } else {
                Toast.show(title: L("请框选要翻译的区域"), detail: nil)
            }
            return
        default:
            break
        }
        Task { @MainActor in
            var image: CGImage?
            switch result {
            case .display(let id):
                if let frozen = SelectionController.shared.takeFrozenImage(for: id) {
                    image = frozen
                } else if #available(macOS 14.0, *) {
                    image = try? await ScreenshotController.shared.captureImage(displayID: id, region: nil)
                }
            case .region(let region):
                if let frozen = SelectionController.shared.takeFrozenImage(for: region.displayID),
                   let cropped = ScreenshotController.shared.croppedFrozenImage(
                       frozen, displayID: region.displayID, region: region
                   ) {
                    image = cropped
                } else if #available(macOS 14.0, *) {
                    image = try? await ScreenshotController.shared.captureImage(displayID: region.displayID, region: region)
                }
            }
            SelectionController.shared.clearFrozenImages()
            guard let image else {
                Toast.show(title: L("截图失败"), detail: nil)
                return
            }
            switch action {
            case .copy:
                let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.writeObjects([nsImage]) else { return }
                Toast.showSuccess(title: L("已复制到剪贴板"), detail: "\(image.width) × \(image.height)")
            case .save:
                guard let dir = OutputDirectoryPicker.ensureDirectory(),
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
                do {
                    let url = try FileName.write(data, to: dir.appendingPathComponent(FileName.make(ext: "png")))
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    CompletionNotifier.shared.postSavedImage(url: url)
                    Toast.showSuccess(title: L("已保存图片"), detail: url.lastPathComponent)
                } catch {
                    Toast.showError(title: L("保存失败"), detail: error.localizedDescription)
                }
            case .pin:
                PinnedImageController.shared.pin(image)
            case .edit, .ocr, .translate:
                break
            }
        }
    }

    private func handlePicked(_ result: SelectionResult) {
        // 截图用途：不进入录制流程；独立窗口模式支持 C/S/P/T/Y 单键快捷动作
        if SelectionController.shared.currentPurpose == .screenshot {
            let shortcut = SelectionController.shared.screenshotShortcutAction
            if shortcut != .edit {
                handlePickedScreenshotShortcut(shortcut, result: result)
                return
            }
            switch result {
            case .display(let id):
                if let frozen = SelectionController.shared.takeFrozenImage(for: id) {
                    ScreenshotController.shared.openCaptured(frozen)
                } else {
                    ScreenshotController.shared.captureDisplay(id)
                }
            case .region(let region):
                if let frozen = SelectionController.shared.takeFrozenImage(for: region.displayID),
                   let cropped = ScreenshotController.shared.croppedFrozenImage(
                       frozen, displayID: region.displayID, region: region
                   ) {
                    ScreenshotController.shared.openCaptured(cropped)
                } else {
                    ScreenshotController.shared.captureRegion(region)
                }
            }
            SelectionController.shared.clearFrozenImages()
            return
        }
        // OCR 用途：识别文字并复制到剪贴板
        if SelectionController.shared.currentPurpose == .ocr {
            switch result {
            case .display(let id): ScreenshotController.shared.ocrDisplay(id)
            case .region(let region): ScreenshotController.shared.ocrRegion(region)
            }
            return
        }
        // 二维码：框选后识别内容并复制
        if SelectionController.shared.currentPurpose == .qr {
            if case .region(let region) = result { ScreenshotController.shared.qrRegion(region) }
            return
        }
        // 翻译：框选区域后 OCR + AI 翻译
        if SelectionController.shared.currentPurpose == .translate {
            if case .region(let region) = result { ScreenshotController.shared.translateRegion(region) }
            return
        }
        // 滚动截屏：框选后进入长截图
        if SelectionController.shared.currentPurpose == .scrolling {
            if case .region(let region) = result { ScrollingCapture.shared.start(region: region) }
            return
        }
        // 截屏问 AI：直接给图（视觉模型）
        if SelectionController.shared.currentPurpose == .aiImage {
            Task { @MainActor in
                guard #available(macOS 14.0, *) else { return }
                let image: CGImage?
                switch result {
                case .display(let id): image = try? await ScreenshotController.shared.captureImage(displayID: id, region: nil)
                case .region(let region): image = try? await ScreenshotController.shared.captureImage(displayID: region.displayID, region: region)
                }
                if let image {
                    AIChatPresenter.shared.openWithImage(image)
                } else {
                    Toast.show(title: L("截屏失败"), detail: nil)
                }
            }
            return
        }
        // 截屏问 AI：先 OCR 再带文字（不支持图片的模型）
        if SelectionController.shared.currentPurpose == .aiOCR {
            Task { @MainActor in
                guard #available(macOS 14.0, *) else { return }
                var image: CGImage?
                switch result {
                case .display(let id): image = try? await ScreenshotController.shared.captureImage(displayID: id, region: nil)
                case .region(let region): image = try? await ScreenshotController.shared.captureImage(displayID: region.displayID, region: region)
                }
                guard let image else {
                    Toast.show(title: L("截屏失败"), detail: nil)
                    return
                }
                switch await OCR.recognize(image) {
                case .text(let text): AIChatPresenter.shared.openWithText(text)
                case .empty: Toast.show(title: L("未识别到文字"), detail: nil)
                case .failed(let error): Toast.show(title: L("识别失败"), detail: error.localizedDescription)
                }
            }
            return
        }
        // 选区录制 GIF：只接受区域，写入目标后切到 GIF 格式并待开始
        if SelectionController.shared.currentPurpose == .recordGIF {
            guard let controller else { return }
            guard case .region(let region) = result else { return }
            let settings = AppSettings.shared
            settings.captureMode = .region
            settings.updateRegion(region)
            RegionFrameOverlay.shared.show(region: region)
            controller.setSessionTarget(.region(region))
            controller.setSessionFormat(.gif)
            controller.arm()
            return
        }
        // 默认（录制选区）：把选择结果写进设置并进入待开始状态
        guard let controller else { return }
        let settings = AppSettings.shared
        switch result {
        case .display(let id):
            settings.captureMode = .display
            settings.allDisplaysParallel = false
            settings.selectedDisplayID = id
            controller.setSessionTarget(.display(id))
        case .region(let region):
            settings.captureMode = .region
            settings.updateRegion(region)
            RegionFrameOverlay.shared.show(region: region)
            controller.setSessionTarget(.region(region))
        }
        // 选择完成后不立即开录：进入待开始状态，由 HUD 上的「开始录制」确认
        controller.arm()
    }
}
