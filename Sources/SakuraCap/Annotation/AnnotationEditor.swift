// [INPUT]: 依赖 AnnotationCanvas、共享选色器与截图命令。
// [OUTPUT]: 提供图片来源、编辑器控制器与独立标注窗口。
// [POS]: 独立图片标注入口，承载单个与全屏文字水印编辑。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

enum AnnotationImageSource {
    case newCapture
    case existingFile
}

/// 截屏后的标注编辑器：底图为刚截的图，可标注/裁剪/马赛克，然后「保存」或「拷贝」到剪贴板。
@MainActor
final class AnnotationEditorController: NSObject {
    static let shared = AnnotationEditorController()
    private var editors: [AnnotationEditorWindow] = []

    @discardableResult
    func open(image: CGImage, suggestedName: String, source: AnnotationImageSource,
              onReady: ((AnnotationEditorWindow) -> Void)? = nil) -> AnnotationEditorWindow {
        NSApp.activate(ignoringOtherApps: true)
        let editor = AnnotationEditorWindow(image: image, suggestedName: suggestedName, source: source) { [weak self] window in
            self?.editors.removeAll { $0 === window }
        }
        editors.append(editor)
        WindowPresentation.clampToVisibleScreen(editor)
        Motion.fadeInWindow(editor, finalOrigin: editor.frame.origin, duration: Motion.fast, makeKey: true)
        onReady?(editor)
        return editor
    }
}

final class AnnotationEditorWindow: NSWindow, NSTextFieldDelegate, NSWindowDelegate {
    private let canvas = AnnotationCanvas(frame: .zero)
    private let image: CGImage
    private let suggestedName: String
    private let source: AnnotationImageSource
    private let onClose: ((AnnotationEditorWindow) -> Void)?
    private var bypassCloseConfirmation = false

    private let toolSegment = NSSegmentedControl()
    private let shapeFillSegment = NSSegmentedControl()
    private let mosaicSegment = NSSegmentedControl()
    private let mosaicLabel = NSTextField(labelWithString: L("马赛克"))
    private let mosaicStrengthLabel = NSTextField(labelWithString: L("程度"))
    private let mosaicStrengthSlider = NSSlider()
    private let mosaicStrengthValue = NSTextField(labelWithString: "4")
    private let colorPicker = ColorPickerButton()
    private let undoButton = NSButton()
    private let redoButton = NSButton()
    private let widthLabel = NSTextField(labelWithString: L("粗细"))
    private let widthSlider = NSSlider()
    private let widthValue = NSTextField(labelWithString: "4")
    private let fontSizeLabel = NSTextField(labelWithString: L("字号"))
    private let fontSizeSlider = NSSlider()
    private let fontSizeValue = NSTextField(labelWithString: "24")
    private let sizePresetSegment = NSSegmentedControl()
    private let arrowStyleLabel = NSTextField(labelWithString: L("样式"))
    private let arrowStyleSegment = NSSegmentedControl()
    // 水印参数条分为内容与样式两行，适配短窗口及本地化文案。
    private let watermarkControls = NSStackView()
    private let watermarkTextField = NSTextField()
    private let watermarkMode = NSSegmentedControl()
    private let rotationLabel = NSTextField(labelWithString: L("旋转"))
    private let rotationSlider = NSSlider()
    private let rotationValue = NSTextField(labelWithString: "0°")
    private let sizeLabel = NSTextField(labelWithString: L("大小"))
    private let sizeSlider = NSSlider()
    private let sizeValue = NSTextField(labelWithString: "32")
    private let removeWatermarkButton = NSButton(title: L("移除水印"), target: nil, action: nil)
    private let optionsBar = NSVisualEffectView()
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private let clearButton = NSButton()
    private let deleteButton = NSButton()
    private let discardImageButton = NSButton()
    private let ocrButton = HoverIconButton()
    private let barcodeButton = HoverIconButton()
    private let translateButton = HoverIconButton()
    private let askAIButton = HoverIconButton()
    private let uploadButton = HoverIconButton()
    private let redactButton = NSButton(title: L("脱敏"), target: nil, action: nil)
    private let eyedropperButton = HoverIconButton()
    private let measureButton = HoverIconButton()
    private let watermarkButton = HoverIconButton()
    private var optionsRowHeightConstraint: NSLayoutConstraint?

    private lazy var actions = AnnotationEditorActions(canvas: canvas, suggestedName: suggestedName,
        renderImage: { [weak self] in
            self?.canvas.finishTextEditing()
            return self?.canvas.renderedImage()
        }, onClose: { [weak self] in
            self?.bypassCloseConfirmation = true
            self?.close()
        })

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, colorPicker.popover?.isShown == true {
            colorPicker.closePalette()
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if modifiers.contains(.shift) { canvas.redo() } else { canvas.undo() }
            refresh()
            return
        }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "y" {
            canvas.redo()
            refresh()
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            canvas.deleteSelected()
            refresh()
            return
        }
        if event.keyCode == 53,
           canvas.recognitionAction != nil || canvas.isPickingColor || canvas.isMeasuring || canvas.hasMeasurement {
            canvas.cancelOperation(nil)
            refresh()
            return
        }
        super.keyDown(with: event)
    }

    private let allTools = AnnotationTool.toolbarCases.filter { $0 != .magnifier }
    private let magnifierButton = HoverIconButton()

    init(image: CGImage, suggestedName: String, source: AnnotationImageSource,
         onClose: @escaping (AnnotationEditorWindow) -> Void) {
        self.image = image
        self.suggestedName = suggestedName
        self.source = source
        self.onClose = onClose

        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 画布四周的固定占用：右侧快捷栏 56 + 底部参数条 44 + 工具栏 52。
        // 预算少算任何一块，fitScale 都会把图片再缩小一档，两侧就会露出空条。
        let railWidth: CGFloat = 56
        let bottomChrome: CGFloat = 52 + 44
        let maxW = visible.width * 0.9
        let maxH = visible.height * 0.82
        let scale = min(1, min((maxW - railWidth) / CGFloat(image.width),
                               (maxH - bottomChrome) / CGFloat(image.height)))
        // 和全屏截图一样给一个宽裕的窗口，长图也不会把工具栏挤重叠
        let width = min(max(CGFloat(image.width) * scale + railWidth, 900), visible.width * 0.92)
        let contentSize = NSSize(width: width,
                                 height: max(420, min(maxH, CGFloat(image.height) * scale + bottomChrome)))

        super.init(contentRect: NSRect(origin: .zero, size: contentSize),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        WindowPresentation.configure(self)
        WindowPresentation.setPinned(source == .newCapture, for: self)
        delegate = self
        title = L("标注图片")
        isReleasedWhenClosed = false
        sharingType = .readOnly
        canvas.baseImage = image
        if source == .newCapture {
            canvas.pointScale = max(1, screen?.backingScaleFactor ?? 1)
        }
        canvas.onChange = { [weak self] in self?.refresh() }
        canvas.onRecognitionSelection = { [weak self] action, rect in
            self?.actions.recognize(action, in: rect)
        }
        canvas.onColorPicked = { [weak self] color in
            guard let self else { return }
            self.colorPicker.selectedColor = color
            self.actions.pickColor(color)
            self.refresh()
        }

        actions.onChange = { [weak self] in self?.refresh() }
        actions.askAIButton = askAIButton
        let container = NSView(frame: NSRect(origin: .zero, size: contentSize))
        let bar = buildToolbar()
        let optionsRow = buildOptionsRow()
        let actions = buildQuickActions()
        canvas.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        optionsRow.translatesAutoresizingMaskIntoConstraints = false
        actions.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(canvas)
        container.addSubview(actions)
        container.addSubview(optionsRow)
        container.addSubview(bar)
        let optionsHeight = optionsRow.heightAnchor.constraint(equalToConstant: 44)
        optionsRowHeightConstraint = optionsHeight
        NSLayoutConstraint.activate([
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 52),
            optionsRow.bottomAnchor.constraint(equalTo: bar.topAnchor),
            optionsRow.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            optionsRow.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            optionsHeight,
            canvas.topAnchor.constraint(equalTo: container.topAnchor),
            canvas.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: actions.leadingAnchor),
            canvas.bottomAnchor.constraint(equalTo: optionsRow.topAnchor),
            actions.topAnchor.constraint(equalTo: container.topAnchor),
            actions.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: optionsRow.topAnchor),
            actions.widthAnchor.constraint(equalToConstant: 56),
        ])
        contentView = container
        // 保证宽度至少能放下工具栏，避免按钮重叠
        bar.layoutSubtreeIfNeeded()
        optionsRow.layoutSubtreeIfNeeded()
        let neededWidth = max(bar.fittingSize.width, optionsRow.fittingSize.width)
        let minW = min(neededWidth, visible.width * 0.96)
        minSize = NSSize(width: minW, height: 360)
        if minW > frame.width {
            setContentSize(NSSize(width: minW, height: frame.height))
        }
        center()
        refresh()
    }

    private func buildToolbar() -> NSView {
        let bar = NSVisualEffectView()
        bar.material = .windowBackground
        bar.blendingMode = .withinWindow
        SettingsAppearance.applySurface(to: bar, fill: SettingsAppearance.sidebar,
                                        border: SettingsAppearance.separator)

        toolSegment.segmentCount = allTools.count
        toolSegment.trackingMode = .selectOne
        toolSegment.segmentStyle = .rounded
        toolSegment.selectedSegmentBezelColor = .controlAccentColor
        for (index, tool) in allTools.enumerated() {
            let image = tool.icon.image(accessibilityDescription: tool.label)
            toolSegment.setImage(image, forSegment: index)
            toolSegment.setWidth(30, forSegment: index)
            toolSegment.setToolTip(tool.label, forSegment: index)
        }
        toolSegment.selectedSegment = 0
        toolSegment.target = self
        toolSegment.action = #selector(toolChanged)

        colorPicker.onSelect = { [weak self] color in self?.canvas.applyColor(color) }
        colorPicker.onEditingChange = { [weak self] active in self?.canvas.setColorEditing(active) }

        configure(undoButton, icon: .undo2, action: #selector(undoTapped), label: L("撤销"))
        configure(redoButton, icon: .redo2, action: #selector(redoTapped), label: L("重做"))
        configure(deleteButton, icon: .trash2, action: #selector(deleteTapped), label: L("删除选中标注"))

        let copyButton = NSButton()
        configure(copyButton, icon: .copy, action: #selector(copyTapped), label: L("拷贝"))
        configure(clearButton, icon: .eraser, action: #selector(clearTapped), label: L("清空"))

        let zoomOutButton = NSButton()
        configure(zoomOutButton, icon: .zoomOut, action: #selector(zoomOutTapped), label: L("缩小"))
        let zoomInButton = NSButton()
        configure(zoomInButton, icon: .zoomIn, action: #selector(zoomInTapped), label: L("放大"))
        let fitButton = NSButton()
        configure(fitButton, icon: .maximize, action: #selector(fitTapped), label: L("适应"))
        let pinButton = NSButton()
        configure(pinButton, icon: .pin, action: #selector(pinTapped), label: L("定住"))
        configure(watermarkButton, icon: .badge, action: #selector(watermarkTapped))
        watermarkButton.toolTip = L("水印")
        watermarkButton.setAccessibilityLabel(L("水印"))
        configure(eyedropperButton, icon: .pipette, action: #selector(eyedropperTapped))
        eyedropperButton.toolTip = L("吸管：点击图片取色并复制 HEX")
        configure(measureButton, icon: .ruler, action: #selector(measureTapped))
        measureButton.toolTip = L("测量：移动测元素宽高，点击两点测间距")
        configure(magnifierButton, icon: .scanSearch, action: #selector(magnifierTapped))
        magnifierButton.toolTip = L("放大镜：拖出圆形区域，将其中的图片放大 2 倍")
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        zoomLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        let saveButton = NSButton()
        configure(saveButton, icon: .download, action: #selector(saveTapped), label: L("保存"))
        saveButton.keyEquivalent = "\r"
        // 主操作用强调色，弥补图标化后文字主按钮失去的视觉分量
        saveButton.contentTintColor = SettingsAppearance.accent
        switch source {
        case .newCapture:
            discardImageButton.toolTip = L("丢弃当前截图，不保存")
        case .existingFile:
            discardImageButton.toolTip = L("关闭标注窗口，不保存本次修改；原文件不会被删除")
        }
        configure(discardImageButton, icon: .x, action: #selector(discardImageTapped),
                  label: source == .newCapture ? L("删除截图") : L("放弃编辑"))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 分组：绘图工具 | 辅助工具 | 颜色与历史 …… 视图 | 输出
        func divider() -> NSView {
            let box = NSBox()
            box.boxType = .separator
            box.translatesAutoresizingMaskIntoConstraints = false
            box.widthAnchor.constraint(equalToConstant: 1).isActive = true
            box.heightAnchor.constraint(equalToConstant: 20).isActive = true
            return box
        }
        let stack = NSStackView(views: [toolSegment, watermarkButton,
                                        divider(), eyedropperButton, measureButton, magnifierButton,
                                        divider(), colorPicker, undoButton, redoButton,
                                        deleteButton, clearButton, spacer,
                                        zoomOutButton, zoomLabel, zoomInButton, fitButton, pinButton,
                                        divider(), copyButton, saveButton,
                                        discardImageButton])
        stack.setCustomSpacing(10, after: toolSegment)
        stack.setCustomSpacing(10, after: watermarkButton)
        stack.setCustomSpacing(10, after: magnifierButton)
        stack.setCustomSpacing(10, after: colorPicker)
        stack.setCustomSpacing(10, after: zoomLabel)
        stack.setCustomSpacing(10, after: zoomInButton)
        stack.setCustomSpacing(10, after: fitButton)
        stack.setCustomSpacing(10, after: pinButton)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    /// 工具栏上方的参数条：随选中功能切换显示对应选项（参考原地标注的滑条机制）
    private func buildOptionsRow() -> NSView {
        let row = NSVisualEffectView()
        row.material = .windowBackground
        row.blendingMode = .withinWindow
        SettingsAppearance.applySurface(to: row, fill: SettingsAppearance.sidebar,
                                        border: SettingsAppearance.separator)

        shapeFillSegment.segmentCount = 2
        shapeFillSegment.trackingMode = .selectOne
        shapeFillSegment.segmentStyle = .rounded
        shapeFillSegment.setWidth(30, forSegment: 0)
        shapeFillSegment.setWidth(30, forSegment: 1)
        shapeFillSegment.target = self
        shapeFillSegment.action = #selector(shapeFillChanged)
        updateShapeFillControl(for: .rectangle)

        mosaicSegment.segmentCount = MosaicStyle.allCases.count
        mosaicSegment.trackingMode = .selectOne
        for (index, style) in MosaicStyle.allCases.enumerated() {
            mosaicSegment.setLabel(style.label, forSegment: index)
            mosaicSegment.setWidth(54, forSegment: index)
        }
        mosaicSegment.selectedSegment = 0
        mosaicSegment.target = self
        mosaicSegment.action = #selector(mosaicChanged)

        mosaicStrengthSlider.minValue = 1
        mosaicStrengthSlider.maxValue = 10
        mosaicStrengthSlider.doubleValue = 4
        mosaicStrengthSlider.target = self
        mosaicStrengthSlider.action = #selector(mosaicStrengthChanged)
        mosaicStrengthSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        mosaicStrengthValue.widthAnchor.constraint(equalToConstant: 22).isActive = true

        widthSlider.minValue = 1
        widthSlider.maxValue = 20
        widthSlider.doubleValue = 4
        widthSlider.target = self
        widthSlider.action = #selector(widthChanged)
        widthSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        widthValue.widthAnchor.constraint(equalToConstant: 22).isActive = true
        fontSizeSlider.minValue = 12
        fontSizeSlider.maxValue = 112
        fontSizeSlider.doubleValue = 24
        fontSizeSlider.target = self
        fontSizeSlider.action = #selector(fontSizeChanged(_:))
        fontSizeSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true
        fontSizeValue.widthAnchor.constraint(equalToConstant: 34).isActive = true
        sizePresetSegment.segmentCount = 3
        sizePresetSegment.trackingMode = .selectOne
        sizePresetSegment.segmentStyle = .rounded
        let sizePresetLabels = [L("小号"), L("中号"), L("大号")]
        for (index, title) in sizePresetLabels.enumerated() {
            sizePresetSegment.setLabel(title, forSegment: index)
            sizePresetSegment.setWidth(42, forSegment: index)
        }
        sizePresetSegment.selectedSegment = -1
        sizePresetSegment.target = self
        sizePresetSegment.action = #selector(sizePresetChanged)
        sizePresetSegment.setAccessibilityLabel(L("字号预设"))

        arrowStyleSegment.segmentCount = ArrowStyle.allCases.count
        arrowStyleSegment.trackingMode = .selectOne
        arrowStyleSegment.segmentStyle = .rounded
        for (index, style) in ArrowStyle.allCases.enumerated() {
            arrowStyleSegment.setLabel(style.label, forSegment: index)
            arrowStyleSegment.setWidth(44, forSegment: index)
        }
        arrowStyleSegment.selectedSegment = 0
        arrowStyleSegment.target = self
        arrowStyleSegment.action = #selector(arrowStyleChanged)

        redactButton.image = LucideIcon.shieldCheck.image(size: 13, accessibilityDescription: L("脱敏"))
        redactButton.imagePosition = .imageLeading
        redactButton.bezelStyle = .rounded
        redactButton.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        SettingsAppearance.styleToolbarButton(redactButton)
        redactButton.target = self
        redactButton.action = #selector(redactTapped)
        redactButton.toolTip = L("一键脱敏敏感信息（邮箱、手机号、银行卡、API Key）")
        redactButton.setAccessibilityLabel(L("脱敏"))

        watermarkTextField.placeholderString = L("输入水印文字")
        watermarkTextField.target = self
        watermarkTextField.action = #selector(watermarkTextChanged)
        watermarkTextField.delegate = self
        watermarkTextField.widthAnchor.constraint(equalToConstant: 140).isActive = true
        watermarkMode.segmentCount = WatermarkMode.allCases.count
        watermarkMode.trackingMode = .selectOne
        watermarkMode.segmentStyle = .rounded
        for (index, mode) in WatermarkMode.allCases.enumerated() {
            watermarkMode.setLabel(mode.label, forSegment: index)
            watermarkMode.setWidth(0, forSegment: index)
        }
        watermarkMode.target = self
        watermarkMode.action = #selector(watermarkModeChanged)
        watermarkMode.setAccessibilityLabel(L("水印模式"))
        watermarkMode.identifier = NSUserInterfaceItemIdentifier("watermark.mode")

        rotationSlider.minValue = -180
        rotationSlider.maxValue = 180
        rotationSlider.doubleValue = 0
        rotationSlider.target = self
        rotationSlider.action = #selector(watermarkRotationChanged(_:))
        rotationSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        rotationValue.widthAnchor.constraint(equalToConstant: 44).isActive = true

        sizeSlider.minValue = 12
        sizeSlider.maxValue = 112
        sizeSlider.doubleValue = 32
        sizeSlider.target = self
        sizeSlider.action = #selector(watermarkSizeChanged(_:))
        sizeSlider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        sizeValue.widthAnchor.constraint(equalToConstant: 34).isActive = true

        removeWatermarkButton.bezelStyle = .rounded
        SettingsAppearance.styleToolbarButton(removeWatermarkButton)
        removeWatermarkButton.target = self
        removeWatermarkButton.action = #selector(removeWatermarkTapped)

        let contentControls = NSStackView(views: [watermarkMode, watermarkTextField, removeWatermarkButton])
        let styleControls = NSStackView(views: [rotationLabel, rotationSlider, rotationValue,
                                               sizeLabel, sizeSlider, sizeValue])
        for controls in [contentControls, styleControls] { controls.spacing = 6 }
        watermarkControls.orientation = .vertical
        watermarkControls.alignment = .leading
        watermarkControls.spacing = 6
        watermarkControls.addArrangedSubview(contentControls)
        watermarkControls.addArrangedSubview(styleControls)
        let stack = NSStackView(views: [watermarkControls,
                                        shapeFillSegment,
                                        mosaicLabel, mosaicSegment, mosaicStrengthLabel,
                                        mosaicStrengthSlider, mosaicStrengthValue,
                                        redactButton,
                                        fontSizeLabel, sizePresetSegment, fontSizeSlider, fontSizeValue,
                                        arrowStyleLabel, arrowStyleSegment,
                                        widthLabel, widthSlider, widthValue])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    private func buildQuickActions() -> NSView {
        let panel = NSVisualEffectView()
        panel.material = .windowBackground
        panel.blendingMode = .withinWindow
        SettingsAppearance.applySurface(to: panel, fill: SettingsAppearance.sidebar,
                                        border: SettingsAppearance.separator)

        for (button, icon, label, action) in [
            (ocrButton, LucideIcon.scanText, L("取字"), #selector(ocrTapped)),
            (barcodeButton, .scanQrCode, L("二维码"), #selector(barcodeTapped)),
            (translateButton, .languages, L("翻译"), #selector(translateTapped)),
            (askAIButton, .sparkles, L("问 AI"), #selector(askAITapped)),
            (uploadButton, .cloudUpload, L("上传图床"), #selector(uploadTapped)),
        ] {
            button.image = icon.image(size: 17, accessibilityDescription: label)
            // Keep the narrow action rail icon-only.  The tooltip and accessibility
            // label still provide the action name without letting text collide with
            // neighboring controls on compact or resized editor windows.
            button.title = ""
            button.imagePosition = .imageOnly
            button.cornerRadius = 8
            button.inactiveTintColor = SettingsAppearance.text
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.target = self
            button.action = action
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 44).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        ocrButton.toolTip = L("点击选择识别当前区域或重新框选")
        barcodeButton.toolTip = L("点击选择识别当前区域或重新框选")
        translateButton.toolTip = L("点击选择识别当前区域或重新框选")
        askAIButton.toolTip = L("把这张图片发给 AI（或先 OCR）")
        uploadButton.toolTip = L("上传整图（含标注）到图床，链接按设置格式复制到剪贴板")
        let stack = NSStackView(views: [ocrButton, barcodeButton, translateButton, askAIButton, uploadButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 12),
            stack.centerXAnchor.constraint(equalTo: panel.centerXAnchor),
        ])
        return panel
    }

    private func configure(_ button: NSButton, icon: LucideIcon, action: Selector, label: String? = nil) {
        button.image = icon.image(accessibilityDescription: label)
        button.bezelStyle = .rounded
        button.imagePosition = .imageOnly
        SettingsAppearance.styleToolbarButton(button)
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        if let label {
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
    }

    private func updateShapeFillControl(for tool: AnnotationTool) {
        let icons: [LucideIcon] = tool == .ellipse ? [.circle, .circleFilled] : [.rectangleHorizontal, .rectangleHorizontalFilled]
        let labels = tool == .ellipse ? [L("空心椭圆"), L("实心椭圆")] : [L("空心矩形"), L("实心矩形")]
        for index in 0..<2 {
            shapeFillSegment.setImage(icons[index].image(accessibilityDescription: labels[index]),
                                      forSegment: index)
            shapeFillSegment.setToolTip(labels[index], forSegment: index)
        }
    }

    private func refresh() {
        colorPicker.selectedColor = canvas.watermarkEditing ? (canvas.watermark?.color ?? canvas.color)
            : (canvas.selectedAnnotation?.color ?? canvas.color)
        ocrButton.isEnabled = !actions.isOCRBusy
        barcodeButton.isEnabled = !actions.isBarcodeBusy
        translateButton.isEnabled = !actions.isTranslationBusy
        askAIButton.isEnabled = !actions.isAskAIBusy
        uploadButton.isEnabled = !actions.isUploadBusy
        let activeRecognition = canvas.recognitionAction
        // Busy work is represented by the disabled state; only an actual
        // transient selection is shown as the selected tool.
        SettingsAppearance.setToolActive(ocrButton, activeRecognition == .ocr, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(barcodeButton, activeRecognition == .barcode, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(translateButton, activeRecognition == .translate, inactiveColor: .labelColor)
        // Keep the AI and watermark actions on the same borderless icon rail
        // as 上传图床; their default NSButton bezel otherwise leaves a faint
        // rounded outline that makes the two newer actions look different.
        SettingsAppearance.setToolActive(askAIButton, false, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(uploadButton, false, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(watermarkButton, false, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(eyedropperButton, canvas.isPickingColor, inactiveColor: .labelColor)
        SettingsAppearance.setToolActive(measureButton, canvas.isMeasuring, inactiveColor: .labelColor)
        let showWatermark = canvas.watermarkEditing
        SettingsAppearance.setToolActive(watermarkButton, showWatermark, inactiveColor: .labelColor)
        let propertyTool = canvas.selectedAnnotation?.tool ?? canvas.tool
        let showMosaic = !showWatermark && propertyTool == .mosaic
        let showText = !showWatermark && (canvas.tool == .text || canvas.selectedAnnotation?.tool == .text)
        let showNumber = !showWatermark && propertyTool == .number
        let showArrow = !showWatermark && propertyTool == .arrow
        let showShape = !showWatermark && (propertyTool == .rectangle || propertyTool == .ellipse)
        // 填充态没有描边，粗细滑块在这种情况下没有意义，直接隐藏而不是留一个失效的控件
        let shapeFilledNow = showShape && (canvas.selectedAnnotation?.isFilled ?? canvas.shapeFilled)
        let showWidth = !showWatermark && !showMosaic && !showText && !showNumber && !shapeFilledNow
            && (propertyTool == .pen || propertyTool == .arrow
                || propertyTool == .rectangle || propertyTool == .ellipse)
        shapeFillSegment.isHidden = !showShape
        if showShape {
            updateShapeFillControl(for: propertyTool)
            shapeFillSegment.selectedSegment = (canvas.selectedAnnotation?.isFilled ?? canvas.shapeFilled) ? 1 : 0
        }
        mosaicLabel.isHidden = !showMosaic
        mosaicSegment.isHidden = !showMosaic
        mosaicStrengthLabel.isHidden = !showMosaic
        mosaicStrengthSlider.isHidden = !showMosaic
        mosaicStrengthValue.isHidden = !showMosaic
        redactButton.isHidden = !showMosaic
        redactButton.isEnabled = !actions.isRedactBusy
        // 马赛克与填充图形不需要线宽；粗细只对画笔/箭头/未填充的矩形/椭圆出现
        widthLabel.isHidden = !showWidth
        widthSlider.isHidden = !showWidth
        widthValue.isHidden = !showWidth
        let showSize = showText || showNumber
        fontSizeLabel.stringValue = showNumber ? L("大小") : L("字号")
        fontSizeLabel.isHidden = !showSize
        fontSizeSlider.isHidden = !showSize
        fontSizeValue.isHidden = !showSize
        sizePresetSegment.isHidden = !showSize
        arrowStyleLabel.isHidden = !showArrow
        arrowStyleSegment.isHidden = !showArrow
        if showSize {
            let range = showNumber ? AnnotationCanvas.numberSizeRange : 12...112
            fontSizeSlider.minValue = Double(range.lowerBound)
            fontSizeSlider.maxValue = Double(range.upperBound)
            let current = showNumber ? canvas.currentNumberSize : canvas.currentTextFontSize
            let presets = showNumber ? AnnotationCanvas.numberSizePresets : AnnotationCanvas.textFontSizePresets
            sizePresetSegment.selectedSegment = presets.indices.first { abs(presets[$0] - current) < 0.5 } ?? -1
        }
        if showArrow {
            arrowStyleSegment.selectedSegment = canvas.currentArrowStyle.rawValue
        }
        watermarkControls.isHidden = !showWatermark
        watermarkMode.isHidden = !showWatermark
        watermarkTextField.isHidden = !showWatermark
        rotationLabel.isHidden = !showWatermark
        rotationSlider.isHidden = !showWatermark
        rotationValue.isHidden = !showWatermark
        sizeLabel.isHidden = !showWatermark
        sizeSlider.isHidden = !showWatermark
        sizeValue.isHidden = !showWatermark
        removeWatermarkButton.isHidden = !showWatermark
        if showWatermark, let watermark = canvas.watermark {
            watermarkMode.selectedSegment = WatermarkMode.allCases.firstIndex(of: watermark.mode) ?? 0
            // 正在输入时不回写字符串，避免光标被打断
            if watermarkTextField.currentEditor() == nil {
                watermarkTextField.stringValue = watermark.text
            }
            rotationSlider.doubleValue = watermark.rotation
            rotationValue.stringValue = "\(Int(watermark.rotation.rounded()))°"
            sizeSlider.doubleValue = watermark.fontSize
            sizeValue.stringValue = "\(Int(watermark.fontSize.rounded()))"
        }
        let needsOptions = showWatermark || showShape || showMosaic || showWidth || showText || showNumber || showArrow
        let targetOptionsHeight: CGFloat = showWatermark ? 76 : (needsOptions ? 44 : 0)
        if optionsRowHeightConstraint?.constant != targetOptionsHeight {
            if isVisible && !Motion.reduceMotion {
                if needsOptions { optionsBar.isHidden = false }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = Motion.fast
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    optionsRowHeightConstraint?.animator().constant = targetOptionsHeight
                    optionsBar.animator().alphaValue = needsOptions ? 1 : 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.optionsRowHeightConstraint?.constant == 0 else { return }
                        self.optionsBar.isHidden = true
                    }
                })
            } else {
                optionsRowHeightConstraint?.constant = targetOptionsHeight
                optionsBar.alphaValue = needsOptions ? 1 : 0
                optionsBar.isHidden = !needsOptions
            }
        }
        let fontSize = showNumber ? canvas.currentNumberSize : canvas.currentTextFontSize
        if showNumber || showText {
            fontSizeSlider.doubleValue = fontSize
            fontSizeValue.stringValue = "\(Int(fontSize.rounded()))"
        }
        let strength = canvas.currentMosaicStrength
        mosaicStrengthSlider.doubleValue = Double(strength)
        mosaicStrengthValue.stringValue = "\(Int(strength.rounded()))"
        undoButton.isEnabled = canvas.canUndo
        redoButton.isEnabled = canvas.canRedo
        deleteButton.isEnabled = canvas.selectedAnnotation != nil
        clearButton.isEnabled = !canvas.annotations.isEmpty || canvas.hasMeasurement
        zoomLabel.stringValue = "\(Int((canvas.zoom * 100).rounded()))%"
        magnifierButton.state = canvas.tool == .magnifier ? .on : .off
        SettingsAppearance.setToolActive(magnifierButton, canvas.tool == .magnifier, inactiveColor: .labelColor)
        toolSegment.selectedSegment = canvas.tool == .magnifier ? -1 : (allTools.firstIndex(of: canvas.tool) ?? -1)
    }

    @objc private func toolChanged() {
        guard let tool = allTools[safe: toolSegment.selectedSegment] else { return }
        if canvas.watermarkEditing { canvas.endWatermarkEditing() }
        canvas.tool = tool
        refresh()
    }
    @objc private func shapeFillChanged() {
        canvas.applyShapeFilled(shapeFillSegment.selectedSegment == 1)
        refresh()
    }
    @objc private func magnifierTapped() {
        canvas.tool = .magnifier
        refresh()
    }
    @objc private func mosaicChanged() {
        guard let style = MosaicStyle(rawValue: mosaicSegment.selectedSegment) else { return }
        canvas.applyMosaicStyle(style)
    }
    @objc private func mosaicStrengthChanged() {
        let value = CGFloat(mosaicStrengthSlider.doubleValue)
        mosaicStrengthValue.stringValue = "\(Int(value.rounded()))"
        canvas.applyMosaicStrength(value)
    }
    @objc private func widthChanged() {
        let value = CGFloat(widthSlider.doubleValue)
        widthValue.stringValue = "\(Int(value))"
        canvas.applyLineWidth(value)
    }
    @objc private func fontSizeChanged(_ sender: NSSlider) {
        // 不再吸附到固定档位：拖动即为连续字号，避免手感发涩
        let value = CGFloat(sender.doubleValue.rounded())
        fontSizeValue.stringValue = "\(Int(value))"
        if (canvas.selectedAnnotation?.tool ?? canvas.tool) == .number {
            canvas.applyNumberSize(value)
            let presets = AnnotationCanvas.numberSizePresets
            sizePresetSegment.selectedSegment = presets.indices.first { abs(presets[$0] - value) < 0.5 } ?? -1
        } else {
            canvas.applyTextFontSize(value)
            let presets = AnnotationCanvas.textFontSizePresets
            sizePresetSegment.selectedSegment = presets.indices.first { abs(presets[$0] - value) < 0.5 } ?? -1
        }
    }
    @objc private func sizePresetChanged() {
        let number = (canvas.selectedAnnotation?.tool ?? canvas.tool) == .number
        let presets = number ? AnnotationCanvas.numberSizePresets : AnnotationCanvas.textFontSizePresets
        guard presets.indices.contains(sizePresetSegment.selectedSegment) else { return }
        let value = presets[sizePresetSegment.selectedSegment]
        fontSizeSlider.doubleValue = value
        fontSizeValue.stringValue = "\(Int(value.rounded()))"
        if number { canvas.applyNumberSize(value) } else { canvas.applyTextFontSize(value) }
    }
    @objc private func arrowStyleChanged() {
        guard let style = ArrowStyle(rawValue: arrowStyleSegment.selectedSegment) else { return }
        canvas.applyArrowStyle(style)
    }
    @objc private func deleteTapped() { canvas.deleteSelected(); refresh() }
    @objc private func clearTapped() { canvas.clearAll(); refresh() }
    @objc private func discardImageTapped() {
        performClose(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if bypassCloseConfirmation || (!canvas.canUndo && canvas.annotations.isEmpty) {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("放弃当前标注吗？")
        alert.informativeText = L("当前图片包含未保存的标注，关闭后将不会保留。")
        alert.addButton(withTitle: L("继续编辑"))
        let discard = alert.addButton(withTitle: L("放弃"))
        discard.hasDestructiveAction = true
        return runModalAlert(alert, for: self) == .alertSecondButtonReturn
    }
    @objc private func zoomInTapped() { canvas.zoomIn(); refresh() }
    @objc private func zoomOutTapped() { canvas.zoomOut(); refresh() }
    @objc private func fitTapped() { canvas.resetZoom(); refresh() }
    @objc private func pinTapped() { actions.pinTapped() }
    @objc private func eyedropperTapped() { actions.eyedropperTapped(); refresh() }
    @objc private func measureTapped() { actions.measureTapped(); refresh() }
    @objc private func watermarkTapped() {
        if canvas.watermarkEditing {
            canvas.endWatermarkEditing()
        } else {
            if canvas.watermark == nil {
                var config = WatermarkConfiguration()
                config.colorHex = canvas.color.hexString
                if config.text.isEmpty { config.text = "Sakura-Cap" }
                canvas.applyWatermark(config)
            }
            canvas.beginWatermarkEditing()
        }
        refresh()
    }

    @objc private func watermarkModeChanged() {
        guard var config = canvas.watermark,
              let mode = WatermarkMode.allCases[safe: watermarkMode.selectedSegment] else { return }
        config.mode = mode
        canvas.applyWatermark(config)
        refresh()
    }

    @objc private func watermarkTextChanged() {
        guard var config = canvas.watermark else { return }
        config.text = watermarkTextField.stringValue
        canvas.previewWatermark(config)
    }

    @objc private func watermarkRotationChanged(_ sender: NSSlider) {
        guard var config = canvas.watermark else { return }
        config.rotation = CGFloat(sender.doubleValue)
        rotationValue.stringValue = "\(Int(sender.doubleValue.rounded()))°"
        canvas.previewWatermark(config)
    }

    @objc private func watermarkSizeChanged(_ sender: NSSlider) {
        guard var config = canvas.watermark else { return }
        let target = CGFloat(sender.doubleValue)
        let snapped = AnnotationCanvas.textFontSizes.min(by: { abs($0 - target) < abs($1 - target) }) ?? target
        config.fontSize = snapped
        sizeValue.stringValue = "\(Int(snapped.rounded()))"
        canvas.previewWatermark(config)
    }

    @objc private func removeWatermarkTapped() {
        canvas.applyWatermark(nil)
        canvas.endWatermarkEditing()
        refresh()
    }

    @objc private func askAITapped() { actions.askAITapped() }
    @objc private func ocrTapped() {
        guard !showRecognitionMenu(for: .ocr, from: ocrButton) else { return }
        actions.ocrTapped()
        refresh()
    }
    @objc private func barcodeTapped() {
        guard !showRecognitionMenu(for: .barcode, from: barcodeButton) else { return }
        actions.barcodeTapped()
        refresh()
    }
    @objc private func translateTapped() {
        guard !showRecognitionMenu(for: .translate, from: translateButton) else { return }
        actions.translateTapped()
        refresh()
    }
    @objc private func uploadTapped() { actions.uploadTapped() }
    @objc private func redactTapped() { actions.redactTapped() }
    @objc private func undoTapped() { actions.undoTapped() }
    @objc private func redoTapped() { actions.redoTapped() }
    @objc private func saveTapped() { actions.saveTapped() }
    @objc private func copyTapped() { actions.copyTapped() }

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
            actions.recognizeCurrentSelection(action)
        } else {
            switch action {
            case .ocr: actions.ocrTapped()
            case .barcode: actions.barcodeTapped()
            case .translate: actions.translateTapped()
            }
        }
        refresh()
    }

    override func close() {
        super.close()
        onClose?(self)
    }
}
