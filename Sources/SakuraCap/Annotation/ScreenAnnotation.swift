// [INPUT]: 依赖 AnnotationCanvas、共享选色浮层与 LucideIcon。
// [OUTPUT]: 提供桌面标注控制器与透明覆盖层。
// [POS]: 标注模块的桌面绘制入口，协调画布和浮动工具栏。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

/// Transparent, capture-visible canvases for annotating the live desktop.
@MainActor
final class ScreenAnnotationController: NSObject {
    static let shared = ScreenAnnotationController()

    private var overlays: [NSWindow] = []
    private var canvases: [AnnotationCanvas] = []
    private var toolbar: NSPanel?
    private var hudContent: NSStackView?
    private var propertyState = ""
    private var toolPicker: NSSegmentedControl?
    private var colorPicker: ColorPickerButton?
    private var undoButton: NSButton?
    private var redoButton: NSButton?
    private var clearButton: NSButton?
    private var deleteButton: NSButton?
    private var measureButton: NSButton?
    private var widthLabel: NSTextField?
    private var widthSlider: NSSlider?
    private var widthValue: NSTextField?
    private var fontSizeLabel: NSTextField?
    private var fontSizeSlider: NSSlider?
    private var fontSizeValue: NSTextField?
    private var shapeFillSegment: NSSegmentedControl?
    private var mosaicControls: NSStackView?
    private var widthControls: NSStackView?
    private var mosaicSegment: NSSegmentedControl?
    private var mosaicSlider: NSSlider?
    private var mosaicValue: NSTextField?
    private var passButton: NSButton?
    private weak var lastEditedCanvas: AnnotationCanvas?
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var passingThrough = false
    private let tools: [AnnotationTool] = AnnotationTool.toolbarCases.filter { $0.availableLive }

    var isActive: Bool { toolbar != nil }

    func toggle() {
        if isActive { close() } else { open() }
    }

    private func open() {
        guard !NSScreen.screens.isEmpty else { return }
        passingThrough = false
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let canvas = AnnotationCanvas(frame: NSRect(origin: .zero, size: screen.frame.size))
            canvas.tool = .pen
            canvas.color = .systemRed
            canvas.measurementScale = screen.backingScaleFactor
            canvas.onChange = { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.lastEditedCanvas = canvas
                self.refreshControls()
            }
            canvas.onMeasurementCompleted = { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.canvases.filter { $0 !== canvas && $0.isMeasuring }.forEach { $0.endMeasure() }
                self.refreshControls()
            }
            let overlay = ScreenAnnotationWindow(contentRect: screen.frame, styleMask: .borderless,
                                                 backing: .buffered, defer: false)
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hasShadow = false
            overlay.level = WindowPresentation.Levels.recordingOverlay
            overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            overlay.sharingType = .readOnly
            overlay.contentView = canvas
            overlay.ignoresMouseEvents = false
            canvas.captureSource = { [weak overlay, weak screen] rect in
                guard let overlay, let screen, let primary = NSScreen.screens.first else { return nil }
                // Window-list capture excludes this overlay and every window above it.
                let screenRect = CGRect(x: screen.frame.minX + rect.minX,
                                        y: primary.frame.maxY - screen.frame.maxY + rect.minY,
                                        width: rect.width, height: rect.height)
                return CGWindowListCreateImage(screenRect, .optionOnScreenBelowWindow,
                                               CGWindowID(overlay.windowNumber),
                                               [.boundsIgnoreFraming, .bestResolution])
            }
            if Motion.reduceMotion {
                overlay.orderFrontRegardless()
            } else {
                Motion.fadeInWindow(overlay, finalOrigin: overlay.frame.origin, duration: 0.10)
            }
            canvases.append(canvas)
            overlays.append(overlay)
        }
        makeToolbar()
        // Refresh the hit-test region after the transparent windows enter the window server.
        // Without this, the first launch may treat them as click-through until the toggle changes.
        overlays.forEach {
            $0.ignoresMouseEvents = true
            $0.ignoresMouseEvents = false
        }
        (overlays.first { $0.frame.contains(NSEvent.mouseLocation) } ?? overlays.first)?.makeKey()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard isActive else { return event }
        if event.keyCode == 53 {
            if colorPicker?.popover?.isShown == true { colorPicker?.closePalette() }
            else { close() }
            return nil
        }
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "z",
           !(event.window?.firstResponder is NSTextView) {
            if event.modifierFlags.contains(.shift) { editingCanvas()?.redo() }
            else { editingCanvas()?.undo() }
            return nil
        }
        return event
    }

    private func makeToolbar() {
        let picker = NSSegmentedControl()
        picker.segmentCount = tools.count
        picker.trackingMode = .selectOne
        for (index, tool) in tools.enumerated() {
            picker.setImage(tool.icon.image(accessibilityDescription: tool.label), forSegment: index)
            picker.setWidth(30, forSegment: index)
            picker.setToolTip(tool.label, forSegment: index)
        }
        picker.selectedSegment = 1
        picker.segmentStyle = .rounded
        picker.selectedSegmentBezelColor = .controlAccentColor
        picker.target = self
        picker.action = #selector(toolChanged)
        picker.toolTip = L("选择工具后在屏幕上绘制；Esc 退出")
        toolPicker = picker

        let shapeFill = NSSegmentedControl()
        shapeFill.segmentCount = 2
        shapeFill.trackingMode = .selectOne
        shapeFill.segmentStyle = .rounded
        shapeFill.setWidth(30, forSegment: 0)
        shapeFill.setWidth(30, forSegment: 1)
        shapeFill.target = self
        shapeFill.action = #selector(shapeFillChanged(_:))
        shapeFillSegment = shapeFill
        updateShapeFillControl(for: .rectangle)

        let color = ColorPickerButton()
        color.onSelect = { [weak self] chosen in
            guard let self else { return }
            self.canvases.forEach { $0.applyColor(chosen) }
        }
        color.onEditingChange = { [weak self] active in
            self?.canvases.forEach { $0.setColorEditing(active) }
        }
        colorPicker = color
        let undo = iconButton(.undo2, L("撤销"), #selector(undoTapped))
        undoButton = undo
        let redo = iconButton(.redo2, L("下一步"), #selector(redoTapped))
        redoButton = redo
        let delete = iconButton(.trash2, L("删除选中标注"), #selector(deleteTapped))
        deleteButton = delete
        let measure = iconButton(.ruler, L("测量：移动测元素宽高，点击两点测间距"), #selector(measureTapped))
        measureButton = measure
        let clear = NSButton(title: L("清空"), target: self, action: #selector(clearTapped))
        clear.bezelStyle = .rounded
        clear.toolTip = L("清空标注")
        clearButton = clear
        let pass = iconButton(.mousePointer2, L("穿透：关"), #selector(passTapped))
        passButton = pass
        // 和其它工具按钮同一种图标按钮样式：不额外做分隔线/红色圆形悬停，
        // 只靠末尾位置和 tooltip 表达「结束」。
        let exit = iconButton(.x, L("结束标注"), #selector(exitTapped))
        let grip = NSImageView(image: LucideIcon.gripVertical.image(accessibilityDescription: L("拖动移动")))
        grip.contentTintColor = .secondaryLabelColor
        grip.toolTip = L("拖动移动")
        grip.widthAnchor.constraint(equalToConstant: 17).isActive = true
        let top = NSStackView(views: [grip, picker, color, undo, redo, delete, measure, clear, pass])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 6
        top.setCustomSpacing(10, after: pass)

        let width = NSSlider(value: 4, minValue: 1, maxValue: 20, target: self, action: #selector(widthChanged(_:)))
        width.widthAnchor.constraint(equalToConstant: 110).isActive = true
        widthSlider = width
        let widthNumber = NSTextField(labelWithString: "4")
        widthNumber.widthAnchor.constraint(equalToConstant: 22).isActive = true
        widthValue = widthNumber
        let widthTitle = NSTextField(labelWithString: L("粗细"))
        widthLabel = widthTitle
        let widthRow = NSStackView(views: [widthTitle, width, widthNumber])
        widthRow.spacing = 6
        widthControls = widthRow

        let fontTitle = NSTextField(labelWithString: L("字号"))
        // 与独立编辑器参数条同款：滑块 + 数值，吸附到工具栏字号档位
        let fontSlider = NSSlider(value: 24, minValue: 12, maxValue: 112,
                                  target: self, action: #selector(fontSizeChanged(_:)))
        fontSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        let fontNumber = NSTextField(labelWithString: "24")
        fontNumber.widthAnchor.constraint(equalToConstant: 34).isActive = true
        let fontRow = NSStackView(views: [fontTitle, fontSlider, fontNumber])
        fontRow.spacing = 6
        fontSizeLabel = fontTitle
        fontSizeSlider = fontSlider
        fontSizeValue = fontNumber

        let styles = NSSegmentedControl()
        styles.segmentCount = MosaicStyle.allCases.count
        styles.trackingMode = .selectOne
        for (index, style) in MosaicStyle.allCases.enumerated() {
            styles.setLabel(style.label, forSegment: index)
            styles.setWidth(54, forSegment: index)
        }
        styles.selectedSegment = 0
        styles.target = self
        styles.action = #selector(mosaicChanged(_:))
        mosaicSegment = styles
        let strength = NSSlider(value: 4, minValue: 1, maxValue: 10, target: self, action: #selector(mosaicStrengthChanged(_:)))
        strength.widthAnchor.constraint(equalToConstant: 90).isActive = true
        mosaicSlider = strength
        let strengthNumber = NSTextField(labelWithString: "4")
        strengthNumber.widthAnchor.constraint(equalToConstant: 22).isActive = true
        mosaicValue = strengthNumber
        let mosaicRow = NSStackView(views: [NSTextField(labelWithString: L("马赛克")), styles,
                                            NSTextField(labelWithString: L("程度")), strength, strengthNumber])
        mosaicRow.spacing = 6
        mosaicControls = mosaicRow
        let properties = NSStackView(views: [shapeFill, widthRow, fontRow, mosaicRow])
        // 参数条与工具同排：HUD 保持单行高度，切换工具时只变宽，不再撑高。
        properties.orientation = .horizontal
        properties.alignment = .centerY
        properties.spacing = 10
        mosaicRow.isHidden = true
        fontRow.isHidden = true
        top.addArrangedSubview(properties)
        top.setCustomSpacing(10, after: properties)
        top.addArrangedSubview(exit)
        top.edgeInsets = NSEdgeInsets(top: 10, left: 13, bottom: 10, right: 13)
        hudContent = top
        let size = top.fittingSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = WindowPresentation.Levels.captureOverlay
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .readOnly
        panel.isMovableByWindowBackground = true
        let background: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: size))
            glass.style = .regular
            glass.cornerRadius = 22
            glass.contentView = top
            background = glass
        } else {
            let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 22
            blur.layer?.masksToBounds = true
            blur.addSubview(top)
            background = blur
        }
        top.frame = NSRect(origin: .zero, size: size)
        top.autoresizingMask = [.width, .height]
        panel.contentView = background
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        let origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2,
                             y: screen.visibleFrame.minY + 32)
        panel.setFrameOrigin(origin)
        Motion.fadeInWindow(panel,
                            finalOrigin: origin,
                            slideY: Motion.reduceMotion ? 0 : -8,
                            duration: Motion.fast)
        toolbar = panel
        refreshControls()
    }

    /// 参数条按工具显隐会改变宽度：重新贴合内容并保持底部位置与水平中心。
    private func updateToolbarSize() {
        guard let panel = toolbar, let content = hudContent else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        guard size.width > 0, size.height > 0,
              size != panel.contentView?.bounds.size else { return }
        let frame = panel.frame
        var origin = CGPoint(x: frame.midX - size.width / 2, y: frame.minY)
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(visible.minX + 8, origin.x), visible.maxX - size.width - 8)
            origin.y = min(max(visible.minY + 8, origin.y), visible.maxY - size.height - 8)
        }
        content.frame = NSRect(origin: .zero, size: size)
        Motion.setFrame(panel, to: NSRect(origin: origin, size: size), display: true, animate: true, duration: Motion.fast)
    }

    private func iconButton(_ icon: LucideIcon, _ label: String, _ action: Selector) -> NSButton {
        let button = HoverIconButton(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        button.cornerRadius = 6
        button.inactiveTintColor = .labelColor
        button.image = icon.image(accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    private func updateShapeFillControl(for tool: AnnotationTool) {
        let icons: [LucideIcon] = tool == .ellipse ? [.circle, .circleFilled] : [.rectangleHorizontal, .rectangleHorizontalFilled]
        let labels = tool == .ellipse ? [L("空心椭圆"), L("实心椭圆")] : [L("空心矩形"), L("实心矩形")]
        for index in 0..<2 {
            shapeFillSegment?.setImage(icons[index].image(accessibilityDescription: labels[index]),
                                       forSegment: index)
            shapeFillSegment?.setToolTip(labels[index], forSegment: index)
        }
    }

    @objc private func toolChanged() {
        guard let picker = toolPicker, tools.indices.contains(picker.selectedSegment) else { return }
        canvases.forEach {
            $0.endMeasure()
            $0.tool = tools[picker.selectedSegment]
        }
        refreshControls()
    }

    @objc private func shapeFillChanged(_ sender: NSSegmentedControl) {
        let filled = sender.selectedSegment == 1
        canvases.forEach { $0.applyShapeFilled(filled) }
        refreshControls()
    }

    @objc private func undoTapped() {
        editingCanvas()?.undo()
    }

    @objc private func redoTapped() {
        editingCanvas()?.redo()
    }

    @objc private func deleteTapped() { editingCanvas()?.deleteSelected() }

    @objc private func measureTapped() {
        if canvases.contains(where: { $0.isMeasuring }) {
            canvases.forEach { $0.endMeasure() }
        } else {
            canvases.forEach { $0.beginMeasure() }
        }
        refreshControls()
    }

    @objc private func widthChanged(_ sender: NSSlider) {
        let value = CGFloat(sender.doubleValue)
        widthValue?.stringValue = "\(Int(value.rounded()))"
        canvases.forEach { $0.applyLineWidth(value) }
    }

    @objc private func fontSizeChanged(_ sender: NSSlider) {
        // 连续字号，不吸附档位（同独立编辑器参数条）
        let value = CGFloat(sender.doubleValue.rounded())
        fontSizeValue?.stringValue = "\(Int(value))"
        canvases.forEach { $0.applyTextFontSize(value) }
    }

    @objc private func mosaicChanged(_ sender: NSSegmentedControl) {
        guard let style = MosaicStyle(rawValue: sender.selectedSegment) else { return }
        canvases.forEach { $0.applyMosaicStyle(style) }
    }

    @objc private func mosaicStrengthChanged(_ sender: NSSlider) {
        let value = CGFloat(sender.doubleValue)
        mosaicValue?.stringValue = "\(Int(value.rounded()))"
        canvases.forEach { $0.applyMosaicStrength(value) }
    }

    @objc private func clearTapped() {
        canvases.forEach {
            $0.endMeasure()
            if !$0.annotations.isEmpty { $0.clearAll() }
        }
        refreshControls()
    }

    @objc private func passTapped() {
        passingThrough.toggle()
        overlays.forEach { $0.ignoresMouseEvents = passingThrough }
        let title = passingThrough ? L("穿透：开") : L("穿透：关")
        passButton?.image = (passingThrough ? LucideIcon.mousePointerClick : .mousePointer2)
            .image(accessibilityDescription: title)
        passButton?.toolTip = title
        passButton?.setAccessibilityLabel(title)
        if passingThrough {
            Toast.show(title: L("穿透模式已开启"), detail: L("点击工具栏可切换回绘制"),
                       level: NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2))
        }
        refreshControls()
    }

    @objc private func exitTapped() { close() }

    private func canvasUnderPointer() -> AnnotationCanvas? {
        let point = NSEvent.mouseLocation
        guard let index = overlays.firstIndex(where: { $0.frame.contains(point) }) else { return canvases.first }
        return canvases[index]
    }

    private func editingCanvas() -> AnnotationCanvas? {
        lastEditedCanvas ?? canvasUnderPointer()
    }

    private func refreshControls() {
        toolPicker?.isEnabled = !passingThrough
        if let canvas = editingCanvas() {
            colorPicker?.selectedColor = canvas.selectedAnnotation?.color ?? canvas.color
        }
        colorPicker?.isEnabled = !passingThrough
        let mosaic = tools.indices.contains(toolPicker?.selectedSegment ?? -1)
            && tools[toolPicker!.selectedSegment] == .mosaic
        let text = tools.indices.contains(toolPicker?.selectedSegment ?? -1)
            && tools[toolPicker!.selectedSegment] == .text
        mosaicControls?.isHidden = !mosaic
        let propertyTool = editingCanvas()?.selectedAnnotation?.tool
            ?? (tools.indices.contains(toolPicker?.selectedSegment ?? -1) ? tools[toolPicker!.selectedSegment] : .select)
        let shape = propertyTool == .rectangle || propertyTool == .ellipse
        shapeFillSegment?.isHidden = !shape
        if shape {
            updateShapeFillControl(for: propertyTool)
            shapeFillSegment?.selectedSegment = (editingCanvas()?.selectedAnnotation?.isFilled
                                                  ?? editingCanvas()?.shapeFilled ?? false) ? 1 : 0
        }
        let filledShape = shape && (editingCanvas()?.selectedAnnotation?.isFilled
                                    ?? editingCanvas()?.shapeFilled ?? false)
        widthControls?.isHidden = mosaic || text || filledShape
        fontSizeLabel?.superview?.isHidden = !text
        mosaicSegment?.isEnabled = !passingThrough
        mosaicSlider?.isEnabled = !passingThrough
        widthSlider?.isEnabled = !passingThrough
        fontSizeSlider?.isEnabled = !passingThrough
        if let fontSize = editingCanvas()?.currentTextFontSize {
            fontSizeSlider?.doubleValue = fontSize.rounded()
            fontSizeValue?.stringValue = "\(Int(fontSize.rounded()))"
        }
        deleteButton?.isEnabled = !passingThrough && (editingCanvas()?.selectedAnnotation != nil)
        measureButton?.isEnabled = !passingThrough
        // A completed measurement remains visible for reference, but the
        // measure command is no longer active after the second click.
        let measuring = canvases.contains(where: { $0.isMeasuring })
        measureButton?.state = measuring ? .on : .off
        if let measureButton { SettingsAppearance.setToolActive(measureButton, measuring, inactiveColor: .labelColor) }
        if let passButton { SettingsAppearance.setToolActive(passButton, passingThrough, inactiveColor: .labelColor) }
        if let canvas = editingCanvas(), let index = tools.firstIndex(of: canvas.tool) {
            toolPicker?.selectedSegment = index
        }
        undoButton?.isEnabled = !passingThrough && (editingCanvas()?.canUndo ?? false)
        redoButton?.isEnabled = !passingThrough && (editingCanvas()?.canRedo ?? false)
        clearButton?.isEnabled = !passingThrough && canvases.contains { !$0.annotations.isEmpty || $0.hasMeasurement }
        // 只有参数条显隐变化会改变工具栏宽度，避免绘制过程中反复重排。
        let state = "\(shape)-\(mosaic)-\(text)"
        if state != propertyState {
            propertyState = state
            updateToolbarSize()
        }
    }

    func close() {
        colorPicker?.closePalette()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let toolbar {
            Motion.fadeOutWindow(toolbar, slideY: Motion.reduceMotion ? 0 : -6, duration: 0.10)
        }
        toolbar = nil
        hudContent = nil
        propertyState = ""
        overlays.forEach { Motion.fadeOutWindow($0, duration: 0.10) }
        overlays.removeAll()
        canvases.removeAll()
        toolPicker = nil
        colorPicker = nil
        undoButton = nil
        redoButton = nil
        clearButton = nil
        deleteButton = nil
        measureButton = nil
        widthLabel = nil
        widthSlider = nil
        widthValue = nil
        fontSizeLabel = nil
        fontSizeSlider = nil
        fontSizeValue = nil
        mosaicControls = nil
        widthControls = nil
        mosaicSegment = nil
        mosaicSlider = nil
        mosaicValue = nil
        passButton = nil
        shapeFillSegment = nil
        lastEditedCanvas = nil
    }
}

private final class ScreenAnnotationWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
