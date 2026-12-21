import AppKit

/// Commands and service integrations shared by the window and in-place presentations.
@MainActor
final class AnnotationEditorActions: NSObject {
    let canvas: AnnotationCanvas
    var renderImage: () -> CGImage?
    var recognitionBounds: () -> CGRect? = { nil }
    var onClose: () -> Void
    var onChange: (() -> Void)?
    var suspend: () -> Void = {}
    var resume: () -> Void = {}
    var preparePresentation: () -> Void = {}
    var isValid: () -> Bool = { true }
    var notify: (String, String?) -> Void = { Toast.show(title: $0, detail: $1) }
    weak var askAIButton: NSButton?
    let suggestedName: String
    private(set) var isOCRBusy = false
    private(set) var isBarcodeBusy = false
    private(set) var isTranslationBusy = false
    private(set) var isUploadBusy = false
    private(set) var isAskAIBusy = false
    private(set) var isRedactBusy = false

    init(canvas: AnnotationCanvas, suggestedName: String,
         renderImage: @escaping () -> CGImage?, onClose: @escaping () -> Void) {
        self.canvas = canvas
        self.suggestedName = suggestedName
        self.renderImage = renderImage
        self.onClose = onClose
    }

    func pickColor(_ color: NSColor) {
        canvas.applyColor(color)
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let hex = String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                         Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
        notify(L("已吸取颜色"), hex)
    }

    private func showAlert(_ alert: NSAlert) {
        suspend()
        defer { resume() }
        runModalAlert(alert, for: canvas.window)
    }

    private func showFailure(_ error: Error) {
        suspend()
        defer { resume() }
        showOCRFailureAlert(error, for: canvas.window)
    }

    @objc func pinTapped() {
        guard let cg = renderImage() else { return }
        onClose()
        PinnedImageController.shared.pin(cg)
    }

    /// 吸管：一次性点击取色
    @objc func eyedropperTapped() {
        canvas.finishTextEditing()
        canvas.beginColorPick()
        notify(L("点击图片取色"), L("按 Esc 可取消"))
    }

    /// 测量：点击两个点量距离
    @objc func measureTapped() {
        canvas.finishTextEditing()
        canvas.beginMeasure()
        notify(L("移动鼠标自动测量元素宽高 · 点击两点测量间距"), L("支持像素 / CSS 坐标与颜色，按 Esc 取消"))
    }

    @objc func askAITapped() {
        let menu = NSMenu()
        let imageItem = NSMenuItem(title: L("图片提问"), action: #selector(askAIWithImage), keyEquivalent: "")
        imageItem.target = self
        let ocrItem = NSMenuItem(title: L("OCR 文字提问"), action: #selector(askAIWithOCR), keyEquivalent: "")
        ocrItem.target = self
        menu.addItem(imageItem)
        menu.addItem(ocrItem)
        if let event = NSApp.currentEvent, let askAIButton {
            NSMenu.popUpContextMenu(menu, with: event, for: askAIButton)
        }
    }

    /// 整图（含标注）发给 AI 聊天窗口
    @objc func askAIWithImage() {
        guard let cg = renderImage() else { return }
        preparePresentation()
        AIChatPresenter.shared.openWithImage(cg)
    }

    /// 先 OCR 整图，识别出的文字带进 AI 聊天窗口（适配不支持图片的模型）
    @objc func askAIWithOCR() {
        guard !isAskAIBusy, let cg = renderImage() else { return }
        isAskAIBusy = true
        onChange?()
        Toast.showLoading(title: L("正在识别文字…"))
        Task { @MainActor in
            defer {
                isAskAIBusy = false
                onChange?()
            }
            let result = await OCR.recognize(cg)
            guard isValid() else {
                Toast.dismiss()
                return
            }
            switch result {
            case .text(let text):
                Toast.dismiss()
                preparePresentation()
                AIChatPresenter.shared.openWithText(text)
            case .empty:
                notify(L("未识别到文字"), nil)
            case .failed(let error):
                Toast.showError(title: L("识别失败"), detail: error.localizedDescription)
            }
        }
    }

    @objc func ocrTapped() { beginRecognition(.ocr, prompt: L("拖拽框选要识别的文字")) }
    @objc func barcodeTapped() { beginRecognition(.barcode, prompt: L("拖拽框选要识别的二维码")) }
    @objc func translateTapped() { beginRecognition(.translate, prompt: L("拖拽框选要翻译的文字")) }

    /// Use the editor's retained export selection without creating a second drag box.
    func recognizeCurrentSelection(_ action: AnnotationCanvas.RecognitionAction) {
        canvas.leaveMagnifierMode()
        canvas.cancelOperation(nil)
        let bounds = recognitionBounds() ?? canvas.baseImage.map {
            CGRect(x: 0, y: 0, width: $0.width, height: $0.height)
        }
        guard let bounds, bounds.width >= 2, bounds.height >= 2 else { return }
        recognize(action, in: bounds)
    }

    private func beginRecognition(_ action: AnnotationCanvas.RecognitionAction, prompt: String) {
        if canvas.recognitionAction == action { canvas.endRecognitionSelection(); return }
        canvas.finishTextEditing()
        canvas.beginRecognitionSelection(action)
        notify(prompt, L("按 Esc 可取消"))
    }

    func recognize(_ action: AnnotationCanvas.RecognitionAction, in rect: CGRect) {
        guard let base = canvas.baseImage else { return }
        let bounds = recognitionBounds() ?? CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let clipped = rect.integral.intersection(bounds)
        guard clipped.width >= 2, clipped.height >= 2,
              let image = base.cropping(to: clipped) else { return }
        switch action {
        case .ocr: recognizeOCR(image)
        case .barcode: recognizeBarcode(image)
        case .translate: translate(image)
        }
    }

    /// 对框选区域识别文字：统一走结果展示策略（静默复制或双栏窗口）。
    private func recognizeOCR(_ image: CGImage) {
        guard !isOCRBusy else { return }
        isOCRBusy = true
        onChange?()
        let scale = max(canvas.pointScale, 1)
        let logicalSize = CGSize(width: CGFloat(image.width) / scale,
                                 height: CGFloat(image.height) / scale)
        OCRResultPresenter.shared.recognizeAndPresent(
            image: image,
            level: toastLevel,
            logicalSize: logicalSize,
            screenSize: (canvas.window?.screen ?? NSScreen.main)?.frame.size,
            isValid: { [weak self] in self?.isValid() ?? true },
            notifyCopy: false,
            beforePresent: { [weak self] in self?.preparePresentation() },
            onEmpty: { [weak self] in
                guard let self else { return }
                Toast.show(title: L("未识别到文字"), detail: nil, level: self.toastLevel)
            },
            onFailure: { [weak self] error in
                self?.showFailure(error)
            },
            onComplete: { [weak self] in
                self?.isOCRBusy = false
                self?.onChange?()
            }
        )
    }

    private func recognizeBarcode(_ image: CGImage) {
        guard !isBarcodeBusy else { return }
        isBarcodeBusy = true
        onChange?()
        Toast.showLoading(title: L("正在识别二维码…"), level: toastLevel)
        Task { @MainActor in
            defer {
                isBarcodeBusy = false
                onChange?()
            }
            let codes = await Barcode.detectDetailed(image)
            guard isValid() else {
                Toast.dismiss()
                return
            }
            guard !codes.isEmpty else {
                Toast.show(title: L("未识别到二维码或条形码"), detail: nil, level: toastLevel)
                return
            }
            let payloads = codes.map(\.payload)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payloads.joined(separator: "\n"), forType: .string)
            if let link = payloads.compactMap({ Barcode.webURL(from: $0) }).first {
                Toast.show(title: L("识别成功，已复制到剪贴板"), detail: payloads[0], actionTitle: L("打开"), style: .success) {
                    NSWorkspace.shared.open(link)
                }
            } else {
                Toast.showSuccess(title: L("识别成功，已复制到剪贴板"), detail: payloads[0], level: toastLevel)
            }
            if codes.count > 1 || payloads.contains(where: { Barcode.parseWiFi($0) != nil }) {
                OCRResultPresenter.shared.presentBarcodes(image: image, codes: codes,
                                                          beforePresent: preparePresentation)
            }
        }
    }

    private func translate(_ image: CGImage) {
        guard !isTranslationBusy else { return }
        isTranslationBusy = true
        onChange?()
        Toast.showLoading(title: L("正在识别文字…"), level: toastLevel)
        Task { @MainActor in
            defer {
                isTranslationBusy = false
                onChange?()
            }
            let result = await OCR.recognizeLines(image)
            guard isValid() else {
                Toast.dismiss()
                return
            }
            switch result {
            case .lines(let lines):
                guard !lines.isEmpty else {
                    Toast.show(title: L("未识别到文字"), detail: nil, level: toastLevel)
                    return
                }
                let original = OCRTextFormatter.format(lines: lines, mode: AppSettings.shared.ocrLayout)
                Toast.dismiss()
                preparePresentation()
                let model = TranslationPresenter.shared.present(original: original)
                model.isLoading = true
                do {
                    model.translation = try await TranslationService.translate(original, config: AppSettings.shared.translationConfig)
                } catch {
                    model.error = error.localizedDescription
                }
                model.isLoading = false
            case .failed(let error):
                Toast.dismiss()
                showFailure(error)
            }
        }
    }

    /// 一键脱敏：识别当前选区（整图）的邮箱、手机号、银行卡、API Key，批量添加马赛克标注。
    @objc func redactTapped() {
        guard !isRedactBusy, let base = canvas.baseImage else { return }
        let full = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let bounds = (recognitionBounds() ?? full).integral.intersection(full)
        guard bounds.width >= 4, bounds.height >= 4, let crop = base.cropping(to: bounds) else { return }
        isRedactBusy = true
        onChange?()
        Toast.showLoading(title: L("正在查找敏感信息…"), level: toastLevel)
        Task { @MainActor in
            defer {
                isRedactBusy = false
                onChange?()
            }
            let regions = await OCRSensitiveDetector.detect(in: crop)
            guard isValid() else {
                Toast.dismiss()
                return
            }
            guard !regions.isEmpty else {
                Toast.show(title: L("未发现敏感信息"), detail: nil, level: toastLevel)
                return
            }
            let rects = regions.compactMap { region -> CGRect? in
                let x = bounds.minX + region.bounds.minX * CGFloat(crop.width)
                let y = bounds.minY + region.bounds.minY * CGFloat(crop.height)
                let width = region.bounds.width * CGFloat(crop.width)
                let height = region.bounds.height * CGFloat(crop.height)
                let padded = CGRect(x: x - 3, y: y - 3, width: width + 6, height: height + 6).intersection(full)
                guard !padded.isNull, padded.width >= 4, padded.height >= 4 else { return nil }
                return padded
            }
            guard !rects.isEmpty else {
                Toast.show(title: L("未发现敏感信息"), detail: nil, level: toastLevel)
                return
            }
            canvas.addMosaicRedactions(rects)
            Toast.showSuccess(title: String(format: L("已脱敏 %d 处"), rects.count),
                              detail: L("可撤销或继续调整"), level: toastLevel)
        }
    }

    private var toastLevel: NSWindow.Level? {
        guard let window = canvas.window, window.level > .normal else { return nil }
        return NSWindow.Level(rawValue: window.level.rawValue + 3)
    }

    /// 上传整图（含标注）到图床，成功后按设置格式复制链接
    @objc func uploadTapped() {
        guard !isUploadBusy else { return }
        guard ImageHost.isConfigured else {
            notify(L("图床未配置"), L("请到 设置 → 图床 配置后再上传"))
            return
        }
        guard let cg = renderImage(),
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        isUploadBusy = true
        onChange?()
        Toast.showLoading(title: L("正在上传图床…"), level: toastLevel)
        Task { @MainActor in
            defer {
                isUploadBusy = false
                onChange?()
            }
            do {
                let link = try await ImageHost.upload(png: data)
                guard isValid() else {
                    Toast.dismiss()
                    return
                }
                let text = AppSettings.shared.imageHostLinkFormat.text(url: link)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                Toast.showSuccess(title: L("已上传，链接已复制"), detail: link, level: toastLevel)
            } catch {
                guard isValid() else {
                    Toast.dismiss()
                    return
                }
                let detail = (error as? ImageHostError)?.errorDescription ?? error.localizedDescription
                Log.app.error("图床上传失败: \(detail, privacy: .public)")
                Toast.showError(title: L("上传失败"), detail: detail, level: toastLevel)
            }
        }
    }

    @objc func undoTapped() { canvas.undo(); onChange?() }
    @objc func redoTapped() { canvas.redo(); onChange?() }

    @objc func saveTapped() {
        guard let cg = renderImage(),
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
        suspend()
        defer { resume() }
        guard let dir = OutputDirectoryPicker.ensureDirectory() else { return }
        let url: URL
        do {
            url = try FileName.write(data, to: dir.appendingPathComponent(suggestedName))
        } catch {
            // 保存失败绝不能假装成功：不弹 Finder、不发已保存通知、不关窗，留着让用户重试
            Log.app.error("截图保存失败: \(dir.path, privacy: .public) \(error.localizedDescription, privacy: .public)")
            Toast.showError(title: L("保存失败"), detail: error.localizedDescription, level: toastLevel)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        CompletionNotifier.shared.postSavedImage(url: url)
        Toast.showSuccess(title: L("已保存图片"), detail: url.lastPathComponent)
        onClose()
    }

    @objc func copyTapped() {
        guard let cg = renderImage() else { return }
        let nsImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([nsImage]) else { return }
        Toast.showSuccess(title: L("已复制到剪贴板"), detail: "\(cg.width) × \(cg.height)")
        onClose()
    }

}
