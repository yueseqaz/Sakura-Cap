// [INPUT]: 依赖录制控制器、功能控制器与 LucideIcon。
// [OUTPUT]: 提供菜单栏菜单、状态图标与设置窗口入口。
// [POS]: UI 的常驻入口，将用户命令路由至采集和工具模块。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

/// 状态栏交互：点击弹出菜单（开始录制 / 设置 / 退出）；
/// 「开始录制」进入可视化选择层（点屏/点窗口/框区域）；录制中图标切换并显示计时。
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    static weak var sharedController: StatusItemController?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let controller: RecordingController
    private var viewModel: PanelViewModel!
    private var settingsWindow: NSWindow?
    private let statusMenu = NSMenu()
    private var cancellables = Set<AnyCancellable>()

    /// 17pt 取景/裁剪图标，适配 22pt 菜单栏槽位；主色为粉色。
    private func baseIcon(tint: NSColor) -> NSImage {
        LucideIcon.crop.tintedImage(tint, size: 17, accessibilityDescription: "Sakura-Cap")
    }

    init(controller: RecordingController) {
        self.controller = controller
        super.init()
        Self.sharedController = self

        let viewModel = PanelViewModel(controller: controller)
        self.viewModel = viewModel

        if let button = item.button {
            button.image = baseIcon(tint: .systemPink)
            button.imageScaling = .scaleProportionallyDown
            button.imagePosition = .imageOnly
        }
        statusMenu.delegate = self
        item.menu = statusMenu

        controller.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)
        controller.$isPaused
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)
        AudioRecorderController.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIcon() }
            .store(in: &cancellables)
        // The recording HUD already shows elapsed time. Keep the status item icon-only
        // so its title never collides with the icon in the menu bar.
        item.length = NSStatusItem.squareLength
        refreshIcon()
    }

    // MARK: - 菜单

    /// 菜单对象只挂一次，打开时重建内容：避免每次点击都挂载/摘除菜单，
    /// 那会让状态栏按钮重绘两次，看起来像一下闪烁。
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populate(menu)
    }

    private func populate(_ menu: NSMenu) {
        if controller.state == .ready {
            let start = makeItem(L("开始录制"), #selector(menuToggle))
            start.isEnabled = controller.targetChosen
            menu.addItem(start)
            menu.addItem(makeItem(L("取消"), #selector(menuCancelArmed)))
            menu.addItem(audioMenuItem())
        } else if controller.state == .recording {
            let mmss = Self.mmss(controller.elapsed)
            let pauseTitle = controller.isPaused
                ? String(format: L("继续录制（%@）"), mmss)
                : String(format: L("暂停录制（%@）"), mmss)
            menu.addItem(makeItem(pauseTitle, #selector(menuPause)))
            menu.addItem(makeItem(String(format: L("停止录制（%@）"), mmss), #selector(menuToggle)))
            menu.addItem(audioMenuItem())
        } else if controller.isBusy {
            menu.addItem(makeItem(L("取消录制"), #selector(menuToggle)))
            menu.addItem(audioMenuItem())
        } else {
            menu.addItem(makeItem(L("区域截图"), #selector(screenshotRegion)))
            menu.addItem(makeItem(L("全屏截图"), #selector(screenshotDisplay)))
            menu.addItem(makeItem(L("快捷识字"), #selector(ocrRegion)))
            menu.addItem(makeItem(L("滚动截屏…"), #selector(scrollingCapture)))
            menu.addItem(makeItem(L("开始录制"), #selector(openRecordingHUD)))
            menu.addItem(makeItem(L("选区录制 GIF"), #selector(recordRegionGIF)))

            menu.addItem(audioMenuItem())

            let translate = NSMenuItem(title: L("翻译"), action: nil, keyEquivalent: "")
            let translateMenu = NSMenu()
            translateMenu.addItem(makeItem(L("文本翻译…"), #selector(openTranslateWindow)))
            translateMenu.addItem(makeItem(L("识别屏幕翻译"), #selector(translateRegion)))
            translate.submenu = translateMenu
            menu.addItem(translate)

            let ai = NSMenuItem(title: L("AI"), action: nil, keyEquivalent: "")
            let aiMenu = NSMenu()
            aiMenu.addItem(makeItem(L("AI 聊天…"), #selector(openAIChat)))
            aiMenu.addItem(makeItem(L("截屏问 AI（图片）"), #selector(askAIImage)))
            aiMenu.addItem(makeItem(L("截屏问 AI（OCR）"), #selector(askAIOCR)))
            aiMenu.addItem(makeItem(L("聊天记录"), #selector(openAIHistory)))
            ai.submenu = aiMenu
            menu.addItem(ai)
        }
        menu.addItem(.separator())
        // 工具合集：避免一级菜单过长
        let tools = NSMenuItem(title: L("工具"), action: nil, keyEquivalent: "")
        let toolsMenu = NSMenu()
        let annotation = makeItem(ScreenAnnotationController.shared.isActive
            ? L("结束屏幕标注") : L("屏幕标注"), #selector(menuScreenAnnotation))
        annotation.state = ScreenAnnotationController.shared.isActive ? .on : .off
        toolsMenu.addItem(annotation)
        toolsMenu.addItem(makeItem(L("测量"), #selector(menuMeasure)))
        let preview = makeItem(L("镜头预览"), #selector(menuCameraPreview))
        preview.state = CameraPiP.shared.previewEnabled ? .on : .off
        toolsMenu.addItem(preview)
        toolsMenu.addItem(makeItem(L("标注图片…"), #selector(annotateImage)))
        toolsMenu.addItem(makeItem(L("裁剪视频…"), #selector(menuTrim)))
        toolsMenu.addItem(makeItem(L("编辑音频…"), #selector(menuEditAudio)))
        toolsMenu.addItem(makeItem(L("图片拼接…"), #selector(menuImageStitch)))
        toolsMenu.addItem(makeItem(L("全局取色器"), #selector(menuColorSampler)))
        toolsMenu.addItem(makeItem(L("音频提取…"), #selector(menuAudioExtract)))
        toolsMenu.addItem(makeItem(L("图片格式转换…"), #selector(menuImageConvert)))
        tools.submenu = toolsMenu
        menu.addItem(tools)
        menu.addItem(WindowPresentation.windowsMenuItem())
        menu.addItem(makeItem(L("设置…"), #selector(menuSettings)))
        menu.addItem(makeItem(L("退出"), #selector(menuQuit)))
    }

    /// 「录音」菜单项：不再带子菜单，点击直接弹出顶部录音 HUD 选声源
    private func audioMenuItem() -> NSMenuItem {
        let audio = AudioRecorderController.shared
        switch audio.state {
        case .idle:
            return makeItem(L("录音"), #selector(menuAudioHUD))
        case .ready:
            return makeItem(L("开始录音"), #selector(audioBegin))
        case .recording, .paused:
            let mmss = Self.mmss(audio.elapsed)
            return makeItem(String(format: L("停止录音（%@）"), mmss), #selector(audioStop))
        }
    }

    @objc private func menuAudioHUD() {
        DispatchQueue.main.async {
            AudioRecorderController.shared.prepare(nil)
        }
    }

    @objc private func audioStart(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let source = AudioRecorderController.Source(rawValue: raw) else { return }
        // 进入「待开始」：真正开录由 HUD 上的开始按钮触发
        AudioRecorderController.shared.prepare(source)
    }

    @objc private func audioBegin() { AudioRecorderController.shared.start() }
    @objc private func audioCancel() { AudioRecorderController.shared.cancel() }

    @objc private func menuImageStitch() { ImageStitchToolController.shared.show() }
    @objc private func menuColorSampler() { ColorPickerSession.shared.start() }
    @objc private func menuAudioExtract() { AudioExtractTool.pickAndExtract() }
    @objc private func menuImageConvert() { ImageConvertToolController.shared.show() }

    @objc private func menuEditAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = L("选择要编辑的音频")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AudioEditorPresenter.shared.show(url: url, origin: .manual)
    }

    @objc private func audioPause() { AudioRecorderController.shared.togglePause() }
    @objc private func audioStop() { AudioRecorderController.shared.stop() }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openRecordingHUD() {
        guard controller.state == .idle else { return }
        // 等菜单收起后显示现有底部录制 HUD（准备就绪状态）
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controller.state == .idle else { return }
            // 点菜单栏那一刻鼠标所在屏就是这次 HUD 的默认屏幕（与上次设置无关）
            if let screen = self.screenUnderMouse() {
                self.controller.pinHUDDisplay(screen.displayID)
            }
            RegionFrameOverlay.shared.hide()
            self.controller.openHUD()
        }
    }

    private func screenUnderMouse() -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// 录制 HUD 上切换 全屏 / 区域 / 窗口
    func chooseRecordingMode(_ mode: RecordingModeChoice) {
        guard controller.state == .idle || controller.state == .ready else { return }
        controller.setSessionFormat(.video)
        switch mode {
        case .fullScreen:
            WindowCaptureStore.shared.clear()
            RegionFrameOverlay.shared.hide()
            let settings = AppSettings.shared
            settings.captureMode = .display
            let screen = screenUnderMouse()
            if !settings.allDisplaysParallel, let screen {
                settings.selectedDisplayID = screen.displayID
            }
            if let screen {
                controller.pinHUDDisplay(screen.displayID)
            }
            if settings.allDisplaysParallel {
                controller.setSessionTarget(.allDisplays)
            } else if let screen {
                controller.setSessionTarget(.display(screen.displayID))
            }
            if controller.state == .ready {
                controller.confirmTarget()
            } else if controller.state == .idle {
                controller.arm()
            }
        case .region:
            WindowCaptureStore.shared.clear()
            beginSelection(.regionOnly)
        case .window:
            WindowCaptureStore.shared.clear()
            startWindowRecording()
        }
    }

    @objc private func menuToggle() { controller.toggle() }
    @objc private func menuCancelArmed() { controller.cancelArmed() }
    @objc private func menuPause() { controller.togglePause() }
    @objc private func menuCameraPreview() { CameraPiP.shared.togglePreview() }
    @objc private func menuScreenAnnotation() { ScreenAnnotationController.shared.toggle() }

    @objc private func menuMeasure() {
        Task { @MainActor in
            guard PermissionCenter.screenCaptureGranted() else {
                showScreenCapturePermissionAlert()
                return
            }
            await MeasurementController.shared.begin()
        }
    }

    // 菜单项 / 全局快捷键 共用入口
    func recordFullScreen() {
        // 并行录制开启时无需点选屏幕（点选流程会把开关改回单屏）：直接待开始，录全部显示器
        if AppSettings.shared.allDisplaysParallel {
            AppSettings.shared.captureMode = .display
            if let screen = screenUnderMouse() {
                controller.pinHUDDisplay(screen.displayID)
            }
            controller.setSessionTarget(.allDisplays)
            controller.arm()
            return
        }
        beginSelection(.displayOnly)
    }
    func recordRegionSelection() { beginSelection(.regionOnly) }
    func recordRegionGIFSelection() { beginSelection(.regionOnly, purpose: .recordGIF) }
    func screenshotFullScreen() {
        Task { @MainActor in
            guard PermissionCenter.screenCaptureGranted() else {
                showScreenCapturePermissionAlert()
                return
            }
            if AppSettings.shared.screenshotAnnotationMode == .inline {
                await InlineScreenshotController.shared.begin(fullScreen: true)
                return
            }
            // 独立窗口模式也直接冻结整屏并截当前鼠标所在屏幕，不再要求先框选/点屏
            let frozen = await ScreenshotController.shared.captureFrozenScreens()
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
                ?? NSScreen.main ?? NSScreen.screens.first
            guard let screen, let image = frozen[screen.displayID] else {
                let alert = NSAlert()
                alert.messageText = L("截图失败")
                alert.informativeText = L("无法采集当前屏幕画面，请检查屏幕录制权限后重试。")
                alert.addButton(withTitle: L("好"))
                runModalAlert(alert)
                return
            }
            ScreenshotController.shared.openCaptured(image)
        }
    }
    func screenshotRegionSelection() { beginSelection(.regionOnly, purpose: .screenshot) }
    func screenshotWindowSelection() { startWindowScreenshot() }
    func recognizeText() { beginSelection(.regionOnly, purpose: .ocr) }
    func scrollingScreenshot() { beginSelection(.regionOnly, purpose: .scrolling) }

    @objc private func recordDisplay() { recordFullScreen() }
    @objc private func recordRegion() { recordRegionSelection() }
    @objc private func recordRegionGIF() { recordRegionGIFSelection() }
    @objc private func screenshotDisplay() { screenshotFullScreen() }
    @objc private func screenshotRegion() { screenshotRegionSelection() }
    @objc private func screenshotWindow() { screenshotWindowSelection() }
    @objc private func ocrRegion() { recognizeText() }
    @objc private func qrRegion() { beginSelection(.regionOnly, purpose: .qr) }
    @objc private func translateRegion() { beginSelection(.regionOnly, purpose: .translate) }
    @objc private func openTranslateWindow() { TranslationPresenter.shared.present() }
    @objc private func openAIChat() { AIChatPresenter.shared.open() }
    @objc private func askAIImage() { beginSelection(.regionOnly, purpose: .aiImage) }
    @objc private func askAIOCR() { beginSelection(.regionOnly, purpose: .aiOCR) }
    @objc private func openAIHistory() { AIHistoryPresenter.shared.open() }
    @objc private func scrollingCapture() { scrollingScreenshot() }
    @objc private func recordWindow() { startWindowRecording() }

    func startWindowRecording() {
        Task { @MainActor in
            guard #available(macOS 14.0, *) else {
                let alert = NSAlert()
                alert.messageText = L("窗口录制需要 macOS 14 或更高版本")
                alert.addButton(withTitle: L("好"))
                runModalAlert(alert)
                return
            }
            guard PermissionCenter.screenCaptureGranted() else {
                showScreenCapturePermissionAlert()
                return
            }
            let previousTarget = controller.sessionTarget
            let restoreRegion: RegionSelection? = {
                guard controller.state == .ready, controller.targetChosen,
                      case .region(let region) = previousTarget else { return nil }
                return region
            }()
            WindowCaptureStore.shared.clear()
            RegionFrameOverlay.shared.hide()
            WindowPicker.shared.onPicked = { [weak self] in
                guard let self else { return }
                let target = WindowCaptureStore.shared.pendingTarget
                RegionFrameOverlay.shared.hide()
                self.controller.setSessionTarget(.window(bounds: target.bounds, displayID: target.displayID))
                self.controller.arm()
            }
            WindowPicker.shared.onCancelled = {
                if let restoreRegion {
                    RegionFrameOverlay.shared.show(region: restoreRegion)
                }
            }
            WindowPicker.shared.present()
        }
    }

    func startWindowScreenshot() {
        Task { @MainActor in
            guard #available(macOS 14.0, *) else {
                let alert = NSAlert()
                alert.messageText = L("窗口截图需要 macOS 14 或更高版本")
                alert.addButton(withTitle: L("好"))
                runModalAlert(alert)
                return
            }
            guard PermissionCenter.screenCaptureGranted() else {
                showScreenCapturePermissionAlert()
                return
            }
            WindowCaptureStore.shared.clear()
            WindowPicker.shared.onCancelled = nil
            WindowPicker.shared.onPicked = {
                guard let selection = WindowCaptureStore.shared.consume() else {
                    let alert = NSAlert()
                    alert.messageText = L("窗口截图失败")
                    alert.informativeText = L("没有获取到选中的窗口")
                    alert.addButton(withTitle: L("好"))
                    runModalAlert(alert)
                    return
                }
                ScreenshotController.shared.captureWindow(selection.filter, name: selection.name)
            }
            WindowPicker.shared.present()
        }
    }

    private func beginSelection(_ intent: SelectionIntent, purpose: SelectionPurpose = .record) {
        Task { @MainActor in
            guard PermissionCenter.screenCaptureGranted() else {
                showScreenCapturePermissionAlert()
                return
            }
            if purpose == .screenshot {
                if AppSettings.shared.screenshotAnnotationMode == .inline {
                    await InlineScreenshotController.shared.begin()
                    return
                }
                // 独立窗口模式也先把整屏冻结，再框选；之后从冻结图裁切，弹窗不会混进截图
                let frozen = await ScreenshotController.shared.captureFrozenScreens()
                guard !frozen.isEmpty else {
                    let alert = NSAlert()
                    alert.messageText = L("截图失败")
                    alert.informativeText = L("无法采集当前屏幕画面，请检查屏幕录制权限后重试。")
                    alert.addButton(withTitle: L("好"))
                    runModalAlert(alert)
                    return
                }
                SelectionController.shared.begin(intent, purpose: purpose,
                                                 autoSelectHoveredDisplay: intent == .displayOnly,
                                                 frozenImages: frozen)
                return
            }
            // 刷新显示器列表（同时验证权限有效），再进入对应的选择层
            _ = try? await DisplayCatalog.shared.refresh()
            SelectionController.shared.begin(intent, purpose: purpose,
                                             autoSelectHoveredDisplay: intent == .displayOnly)
        }
    }

    @objc private func menuSettings() { showSettings() }
    @objc private func annotateImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = L("选择要标注的图片")
        guard panel.runModal() == .OK, let url = panel.url,
              let image = NSImage(contentsOf: url),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let base = url.deletingPathExtension().lastPathComponent
        AnnotationEditorController.shared.open(image: cg, suggestedName: "\(base) - \(L("标注")).png", source: .existingFile)
    }
    @objc private func menuTrim() {
        if let url = controller.lastSavedFiles.first, FileManager.default.fileExists(atPath: url.path) {
            DispatchQueue.main.async {
                WorkbenchWindowController.shared.show(url: url, origin: .manual)
            }
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.movie]
            panel.allowsMultipleSelection = false
            panel.message = L("选择要裁剪的视频")
            if panel.runModal() == .OK, let url = panel.url {
                // Let the file panel and status menu finish dismissing before ordering the editor.
                DispatchQueue.main.async {
                    WorkbenchWindowController.shared.show(url: url, origin: .manual)
                }
            }
        }
    }
    private func showScreenCapturePermissionAlert() {
        let alert = NSAlert()
        alert.messageText = L("需要「屏幕录制」权限")
        alert.informativeText = L("请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 Sakura-Cap，然后重新开始录制。")
        alert.addButton(withTitle: L("打开设置"))
        alert.addButton(withTitle: L("取消"))
        if runModalAlert(alert) == .alertFirstButtonReturn {
            PermissionCenter.openScreenCaptureSettings()
        }
    }

    @objc private func menuQuit() {
        if controller.isBusy || AudioRecorderController.shared.isBusy {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("正在录制中，确定退出吗？")
            alert.informativeText = L("退出将中断当前录制并可能丢失未保存内容。")
            alert.addButton(withTitle: L("继续录制"))
            let quitButton = alert.addButton(withTitle: L("仍要退出"))
            quitButton.hasDestructiveAction = true
            guard runModalAlert(alert) == .alertSecondButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }

    // MARK: - 设置窗口

    func showSettings() {
        let window = ensureSettingsWindow()
        WindowPresentation.present(window)
    }

    static func showSettings(section: String) {
        guard let controller = sharedController else { return }
        controller.viewModel.settingsSection = section
        controller.showSettings()
    }

    private func ensureSettingsWindow() -> NSWindow {
        if let window = settingsWindow { return window }
        // 880 宽让「录制」页的成对控件默认并排显示（不够宽时会自动竖排，不裁切）
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 700),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Sakura-Cap"
        window.minSize = NSSize(width: 640, height: 520)
        WindowPresentation.configure(window)
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly
        window.isOpaque = false
        window.backgroundColor = .clear
        let hosting = NSHostingView(rootView: PanelView(viewModel: viewModel))
        hosting.wantsLayer = true
        window.contentView = hosting
        window.center()
        settingsWindow = window
        return window
    }

    // MARK: - 图标与计时

    private func refreshIcon() {
        guard let button = item.button else { return }
        let audioState = AudioRecorderController.shared.state
        let isRecordingVideo = controller.state == .recording && !controller.isPaused
        let isRecordingAudio = audioState == .recording
        // 彩色轮换只在活跃录制且未开启减少动态效果时生效
        if (!isRecordingVideo && !isRecordingAudio) || Motion.reduceMotion {
            stopRainbowIcon()
        }
        switch controller.state {
        case .idle:
            RegionFrameOverlay.shared.hide()
            button.contentTintColor = nil
            if audioState == .recording {
                if Motion.reduceMotion {
                    button.image = baseIcon(tint: .systemRed)
                } else {
                    startRainbowIcon()
                }
            } else if audioState == .paused {
                button.image = baseIcon(tint: .systemOrange)
            } else {
                button.image = baseIcon(tint: .systemPink)
            }
            button.title = ""
        case .ready:
            // 已选定范围、待用户确认开始
            button.contentTintColor = nil
            button.image = baseIcon(tint: .systemPink)
            button.title = ""
        case .preparing, .countdown:
            button.contentTintColor = nil
            button.image = baseIcon(tint: .systemBlue)
        case .finalizing:
            button.contentTintColor = nil
            button.image = baseIcon(tint: .secondaryLabelColor)
        case .recording:
            if controller.isPaused {
                button.contentTintColor = nil
                button.image = baseIcon(tint: .systemOrange)
            } else if Motion.reduceMotion {
                button.contentTintColor = nil
                button.image = baseIcon(tint: .systemRed)
            } else {
                startRainbowIcon()
            }
        }
        item.button?.title = ""
    }

    // MARK: - 录制中的彩色轮换图标

    /// 录制时菜单栏图标在光谱色间轮流变换，作为「正在录制」的醒目提示
    private static let rainbowPalette: [NSColor] = [
        .systemPink, .systemRed, .systemOrange, .systemYellow, .systemGreen,
        .systemTeal, .systemBlue, .systemIndigo, .systemPurple,
    ]
    private var rainbowIcons: [NSImage] = []
    private var rainbowTimer: Timer?
    private var rainbowIndex = 0

    private func startRainbowIcon() {
        guard rainbowTimer == nil else { return }
        if rainbowIcons.isEmpty {
            rainbowIcons = Self.rainbowPalette.compactMap { baseIcon(tint: $0) }
        }
        guard !rainbowIcons.isEmpty, let button = item.button else { return }
        rainbowIndex = 0
        button.contentTintColor = nil
        button.image = rainbowIcons[0]
        // .common 模式：菜单展开时也继续轮换
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.stepRainbowIcon() }
        }
        RunLoop.main.add(timer, forMode: .common)
        rainbowTimer = timer
    }

    private func stepRainbowIcon() {
        guard !rainbowIcons.isEmpty, item.button != nil else { return }
        rainbowIndex = (rainbowIndex + 1) % rainbowIcons.count
        item.button?.image = rainbowIcons[rainbowIndex]
    }

    private func stopRainbowIcon() {
        rainbowTimer?.invalidate()
        rainbowTimer = nil
        if controller.state == .idle || controller.state == .ready {
            rainbowIndex = 0
        }
    }

    static func mmss(_ interval: TimeInterval) -> String {
        let seconds = Int(interval)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

