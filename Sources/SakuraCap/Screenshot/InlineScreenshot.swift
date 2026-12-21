// [INPUT]: 依赖原地截图视图、共用命令与共享选色浮层。
// [OUTPUT]: 提供原地截图控制器、浮动工具栏与单键快捷操作转发。
// [POS]: Screenshot 的冻结画面标注入口，协调多屏和识别会话。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

/// Frozen desktop and the regular editor share a canvas and command implementation.
@MainActor
final class InlineScreenshotController: NSObject {
    static let shared = InlineScreenshotController()

    private var windows: [InlineScreenshotWindow] = []
    private var toolbar: NSPanel?
    private var quickRail: NSPanel?
    private var properties: NSPanel?
    private weak var activeView: InlineScreenshotView?
    private var actions: AnnotationEditorActions?
    private var previousApp: NSRunningApplication?
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var preparing = false
    private var sessionID = UUID()
    private var hiddenControls = false
    private var suspensionCount = 0
    private var toolPicker: NSSegmentedControl?
    private var adjustButton: NSButton?
    private var undoButton: NSButton?
    private var redoButton: NSButton?
    private var deleteButton: NSButton?
    private var clearButton: NSButton?
    private var copyButton: NSButton?
    private var saveButton: NSButton?
    private var magnifierButton: NSButton?
    private var eyedropperButton: NSButton?
    private var measureButton: NSButton?
    private var zoomLabel: NSTextField?
    private var colorPicker: ColorPickerButton?
    private var widthSlider: NSSlider?
    private var fontSizeSlider: NSSlider?
    private var fontSizeValue: NSTextField?
    private var fontSizeLabel: NSTextField?
    private var sizePresetPicker: NSSegmentedControl?
    private var arrowStyleLabel: NSTextField?
    private var arrowStylePicker: NSSegmentedControl?
    private var widthLabel: NSTextField?
    private var mosaicSlider: NSSlider?
    private var mosaicPicker: NSSegmentedControl?
    private var redactButton: NSButton?
    private var colorProperties: NSStackView?
    private var mosaicProperties: NSStackView?
    private var shapeFillPicker: NSSegmentedControl?
    private var shapeProperties: NSStackView?
    private var quickButtons: [NSButton] = []
    private let tools = AnnotationTool.toolbarCases.filter { $0 != .magnifier }

    var isActive: Bool { preparing || !windows.isEmpty }
    private var panels: [NSPanel] { [toolbar, quickRail, properties].compactMap { $0 } }

    /// 原地标注入口；fullScreen = true 时冻结后直接选中整屏，不再要求框选。
    func begin(fullScreen: Bool = false) async {
        guard !isActive, !SelectionController.shared.isActive else { return }
        guard #available(macOS 14.0, *) else {
            let alert = NSAlert()
            alert.messageText = L("截图需要 macOS 14 或更高版本")
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert)
            return
        }
        // Close the live drawing surface before freezing, not while taking each display.
        ScreenAnnotationController.shared.close()
        preparing = true
        let session = UUID()
        sessionID = session
        previousApp = NSWorkspace.shared.frontmostApplication
        let screens = NSScreen.screens
        let pointer = NSEvent.mouseLocation
        var hiddenForCapture = ScreenshotController.hideOwnFloatingWindows()
        defer {
            if !hiddenForCapture.isEmpty {
                ScreenshotController.restoreOwnFloatingWindows(hiddenForCapture)
            }
        }
        do {
            var snapshots: [(NSScreen, CGImage)] = []
            // Do not show any overlay until every display has been captured.
            for screen in screens {
                let image = try await ScreenshotController.shared.captureImage(displayID: screen.displayID, region: nil)
                guard sessionID == session else { return }
                snapshots.append((screen, image))
            }
            guard sessionID == session else { return }
            guard screens.map(\.frame) == NSScreen.screens.map(\.frame),
                  screens.map(\.displayID) == NSScreen.screens.map(\.displayID) else {
                throw URLError(.cancelled)
            }
            if !hiddenForCapture.isEmpty {
                ScreenshotController.restoreOwnFloatingWindows(hiddenForCapture)
                hiddenForCapture = []
            }
            preparing = false
            present(snapshots: snapshots, pointer: pointer, fullScreen: fullScreen)
        } catch {
            guard sessionID == session else { return }
            preparing = false
            previousApp = nil
            if (error as? URLError)?.code == .cancelled || error is CancellationError {
                return
            }
            let alert = NSAlert()
            alert.messageText = L("截图失败")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert)
        }
    }

    func present(snapshots: [(NSScreen, CGImage)], pointer: CGPoint, fullScreen: Bool = false) {
        guard !snapshots.isEmpty, windows.isEmpty else { return }
        hiddenControls = false
        sessionID = UUID()
        NSApp.activate(ignoringOtherApps: true)
        for (screen, image) in snapshots {
            let view = InlineScreenshotView(frame: CGRect(origin: .zero, size: screen.frame.size), image: image)
            view.canvas.pointScale = CGFloat(image.width) / max(screen.frame.width, 1)
            let window = InlineScreenshotWindow(contentRect: screen.frame, styleMask: .borderless,
                                                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.level = WindowPresentation.Levels.captureOverlay
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.acceptsMouseMovedEvents = true
            window.contentView = view
            view.onSelectionChanged = { [weak self, weak view] in
                guard let self, let view else { return }
                self.activate(view)
            }
            view.onCancel = { [weak self] in self?.confirmCancelIfEdited() }
            view.canvas.onChange = { [weak self, weak view] in
                view?.refreshSelection()
                self?.refreshControls()
            }
            windows.append(window)
        }
        let target = windows.first { $0.frame.contains(pointer) } ?? windows[0]
        makeToolbar(availableWidth: snapshots.map { $0.0.visibleFrame.width }.min() ?? target.frame.width)
        for window in windows {
            Motion.fadeInWindow(window, finalOrigin: window.frame.origin, duration: Motion.fast)
        }
        target.makeKey()
        target.makeFirstResponder(target.contentView)
        // 原地标注统一从「框选」开始：先冻结整屏，但不预选任何范围。
        // 想截整屏用双击空白处或 ⌘A（见 InlineScreenshotView / handleKeyDown），
        // 所以「全屏截图」和「区域截图」两个入口在原地模式下收敛为同一个框选流程。
        if let view = target.contentView as? InlineScreenshotView {
            activate(view)
            if fullScreen {
                view.setSelection(view.bounds)
                refreshControls()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }
    }

    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53, colorPicker?.popover?.isShown == true {
            colorPicker?.closePalette()
            return nil
        }
        guard let window = event.window,
              self.windows.contains(where: { $0 === window }) || self.panels.contains(where: { $0 === window }) else { return event }
        let canvas = self.activeView?.canvas
        if event.keyCode == 53 {
            if canvas?.recognitionAction != nil || canvas?.isPickingColor == true || canvas?.isMeasuring == true || canvas?.hasMeasurement == true {
                canvas?.cancelOperation(nil)
                activeView?.setRecognitionSelectionActive(false)
                self.refreshControls()
            } else if event.window?.firstResponder is NSTextView {
                canvas?.finishTextEditing()
            } else if let view = activeView, let canvas {
                // Esc 逐层退回（对齐 MSnip）：选中标注 → 当前工具 → 选区 → 退出
                if !view.adjustingSelection {
                    if canvas.selectedAnnotation != nil {
                        canvas.selectedIndex = nil
                        canvas.needsDisplay = true
                        self.refreshControls()
                    } else if canvas.tool != .select {
                        canvas.tool = .select
                        view.adjustingSelection = true
                        view.window?.makeFirstResponder(view)
                        self.refreshControls()
                    } else if view.selection != nil {
                        view.setSelection(nil)
                        self.refreshControls()
                    } else {
                        self.confirmCancelIfEdited()
                    }
                } else if view.selection != nil {
                    view.setSelection(nil)
                    self.refreshControls()
                } else {
                    self.confirmCancelIfEdited()
                }
            } else { self.confirmCancelIfEdited() }
            return nil
        }
        guard !(event.window?.firstResponder is NSTextView) else { return event }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": self.actions?.copyTapped(); return nil
            case "s": self.actions?.saveTapped(); return nil
            case "a":
                // 整屏 = 选区态里的手势，不占用独立入口
                if let view = activeView { view.setSelection(view.bounds) }
                return nil
            case "z":
                if event.modifierFlags.contains(.shift) { canvas?.redo() } else { canvas?.undo() }
                return nil
            case "y": canvas?.redo(); return nil
            default: break
            }
        }
        if let view = activeView, view.adjustingSelection,
           !(event.window?.firstResponder is NSTextView),
           canvas?.recognitionAction == nil, canvas?.isPickingColor != true,
           canvas?.isMeasuring != true, !view.isDraggingSelection,
           view.handleSelectionKey(event) {
            self.refreshControls()
            return nil
        }
        if let view = activeView, canvas?.recognitionAction == nil,
           !view.isDraggingSelection,
           handleCanvasShortcutKey(event, in: view) {
            self.refreshControls()
            return nil
        }
        if let view = activeView, !view.adjustingSelection,
           !(event.window?.firstResponder is NSTextView),
           canvas?.recognitionAction == nil, canvas?.isPickingColor != true,
           canvas?.isMeasuring != true,
           handleCanvasArrowKey(event, in: view) {
            self.refreshControls()
            return nil
        }
        if event.keyCode == 48 {
            self.hiddenControls.toggle()
            self.refreshControls()
            if self.hiddenControls, let level = activeView?.window?.level {
                Toast.show(title: L("已隐藏工具栏"),
                           detail: L("按 Tab 键可随时恢复"),
                           level: WindowPresentation.Levels.captureToast)
            }
            return nil
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if activeView?.selection != nil {
                if event.modifierFlags.contains(.shift) { self.actions?.saveTapped() }
                else { self.actions?.copyTapped() }
            }
            return nil
        }
        if event.keyCode == 51 || event.keyCode == 117 { canvas?.deleteSelected(); return nil }
        return event
    }

    /// MSnip 风格单键快捷操作：输出（C/S/P/T/Y/Q/H）、工具切换（R/A/D/W/N/M）与标注大小（[ ] - =）。
    private func handleCanvasShortcutKey(_ event: NSEvent, in view: InlineScreenshotView) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control),
              let key = screenshotShortcutKey(for: event), key.count == 1 else { return false }
        let shift = modifiers.contains(.shift)
        let canvas = view.canvas
        let adjusting = view.adjustingSelection
        let hasSelection = view.selection != nil
        let busyTransient = canvas.isPickingColor || canvas.isMeasuring || canvas.hasMeasurement

        if key == "h" {
            view.showShortcutTips.toggle()
            return true
        }
        if key == "q" {
            confirmCancelIfEdited()
            return true
        }
        if adjusting, ["u", "f", "e"].contains(key) { return false }
        if ["i", "o", "z"].contains(key) {
            guard !busyTransient else { return true }
            if adjusting {
                if !view.acceptHoverSelection() { return true }
            }
            guard view.selection != nil else { return true }
            useCanvas()
            switch key {
            case "i": actions?.eyedropperTapped()
            case "z": actions?.measureTapped()
            default: canvas.tool = canvas.tool == .magnifier ? .select : .magnifier
            }
            return true
        }
        if ["r", "a", "d", "w", "n", "m"].contains(key) {
            guard !busyTransient else { return true }
            if adjusting {
                if !view.acceptHoverSelection() { return true }
            }
            guard view.selection != nil else { return true }
            useCanvas()
            switch key {
            case "r": canvas.tool = shift ? .ellipse : .rectangle
            case "a": canvas.tool = .arrow
            case "d": canvas.tool = .pen
            case "w": canvas.tool = .text
            case "n": canvas.tool = .number
            case "m":
                canvas.tool = .mosaic
                canvas.applyMosaicStyle(shift ? .blur : .pixelate)
            default: break
            }
            return true
        }
        if key == "[" || key == "-" || key == "]" || key == "=" || key == "+" {
            guard hasSelection, !busyTransient else { return true }
            let increase = key == "]" || key == "=" || key == "+"
            let delta: CGFloat = increase ? (shift ? 3 : 1) : (shift ? -3 : -1)
            adjustAnnotationSize(by: delta, in: view)
            return true
        }
        switch key {
        case "c":
            if hasSelection { actions?.copyTapped() }
            return true
        case "s":
            if hasSelection { actions?.saveTapped() }
            return true
        case "p":
            if hasSelection { actions?.pinTapped() }
            return true
        case "t":
            if hasSelection {
                useCanvas()
                useCurrentSelection(.ocr)
            }
            return true
        case "y":
            if hasSelection {
                useCanvas()
                useCurrentSelection(.translate)
            }
            return true
        default:
            return false
        }
    }

    private func adjustAnnotationSize(by delta: CGFloat, in view: InlineScreenshotView) {
        let canvas = view.canvas
        let tool = canvas.selectedAnnotation?.tool ?? canvas.tool
        switch tool {
        case .text:
            canvas.applyTextFontSize(canvas.currentTextFontSize + delta * 2)
        case .number:
            canvas.applyNumberSize(canvas.currentNumberSize + delta * 4)
        case .mosaic:
            canvas.applyMosaicStrength(canvas.currentMosaicStrength + delta)
        default:
            let current = canvas.selectedAnnotation?.lineWidth ?? canvas.lineWidth
            canvas.applyLineWidth(min(20, max(1, current + delta)))
        }
    }

    /// 标注模式下方向键：移动选中标注（Shift 5px）；未选中时 ↑/→ 调大、↓/← 调小当前工具/标注。
    private func handleCanvasArrowKey(_ event: NSEvent, in view: InlineScreenshotView) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control) else { return false }
        let (dx, dy): (CGFloat, CGFloat)
        switch event.keyCode {
        case 123: (dx, dy) = (-1, 0)
        case 124: (dx, dy) = (1, 0)
        case 125: (dx, dy) = (0, 1)
        case 126: (dx, dy) = (0, -1)
        default: return false
        }
        let step: CGFloat = modifiers.contains(.shift) ? 5 : 1
        if view.canvas.selectedAnnotation != nil {
            return view.canvas.nudgeSelectedAnnotation(dx: dx, dy: dy, step: step)
        }
        guard view.selection != nil, view.canvas.tool != .select else { return false }
        let growing = dy < 0 || dx > 0
        let delta: CGFloat = growing ? (modifiers.contains(.shift) ? 3 : 1) : (modifiers.contains(.shift) ? -3 : -1)
        adjustAnnotationSize(by: delta, in: view)
        return true
    }

    private func activate(_ view: InlineScreenshotView) {
        if activeView !== view {
            colorPicker?.closePalette()
            activeView?.canvas.finishTextEditing()
            activeView?.setSelection(nil, notify: false)
            activeView = view
            view.adjustingSelection = true
            let commands = AnnotationEditorActions(canvas: view.canvas, suggestedName: FileName.make(ext: "png"),
                renderImage: { [weak view] in view?.renderedSelection() }, onClose: { [weak self] in self?.close() })
            let session = sessionID
            commands.isValid = { [weak self, weak view] in self?.sessionID == session && self?.activeView === view }
            commands.notify = { [weak view] title, detail in
                Toast.show(title: title, detail: detail,
                           level: WindowPresentation.Levels.captureToast)
            }
            commands.recognitionBounds = { [weak view] in view?.pixelSelection }
            commands.onChange = { [weak self] in self?.refreshControls() }
            commands.suspend = { [weak self] in
                guard let self, self.sessionID == session else { return }
                self.suspensionCount += 1
                self.windows.forEach { $0.orderOut(nil) }
                self.panels.forEach { $0.orderOut(nil) }
            }
            commands.resume = { [weak self] in
                guard let self, self.sessionID == session else { return }
                self.suspensionCount = max(0, self.suspensionCount - 1)
                if self.suspensionCount == 0 { self.restoreWindows() }
            }
            // Result windows use the regular floating level. Lower the frozen desktop
            // while keeping this session editable, rather than hiding its results.
            commands.preparePresentation = { [weak self] in
                guard let self, self.sessionID == session else { return }
                self.windows.forEach { $0.level = .normal }
                self.panels.forEach { $0.level = .floating }
            }
            commands.askAIButton = quickButtons[safe: 3]
            actions = commands
            colorPicker?.selectedColor = view.canvas.color
            view.canvas.onRecognitionSelection = { [weak commands, weak view] action, rect in
                view?.setRecognitionSelectionActive(false)
                commands?.recognize(action, in: rect)
            }
            view.canvas.onColorPicked = { [weak self, weak commands] color in
                self?.colorPicker?.selectedColor = color
                commands?.pickColor(color)
                self?.refreshControls()
            }
            positionToolbar()
        }
        view.window?.makeKey()
        refreshControls()
    }

    private func makeToolbar(availableWidth: CGFloat) {
        let adjust = button(.scan, "调整选区", #selector(adjustSelection))
        adjustButton = adjust
        let picker = NSSegmentedControl()
        picker.segmentCount = tools.count
        picker.trackingMode = .selectOne
        picker.selectedSegment = -1
        picker.segmentStyle = .rounded
        picker.selectedSegmentBezelColor = .controlAccentColor
        picker.target = self
        picker.action = #selector(toolChanged)
        for (index, tool) in tools.enumerated() {
            picker.setImage(tool.icon.image(accessibilityDescription: tool.label), forSegment: index)
            picker.setWidth(28, forSegment: index)
            picker.setToolTip(tool.label, forSegment: index)
        }
        picker.setAccessibilityLabel(L("标注工具"))
        toolPicker = picker
        let undo = button(.undo2, "撤销", #selector(undo))
        let redo = button(.redo2, "下一步", #selector(redo))
        let del = button(.trash2, "删除选中标注", #selector(deleteAnnotation))
        let clr = button(.eraser, "清空", #selector(clear))
        undoButton = undo
        redoButton = redo
        deleteButton = del
        clearButton = clr
        let edit = row([adjust, separator(), picker, separator(), undo, redo, del, clr])
        let zoom = NSTextField(labelWithString: "100%")
        zoom.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoom.alignment = .center
        zoom.widthAnchor.constraint(equalToConstant: 40).isActive = true
        zoomLabel = zoom
        let magnifier = button(.scanSearch, "放大镜：拖出圆形区域，将其中的图片放大 2 倍", #selector(magnifier))
        magnifierButton = magnifier
        let eyedropper = button(.pipette, "吸管：点击图片取色并复制 HEX", #selector(eyedropper))
        eyedropperButton = eyedropper
        let measure = button(.ruler, "测量：移动测元素宽高，点击两点测间距", #selector(measure))
        measureButton = measure
        let copy = NSButton(title: L("拷贝"), target: self, action: #selector(copyTapped))
        let save = NSButton(title: L("保存"), target: self, action: #selector(save))
        for button in [copy, save] {
            button.bezelStyle = .rounded
            SettingsAppearance.styleToolbarButton(button)
        }
        save.contentTintColor = .controlAccentColor
        copy.toolTip = L("拷贝") + " (C / ↩)"
        save.toolTip = L("保存") + " (S / ⇧↩)"
        copyButton = copy
        saveButton = save
        let cancelBtn = button(.x, "删除截图", #selector(cancel))
        cancelBtn.toolTip = L("删除截图") + " (Esc)"
        let utility = row([button(.zoomOut, "缩小", #selector(zoomOut)), zoom,
                           button(.zoomIn, "放大", #selector(zoomIn)),
                           button(.maximize, "适应", #selector(fit)), separator(),
                           button(.pin, "定住", #selector(pin)), eyedropper, measure, magnifier,
                           separator(), copy, save, cancelBtn])
        let content = row([edit, separator(), utility])
        if content.fittingSize.width + 24 > availableWidth - 32 {
            content.orientation = .vertical
            content.alignment = .centerX
            content.arrangedSubviews[1].isHidden = true
        }
        toolbar = panel(content, identifier: "inline.tools")

        let rail = NSStackView()
        rail.orientation = .vertical
        rail.spacing = 8
        for (index, entry) in [(LucideIcon.scanText, "取字"), (.scanQrCode, "二维码"),
                               (.languages, "翻译"), (.sparkles, "问 AI"), (.cloudUpload, "上传图床")].enumerated() {
            let control = button(entry.0, entry.1, #selector(quickAction(_:)), size: 44)
            // Match the standalone editor and keep the rail compact.  Names remain
            // available through the tooltip and accessibility label.
            control.title = ""
            control.imagePosition = .imageOnly
            control.tag = index
            if index == 0 || index == 2 {
                control.toolTip = L("点击选择识别当前区域或重新框选")
            }
            quickButtons.append(control)
            rail.addArrangedSubview(control)
        }
        quickRail = panel(rail, identifier: "inline.quick")

        let color = ColorPickerButton()
        color.onSelect = { [weak self] value in self?.activeView?.canvas.applyColor(value) }
        color.onEditingChange = { [weak self] active in self?.activeView?.canvas.setColorEditing(active) }
        colorPicker = color
        let width = NSSlider(value: 4, minValue: 1, maxValue: 20, target: self, action: #selector(widthChanged(_:)))
        width.widthAnchor.constraint(equalToConstant: 100).isActive = true
        width.setAccessibilityLabel(L("粗细"))
        widthSlider = width
        let fontLabel = NSTextField(labelWithString: L("字号"))
        // 与独立编辑器参数条同款：滑块 + 数值，吸附到工具栏字号档位
        let fontSlider = NSSlider(value: 28, minValue: 12, maxValue: 112,
                                  target: self, action: #selector(fontSizeChanged(_:)))
        fontSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        fontSlider.setAccessibilityLabel(L("字号"))
        let fontNumber = NSTextField(labelWithString: "28")
        fontNumber.widthAnchor.constraint(equalToConstant: 34).isActive = true
        fontSizeLabel = fontLabel
        fontSizeSlider = fontSlider
        fontSizeValue = fontNumber
        let sizePreset = NSSegmentedControl(labels: [L("小号"), L("中号"), L("大号")],
                                            trackingMode: .selectOne, target: self, action: #selector(sizePresetChanged(_:)))
        for index in 0..<sizePreset.segmentCount { sizePreset.setWidth(40, forSegment: index) }
        sizePreset.selectedSegment = -1
        sizePreset.setAccessibilityLabel(L("字号预设"))
        sizePresetPicker = sizePreset
        let arrowLabel = NSTextField(labelWithString: L("样式"))
        let arrowPicker = NSSegmentedControl(labels: ArrowStyle.allCases.map(\.label), trackingMode: .selectOne,
                                             target: self, action: #selector(arrowStyleChanged(_:)))
        arrowPicker.selectedSegment = 0
        arrowStyleLabel = arrowLabel
        arrowStylePicker = arrowPicker
        let widthTitle = NSTextField(labelWithString: L("粗细"))
        widthLabel = widthTitle
        colorProperties = row([color, separator(), fontLabel, sizePreset, fontSlider, fontNumber,
                               separator(), arrowLabel, arrowPicker, widthTitle, width])
        let shapeFill = NSSegmentedControl()
        shapeFill.segmentCount = 2
        shapeFill.trackingMode = .selectOne
        shapeFill.segmentStyle = .rounded
        shapeFill.setWidth(30, forSegment: 0)
        shapeFill.setWidth(30, forSegment: 1)
        shapeFill.target = self
        shapeFill.action = #selector(shapeFillChanged(_:))
        shapeFillPicker = shapeFill
        updateShapeFillControl(for: .rectangle)
        shapeProperties = row([shapeFill])
        let styles = NSSegmentedControl(labels: MosaicStyle.allCases.map(\.label), trackingMode: .selectOne,
                                        target: self, action: #selector(mosaicStyleChanged(_:)))
        styles.selectedSegment = 0
        mosaicPicker = styles
        let strength = NSSlider(value: 4, minValue: 1, maxValue: 10, target: self, action: #selector(mosaicChanged(_:)))
        strength.widthAnchor.constraint(equalToConstant: 90).isActive = true
        strength.setAccessibilityLabel(L("马赛克程度"))
        mosaicSlider = strength
        let redact = NSButton(title: L("脱敏"), target: self, action: #selector(redactTapped))
        redact.image = LucideIcon.shieldCheck.image(size: 13, accessibilityDescription: L("脱敏"))
        redact.imagePosition = .imageLeading
        redact.bezelStyle = .rounded
        redact.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        SettingsAppearance.styleToolbarButton(redact)
        redact.toolTip = L("一键脱敏敏感信息（邮箱、手机号、银行卡、API Key）")
        redact.setAccessibilityLabel(L("脱敏"))
        redactButton = redact
        mosaicProperties = row([styles, separator(), NSTextField(labelWithString: L("程度")), strength,
                                separator(), redact])
        // Keep the mosaic segment first in the hierarchy for existing UI
        // automation; shape controls are contextual and follow it.
        let propertyStack = row([mosaicProperties!, colorProperties!, shapeProperties!])
        properties = panel(propertyStack, identifier: "inline.properties")
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return line
    }

    private func button(_ icon: LucideIcon, _ title: String, _ action: Selector, size: CGFloat = 28) -> NSButton {
        let button = HoverIconButton(frame: NSRect(x: 0, y: 0, width: size, height: size))
        button.cornerRadius = size > 28 ? 8 : 6
        button.target = self
        button.action = action
        button.image = icon.image(size: size > 28 ? 17 : 14, accessibilityDescription: L(title))
        button.toolTip = L(title)
        button.setAccessibilityLabel(L(title))
        button.widthAnchor.constraint(equalToConstant: size).isActive = true
        button.heightAnchor.constraint(equalToConstant: size).isActive = true
        return button
    }

    private func panel(_ stack: NSStackView, identifier: String) -> NSPanel {
        let size = CGSize(width: stack.fittingSize.width + 24, height: stack.fittingSize.height + 20)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier(identifier)
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = WindowPresentation.Levels.captureChrome
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.borderWidth = 0.5
        background.layer?.borderColor = NSColor.separatorColor.cgColor
        background.layer?.masksToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: background.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -10)
        ])
        panel.contentView = background
        return panel
    }

    private func positionToolbar() {
        guard let toolbar, let view = activeView, let window = view.window else { return }
        let frame = window.screen?.visibleFrame ?? window.frame
        toolbar.setFrameOrigin(CGPoint(x: frame.midX - toolbar.frame.width / 2, y: frame.minY + 18))
        if let rail = quickRail {
            rail.setFrameOrigin(CGPoint(x: frame.maxX - rail.frame.width - 18, y: frame.midY - rail.frame.height / 2))
        }
    }

    private func updateShapeFillControl(for tool: AnnotationTool) {
        let icons: [LucideIcon] = tool == .ellipse ? [.circle, .circleFilled] : [.rectangleHorizontal, .rectangleHorizontalFilled]
        let labels = tool == .ellipse ? [L("空心椭圆"), L("实心椭圆")] : [L("空心矩形"), L("实心矩形")]
        for index in 0..<2 {
            shapeFillPicker?.setImage(icons[index].image(accessibilityDescription: labels[index]),
                                      forSegment: index)
            shapeFillPicker?.setToolTip(labels[index], forSegment: index)
        }
    }

    private func refreshControls() {
        let canvas = activeView?.canvas
        let selected = activeView?.selection != nil
        toolPicker?.isEnabled = selected
        copyButton?.isEnabled = selected
        saveButton?.isEnabled = selected
        undoButton?.isEnabled = canvas?.canUndo ?? false
        redoButton?.isEnabled = canvas?.canRedo ?? false
        deleteButton?.isEnabled = selected && canvas?.selectedAnnotation != nil
        clearButton?.isEnabled = selected && ((!(canvas?.annotations.isEmpty ?? true)) || (canvas?.hasMeasurement == true))
        adjustButton?.state = activeView?.adjustingSelection == true ? .on : .off
        if let adjustButton {
            SettingsAppearance.setToolActive(adjustButton, activeView?.adjustingSelection == true)
        }
        toolPicker?.selectedSegment = activeView?.adjustingSelection == true ? -1 : tools.firstIndex(of: canvas?.tool ?? .select) ?? -1
        let magnifierActive = canvas?.tool == .magnifier && activeView?.adjustingSelection == false
        magnifierButton?.state = magnifierActive ? .on : .off
        if let magnifierButton { SettingsAppearance.setToolActive(magnifierButton, magnifierActive) }
        if let eyedropperButton { SettingsAppearance.setToolActive(eyedropperButton, canvas?.isPickingColor == true) }
        if let measureButton { SettingsAppearance.setToolActive(measureButton, canvas?.isMeasuring == true) }
        zoomLabel?.stringValue = "\(Int(((canvas?.zoom ?? 1) * 100).rounded()))%"
        let propertyTool = canvas?.selectedAnnotation?.tool ?? canvas?.tool ?? .select
        let mosaic = propertyTool == .mosaic
        let text = propertyTool == .text
        let number = propertyTool == .number
        let arrow = propertyTool == .arrow
        let shape = propertyTool == .rectangle || propertyTool == .ellipse
        colorProperties?.isHidden = mosaic
        shapeProperties?.isHidden = !shape
        if shape {
            updateShapeFillControl(for: propertyTool)
            shapeFillPicker?.selectedSegment = (canvas?.selectedAnnotation?.isFilled ?? canvas?.shapeFilled ?? false) ? 1 : 0
        }
        mosaicProperties?.isHidden = !mosaic
        redactButton?.isEnabled = !(actions?.isRedactBusy ?? false)
        let showSize = text || number
        fontSizeLabel?.stringValue = number ? L("大小") : L("字号")
        fontSizeLabel?.isHidden = !showSize
        sizePresetPicker?.isHidden = !showSize
        fontSizeSlider?.isHidden = !showSize
        fontSizeValue?.isHidden = !showSize
        arrowStyleLabel?.isHidden = !arrow
        arrowStylePicker?.isHidden = !arrow
        if let slider = fontSizeSlider {
            let range = number ? AnnotationCanvas.numberSizeRange : 12...112
            slider.minValue = Double(range.lowerBound)
            slider.maxValue = Double(range.upperBound)
        }
        let filledShape = shape && (canvas?.selectedAnnotation?.isFilled ?? canvas?.shapeFilled ?? false)
        widthSlider?.isHidden = text || number || filledShape
        widthLabel?.isHidden = text || number || filledShape
        widthSlider?.doubleValue = Double(canvas?.selectedAnnotation?.lineWidth ?? canvas?.lineWidth ?? 4)
        let fontSize = number ? (canvas?.currentNumberSize ?? 40) : (canvas?.currentTextFontSize ?? 28)
        if showSize {
            fontSizeSlider?.doubleValue = fontSize.rounded()
            fontSizeValue?.stringValue = "\(Int(fontSize.rounded()))"
            let presets = number ? AnnotationCanvas.numberSizePresets : AnnotationCanvas.textFontSizePresets
            sizePresetPicker?.selectedSegment = presets.indices.first { abs(presets[$0] - fontSize) < 0.5 } ?? -1
        }
        if arrow {
            arrowStylePicker?.selectedSegment = canvas?.currentArrowStyle.rawValue ?? 0
        }
        colorPicker?.selectedColor = canvas?.selectedAnnotation?.color ?? canvas?.color ?? .systemRed
        mosaicSlider?.doubleValue = Double(canvas?.currentMosaicStrength ?? 4)
        mosaicPicker?.selectedSegment = canvas?.selectedAnnotation?.mosaicStyle.rawValue ?? canvas?.mosaicStyle.rawValue ?? 0
        let busy = [actions?.isOCRBusy, actions?.isBarcodeBusy, actions?.isTranslationBusy,
                    false, actions?.isUploadBusy]
        let activeRecognition = canvas?.recognitionAction
        for (index, button) in quickButtons.enumerated() {
            button.isEnabled = selected && busy[index] != true
            let active = switch index {
            case 0: activeRecognition == .ocr
            case 1: activeRecognition == .barcode
            case 2: activeRecognition == .translate
            default: false
            }
            // Busy work is shown by the disabled control. Keep the selected
            // treatment for the temporary drag-selection state only, so a
            // completed request cannot leave a button looking latched.
            SettingsAppearance.setToolActive(button, active)
        }
        let showControls = selected && !hiddenControls && suspensionCount == 0 && !(activeView?.isDraggingSelection ?? false)
        for panel in [toolbar, quickRail].compactMap({ $0 }) {
            if showControls {
                if !panel.isVisible {
                    Motion.fadeInWindow(panel,
                                        finalOrigin: panel.frame.origin,
                                        slideY: 0,
                                        duration: Motion.fast)
                }
            } else if panel.isVisible {
                panel.orderOut(nil)
            }
        }
        let needsProperties = showControls && activeView?.adjustingSelection == false &&
            [.pen, .arrow, .rectangle, .ellipse, .text, .number, .mosaic].contains(propertyTool)
        if let properties, let content = properties.contentView, let toolbar, needsProperties {
            content.layoutSubtreeIfNeeded()
            let stack = content.subviews[0]
            let propSize = CGSize(width: stack.fittingSize.width + 24, height: stack.fittingSize.height + 20)
            let visible = toolbar.screen?.visibleFrame ?? activeView?.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            let desiredY = toolbar.frame.maxY + 10
            let fitsAbove = visible.map { desiredY + propSize.height <= $0.maxY - 8 } ?? true
            let y = fitsAbove ? desiredY : toolbar.frame.minY - propSize.height - 10
            let rawX = toolbar.frame.minX + 12
            let x = visible.map { min(max($0.minX + 8, rawX), $0.maxX - propSize.width - 8) } ?? rawX
            let targetFrame = NSRect(origin: CGPoint(x: x, y: y), size: propSize)
            let wasVisible = properties.isVisible
            if !wasVisible {
                properties.setFrame(targetFrame, display: true)
                if toolbar.childWindows?.contains(properties) != true {
                    toolbar.addChildWindow(properties, ordered: .above)
                }
                Motion.fadeInWindow(properties,
                                    finalOrigin: targetFrame.origin,
                                    slideY: 0,
                                    duration: Motion.fast)
            } else {
                if toolbar.childWindows?.contains(properties) != true {
                    toolbar.addChildWindow(properties, ordered: .above)
                }
                if abs(properties.frame.width - propSize.width) > 0.5 ||
                    abs(properties.frame.height - propSize.height) > 0.5 ||
                    abs(properties.frame.origin.x - targetFrame.origin.x) > 0.5 ||
                    abs(properties.frame.origin.y - targetFrame.origin.y) > 0.5 {
                    Motion.setFrame(properties, to: targetFrame, display: true, animate: true, duration: Motion.fast)
                }
            }
        } else if let properties {
            toolbar?.removeChildWindow(properties)
            properties.orderOut(nil)
        }
    }

    @objc private func adjustSelection() {
        activeView?.canvas.finishTextEditing()
        activeView?.canvas.cancelOperation(nil)
        activeView?.adjustingSelection = true
        refreshControls()
    }

    private func useCanvas() {
        activeView?.canvas.finishTextEditing()
        activeView?.adjustingSelection = false
        activeView?.window?.makeKey()
        activeView?.window?.makeFirstResponder(activeView?.canvas)
    }

    @objc private func shapeFillChanged(_ sender: NSSegmentedControl) {
        activeView?.canvas.applyShapeFilled(sender.selectedSegment == 1)
        refreshControls()
    }

    @objc private func toolChanged() {
        guard let picker = toolPicker, tools.indices.contains(picker.selectedSegment), let view = activeView else { return }
        let tool = tools[picker.selectedSegment]
        useCanvas()
        view.canvas.tool = tool
        refreshControls()
    }
    @objc private func widthChanged(_ sender: NSSlider) { activeView?.canvas.applyLineWidth(CGFloat(sender.doubleValue)) }
    @objc private func fontSizeChanged(_ sender: NSSlider) {
        // 连续字号，不吸附档位（同独立编辑器参数条）
        let value = CGFloat(sender.doubleValue.rounded())
        fontSizeValue?.stringValue = "\(Int(value))"
        guard let canvas = activeView?.canvas else { return }
        let number = (canvas.selectedAnnotation?.tool ?? canvas.tool) == .number
        if number {
            canvas.applyNumberSize(value)
            let presets = AnnotationCanvas.numberSizePresets
            sizePresetPicker?.selectedSegment = presets.indices.first { abs(presets[$0] - value) < 0.5 } ?? -1
        } else {
            canvas.applyTextFontSize(value)
            let presets = AnnotationCanvas.textFontSizePresets
            sizePresetPicker?.selectedSegment = presets.indices.first { abs(presets[$0] - value) < 0.5 } ?? -1
        }
    }
    @objc private func sizePresetChanged(_ sender: NSSegmentedControl) {
        guard let canvas = activeView?.canvas else { return }
        let number = (canvas.selectedAnnotation?.tool ?? canvas.tool) == .number
        let presets = number ? AnnotationCanvas.numberSizePresets : AnnotationCanvas.textFontSizePresets
        guard presets.indices.contains(sender.selectedSegment) else { return }
        let value = presets[sender.selectedSegment]
        fontSizeSlider?.doubleValue = value
        fontSizeValue?.stringValue = "\(Int(value.rounded()))"
        if number { canvas.applyNumberSize(value) } else { canvas.applyTextFontSize(value) }
    }
    @objc private func arrowStyleChanged(_ sender: NSSegmentedControl) {
        guard let style = ArrowStyle(rawValue: sender.selectedSegment) else { return }
        activeView?.canvas.applyArrowStyle(style)
    }
    @objc private func redactTapped() {
        useCanvas()
        actions?.redactTapped()
        refreshControls()
    }
    @objc private func mosaicChanged(_ sender: NSSlider) { activeView?.canvas.applyMosaicStrength(CGFloat(sender.doubleValue)) }
    @objc private func mosaicStyleChanged(_ sender: NSSegmentedControl) {
        if let style = MosaicStyle(rawValue: sender.selectedSegment) { activeView?.canvas.applyMosaicStyle(style) }
    }
    @objc private func undo() { activeView?.canvas.undo() }
    @objc private func redo() { activeView?.canvas.redo() }
    @objc private func deleteAnnotation() { activeView?.canvas.deleteSelected() }
    @objc private func clear() { activeView?.canvas.clearAll() }
    @objc private func cancel() { confirmCancelIfEdited() }

    private func confirmCancelIfEdited() {
        guard let canvas = activeView?.canvas, !canvas.annotations.isEmpty else {
            close()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("放弃当前标注吗？")
        alert.informativeText = L("当前截屏包含未保存的标注，关闭后将不会保留。")
        alert.addButton(withTitle: L("继续编辑"))
        let discard = alert.addButton(withTitle: L("放弃"))
        discard.hasDestructiveAction = true
        if runModalAlert(alert, for: activeView?.window) == .alertSecondButtonReturn {
            close()
        }
    }
    @objc private func copyTapped() { actions?.copyTapped() }
    @objc private func save() { actions?.saveTapped() }
    @objc private func zoomIn() { activeView?.canvas.zoomIn() }
    @objc private func zoomOut() { activeView?.canvas.zoomOut() }
    @objc private func fit() { activeView?.canvas.resetZoom() }
    @objc private func pin() { actions?.pinTapped() }
    @objc private func eyedropper() { useCanvas(); actions?.eyedropperTapped(); refreshControls() }
    @objc private func measure() { useCanvas(); actions?.measureTapped(); refreshControls() }
    @objc private func magnifier() { useCanvas(); activeView?.canvas.tool = .magnifier; refreshControls() }
    @objc private func quickAction(_ sender: NSButton) {
        useCanvas()
        // Clear the secondary-selection presentation before switching actions so
        // a completed or cancelled recognition drag cannot leave the canvas routed
        // around the normal screenshot-selection handles.
        activeView?.setRecognitionSelectionActive(false)
        switch sender.tag {
        case 0:
            if !showRecognitionMenu(for: .ocr, from: sender) { useCurrentSelection(.ocr) }
        case 1: actions?.barcodeTapped()
        case 2:
            if !showRecognitionMenu(for: .translate, from: sender) { useCurrentSelection(.translate) }
        case 3: actions?.askAITapped()
        case 4: actions?.uploadTapped()
        default: break
        }
        refreshControls()
    }

    private func showRecognitionMenu(for action: AnnotationCanvas.RecognitionAction, from button: NSButton) -> Bool {
        guard let event = NSApp.currentEvent, event.window === button.window else { return false }
        let menu = NSMenu()
        let current = NSMenuItem(title: L("识别当前区域"), action: #selector(recognitionMenuItem(_:)), keyEquivalent: "")
        current.target = self
        current.tag = action.rawValue * 2
        let reselect = NSMenuItem(title: L("重新框选识别"), action: #selector(recognitionMenuItem(_:)), keyEquivalent: "")
        reselect.target = self
        reselect.tag = action.rawValue * 2 + 1
        menu.addItem(current)
        menu.addItem(reselect)
        NSMenu.popUpContextMenu(menu, with: event, for: button)
        return true
    }

    @objc private func recognitionMenuItem(_ sender: NSMenuItem) {
        guard let action = AnnotationCanvas.RecognitionAction(rawValue: sender.tag / 2) else { return }
        if sender.tag.isMultiple(of: 2) {
            useCurrentSelection(action)
        } else {
            beginRecognition(action)
        }
        refreshControls()
    }

    private func useCurrentSelection(_ action: AnnotationCanvas.RecognitionAction) {
        activeView?.setRecognitionSelectionActive(false)
        actions?.recognizeCurrentSelection(action)
    }

    private func beginRecognition(_ action: AnnotationCanvas.RecognitionAction) {
        switch action {
        case .ocr: actions?.ocrTapped()
        case .barcode: actions?.barcodeTapped()
        case .translate: actions?.translateTapped()
        }
        activeView?.setRecognitionSelectionActive(activeView?.canvas.recognitionAction != nil)
    }

    private func restoreWindows() {
        guard isActive else { return }
        windows.forEach { $0.orderFrontRegardless() }
        activeView?.window?.makeKey()
        refreshControls()
    }

    func close() {
        colorPicker?.closePalette()
        sessionID = UUID()
        preparing = false
        suspensionCount = 0
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let toolbar, let properties { toolbar.removeChildWindow(properties) }
        panels.forEach { $0.close() }
        toolbar = nil
        quickRail = nil
        properties = nil
        let closingWindows = windows
        windows.removeAll()
        closingWindows.forEach { $0.close() }
        activeView = nil
        actions = nil
        toolPicker = nil
        adjustButton = nil
        undoButton = nil
        redoButton = nil
        deleteButton = nil
        clearButton = nil
        copyButton = nil
        saveButton = nil
        magnifierButton = nil
        eyedropperButton = nil
        measureButton = nil
        zoomLabel = nil
        colorPicker = nil
        widthSlider = nil
        fontSizeSlider = nil
        fontSizeValue = nil
        fontSizeLabel = nil
        widthLabel = nil
        mosaicSlider = nil
        mosaicPicker = nil
        colorProperties = nil
        mosaicProperties = nil
        shapeFillPicker = nil
        shapeProperties = nil
        quickButtons.removeAll()
        let previous = previousApp
        previousApp = nil
        if let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier { previous.activate() }
    }
}
