import AppKit

/// 长截图时的悬浮提示条：框选后选择自动或精准手动，手动模式显示位移校准条。
final class ScrollingHUDWindow: NSPanel {
    private let heightLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: L("选择滚动方式"))
    private let manualMeter = ManualScrollMeterView()
    private let scrollButton = NSButton(title: L("暂停"), target: nil, action: nil)
    private let autoChoiceButton = NSButton(title: L("自动滚动"), target: nil, action: nil)
    private let manualChoiceButton = NSButton(title: L("精准手动"), target: nil, action: nil)
    private let undoButton = NSButton(title: L("撤销上一段"), target: nil, action: nil)
    private let finishButton = NSButton(title: L("完成"), target: nil, action: nil)
    private let cancelButton = NSButton(title: L("取消"), target: nil, action: nil)

    init(onFinish: @escaping () -> Void, onCancel: @escaping () -> Void,
         onToggleScroll: @escaping () -> Void,
         onChooseAuto: @escaping () -> Void, onChooseManual: @escaping () -> Void,
         onUndo: @escaping () -> Void) {
        let size = NSSize(width: 390, height: 52)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        isMovableByWindowBackground = true

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        SettingsAppearance.applySurface(to: container, fill: SettingsAppearance.sidebar,
                                        border: SettingsAppearance.separator, radius: 12)

        stateLabel.font = .systemFont(ofSize: 12)
        stateLabel.lineBreakMode = .byTruncatingTail
        stateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stateLabel.widthAnchor.constraint(equalToConstant: 190).isActive = true
        heightLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        heightLabel.textColor = .secondaryLabelColor
        heightLabel.widthAnchor.constraint(equalToConstant: 112).isActive = true

        scrollButton.bezelStyle = .rounded
        scrollButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
        scrollButton.target = ClosureTarget.shared
        scrollButton.action = #selector(ClosureTarget.toggleScrollTapped)
        ClosureTarget.shared.toggleScroll = onToggleScroll

        autoChoiceButton.bezelStyle = .rounded
        autoChoiceButton.bezelColor = .controlAccentColor
        autoChoiceButton.keyEquivalent = "\r"
        autoChoiceButton.target = ClosureTarget.shared
        autoChoiceButton.action = #selector(ClosureTarget.chooseAutoTapped)
        ClosureTarget.shared.chooseAuto = onChooseAuto

        manualChoiceButton.bezelStyle = .rounded
        manualChoiceButton.target = ClosureTarget.shared
        manualChoiceButton.action = #selector(ClosureTarget.chooseManualTapped)
        ClosureTarget.shared.chooseManual = onChooseManual

        undoButton.bezelStyle = .rounded
        undoButton.target = ClosureTarget.shared
        undoButton.action = #selector(ClosureTarget.undoTapped)
        ClosureTarget.shared.undo = onUndo

        finishButton.bezelStyle = .rounded
        finishButton.bezelColor = .controlAccentColor
        finishButton.target = ClosureTarget.shared
        finishButton.action = #selector(ClosureTarget.finishTapped)
        ClosureTarget.shared.finish = onFinish
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = ClosureTarget.shared
        cancelButton.action = #selector(ClosureTarget.cancelTapped)
        ClosureTarget.shared.cancel = onCancel

        manualMeter.translatesAutoresizingMaskIntoConstraints = false
        manualMeter.isHidden = true
        manualMeter.widthAnchor.constraint(equalToConstant: 110).isActive = true
        manualMeter.heightAnchor.constraint(equalToConstant: 10).isActive = true

        let stack = NSStackView(views: [stateLabel, heightLabel, manualMeter, scrollButton,
                                        autoChoiceButton, manualChoiceButton,
                                        undoButton, finishButton, cancelButton])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])
        contentView = container
        setChooseMode()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.minY + 24))
        }
    }

    private func refit(animate: Bool = false) {
        contentView?.layoutSubtreeIfNeeded()
        let fitted = contentView?.fittingSize ?? frame.size
        guard fitted.width > 1 else { return }
        resizeCentered(to: fitted, animate: animate)
    }

    private func resizeCentered(to size: NSSize, animate: Bool) {
        let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let midX = frame.width > 1 ? frame.midX : visible.midX
        let x = min(max(visible.minX + 12, midX - size.width / 2), visible.maxX - size.width - 12)
        let y = frame.height > 1 ? min(max(visible.minY + 12, frame.minY), visible.maxY - size.height - 12) : visible.minY + 24
        Motion.setFrame(self, to: NSRect(x: x, y: y, width: size.width, height: size.height),
                        display: true, animate: animate, duration: Motion.fast)
    }

    /// 框选后的第一步：只展示「自动滚动 / 精准手动 / 取消」
    func setChooseMode() {
        stateLabel.stringValue = L("选择滚动方式")
        heightLabel.isHidden = true
        scrollButton.isHidden = true
        manualMeter.isHidden = true
        undoButton.isHidden = true
        undoButton.isEnabled = false
        finishButton.isHidden = true
        autoChoiceButton.isHidden = false
        manualChoiceButton.isHidden = false
        autoChoiceButton.keyEquivalent = "\r"
        finishButton.keyEquivalent = ""
        refit(animate: isVisible)
    }

    /// 选定滚动方式后：展示运行态控件（进度 / 暂停或恢复自动 / 完成 / 取消）
    func setRunningMode() {
        stateLabel.stringValue = L("正在准备采集…")
        autoChoiceButton.isHidden = true
        autoChoiceButton.keyEquivalent = ""
        manualChoiceButton.isHidden = true
        manualMeter.isHidden = true
        heightLabel.isHidden = false
        scrollButton.isHidden = false
        undoButton.isHidden = false
        undoButton.isEnabled = false
        finishButton.isHidden = false
        finishButton.keyEquivalent = "\r"
        resizeCentered(to: NSSize(width: 680, height: 52), animate: isVisible)
    }

    func setManualMode() {
        setRunningMode()
        manualMeter.isHidden = false
        undoButton.isEnabled = true
        scrollButton.title = L("自动滚动")
        resizeCentered(to: NSSize(width: 680, height: 52), animate: isVisible)
    }

    func setHeight(_ height: Int) {
        heightLabel.stringValue = String(format: L("已拼接 %d px"), height)
    }

    func setScrollState(_ message: String, running: Bool) {
        stateLabel.stringValue = message
        // running=自动滚动中可暂停；停止后按钮变为恢复自动滚动（手动模式常驻）
        scrollButton.title = running ? L("暂停") : L("自动滚动")
        // Keep the running HUD width stable while status text and pixel values change.
    }

    func setManualProgress(shift: Int, target: Int, min: Int, max: Int, state: String) {
        stateLabel.stringValue = state
        manualMeter.update(shift: shift, target: target, min: min, max: max)
        heightLabel.stringValue = target > 0
            ? String(format: L("本段 %d / %d px"), shift, target)
            : L("等待首帧")
        // Do not refit while tracking; status text must not move the HUD.
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 手动长截图的位移校准条：绿色区域是本次允许提交的滚动范围。
final class ManualScrollMeterView: NSView {
    private var shift = 0
    private var target = 1
    private var minShift = 0
    private var maxShift = 1

    func update(shift: Int, target: Int, min: Int, max maxShiftValue: Int) {
        self.shift = Swift.max(0, shift)
        self.target = Swift.max(1, target)
        self.minShift = Swift.max(0, min)
        self.maxShift = Swift.max(self.minShift + 1, maxShiftValue)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = bounds.insetBy(dx: 1, dy: 2)
        let radius = bounds.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()

        let scale = bounds.width / CGFloat(maxShift)
        let safe = CGRect(x: bounds.minX + CGFloat(minShift) * scale,
                          y: bounds.minY,
                          width: CGFloat(maxShift - minShift) * scale,
                          height: bounds.height)
        NSColor.systemGreen.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: safe, xRadius: radius, yRadius: radius).fill()

        let targetX = min(bounds.maxX, max(bounds.minX, bounds.minX + CGFloat(target) * scale))
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(rect: CGRect(x: targetX - 1, y: bounds.minY, width: 2, height: bounds.height)).fill()

        let inSafeZone = shift >= minShift && shift <= maxShift
        let x = min(bounds.maxX, max(bounds.minX, bounds.minX + CGFloat(shift) * scale))
        (inSafeZone ? NSColor.systemGreen : NSColor.labelColor).setFill()
        let dotSize: CGFloat = inSafeZone ? 8 : 6
        NSBezierPath(ovalIn: CGRect(x: x - dotSize / 2, y: bounds.midY - dotSize / 2, width: dotSize, height: dotSize)).fill()
    }
}

/// 简单闭包目标（按钮 target/action）
final class ClosureTarget: NSObject {
    static let shared = ClosureTarget()
    var finish: (() -> Void)?
    var cancel: (() -> Void)?
    var toggleScroll: (() -> Void)?
    var chooseAuto: (() -> Void)?
    var chooseManual: (() -> Void)?
    var undo: (() -> Void)?
    @objc func finishTapped() { finish?() }
    @objc func cancelTapped() { cancel?() }
    @objc func toggleScrollTapped() { toggleScroll?() }
    @objc func chooseAutoTapped() { chooseAuto?() }
    @objc func chooseManualTapped() { chooseManual?() }
    @objc func undoTapped() { undo?() }
}

/// 长截图实时预览：把当前拼接结果缩略显示在旁边
final class ScrollingPreviewWindow: NSWindow {
    private let imageView = NSImageView()

    init(region: RegionSelection) {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxHeight = min(440, visible.height * 0.55)
        let aspect = region.sckRect.height > 0 ? region.sckRect.width / region.sckRect.height : 0.6
        let width = max(120, min(maxHeight * aspect, 320))
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: maxHeight),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = NSColor.black.withAlphaComponent(0.35)
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        ignoresMouseEvents = true
        imageView.frame = NSRect(origin: .zero, size: NSSize(width: width, height: maxHeight))
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleProportionallyUpOrDown
        contentView = imageView
        alphaValue = 0
        setFrameOrigin(NSPoint(x: visible.maxX - width - 16, y: visible.midY - maxHeight / 2))
    }

    func update(image: CGImage) {
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        if alphaValue < 0.05 {
            Motion.fadeInWindow(self, finalOrigin: frame.origin, duration: Motion.fast)
        }
    }
}
