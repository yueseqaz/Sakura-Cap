// [INPUT]: 依赖AudioRecorderController、Motion 与 LucideIcon。
// [OUTPUT]: 提供录音悬浮条控制器与录音状态视图。
// [POS]: UI 的纯音频录制反馈，连接计时、波形与录制命令。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import Combine

/// 录音悬浮条：脉动红点 + 律动条 + 时间 + 暂停/停止。
/// 胶囊造型、毛玻璃、可拖动、不进入截屏/录屏画面，并通过 Combine 实时跟随状态。
@MainActor
final class AudioHUDController {
    static let shared = AudioHUDController()

    private var panel: NSPanel?
    private var cancellables = Set<AnyCancellable>()

    func show(controller: AudioRecorderController) {
        // 待开始时已经显示过；真正开录不要再拆一次窗口，否则会闪一下
        guard panel == nil else { return }
        hide()
        let content = AudioHUDView()
        content.onPause = { [weak controller] in controller?.togglePause() }
        content.onStop = { [weak controller] in controller?.stop() }
        content.onStart = { [weak controller] in controller?.start() }
        content.onCancel = { [weak controller] in controller?.cancel() }
        content.onSourceChange = { [weak controller, weak content] source in
            controller?.selectSource(source)
            if let controller, let content {
                content.apply(state: controller.state, elapsed: controller.elapsed, source: controller.source)
            }
        }
        content.apply(state: controller.state, elapsed: controller.elapsed, source: controller.source)

        Publishers.CombineLatest3(controller.$state, controller.$elapsed, controller.$source)
            .receive(on: DispatchQueue.main)
            .sink { [weak content, weak self] state, elapsed, source in
                content?.apply(state: state, elapsed: elapsed, source: source)
                if state == .idle {
                    self?.hide()
                } else if let panel = self?.panel {
                    self?.resize(panel, width: AudioHUDView.width(for: state))
                }
            }
            .store(in: &cancellables)

        let screen = (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: AudioHUDView.width(for: controller.state), height: 48)
        let origin = NSPoint(x: screen.midX - size.width / 2,
                             y: screen.minY + 24)
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = WindowPresentation.Levels.audioHUD
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovableByWindowBackground = true
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        content.autoresizingMask = [.width, .height]
        panel.contentView = content

        self.panel = panel
        Motion.fadeInWindow(panel,
                            finalOrigin: origin,
                            slideY: Motion.reduceMotion ? 0 : 8,
                            duration: Motion.fast)
    }

    func hide() {
        cancellables.removeAll()
        guard let panel else { return }
        self.panel = nil
        Motion.fadeOutWindow(panel,
                             slideY: Motion.reduceMotion ? 0 : 6,
                             duration: Motion.fast)
    }

    private func resize(_ panel: NSPanel, width: CGFloat) {
        guard abs(panel.frame.width - width) > 0.5 else { return }
        var frame = panel.frame
        let centerX = frame.midX
        frame.size.width = width
        frame.origin.x = centerX - width / 2
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            frame.origin.x = min(max(visible.minX, frame.origin.x), visible.maxX - width)
        }
        panel.setFrame(frame, display: true)
    }
}

/// 胶囊内容视图（纯 AppKit 绘制）
final class AudioHUDView: NSView {
    var onPause: (() -> Void)?
    var onStop: (() -> Void)?
    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSourceChange: ((AudioRecorderController.Source) -> Void)?
    private var state: AudioRecorderController.State = .recording
    private let sourceSegmented: NSSegmentedControl

    private let backdrop = GlassBackdropView(frame: .zero,
                                             role: .floatingPanel,
                                             cornerRadius: 24,
                                             capsule: true,
                                             preferDarkChrome: true)
    private let dot = NSView()
    private let timeField = NSTextField(labelWithString: "00:00")
    private var bars: [NSView] = []
    private let pauseButton = HoverIconButton()
    private let stopButton = HoverIconButton()
    private var paused = false

    static func width(for state: AudioRecorderController.State) -> CGFloat {
        state == .ready ? 430 : 212
    }

    override init(frame frameRect: NSRect) {
        sourceSegmented = NSSegmentedControl(
            labels: AudioRecorderController.Source.allCases.map(\.shortLabel),
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 24
        layer?.masksToBounds = true
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)

        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.cornerRadius = 5
        dot.frame = NSRect(x: 16, y: 19, width: 10, height: 10)
        addSubview(dot)

        // 律动条（4 根，相位错开）
        for index in 0..<4 {
            let bar = NSView(frame: NSRect(x: 34 + CGFloat(index) * 5, y: 18, width: 3, height: 12))
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
            bar.layer?.cornerRadius = 1.5
            addSubview(bar)
            bars.append(bar)
        }

        timeField.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        timeField.textColor = .white
        timeField.backgroundColor = .clear
        timeField.isBezeled = false
        timeField.isEditable = false
        timeField.frame = NSRect(x: 60, y: 14, width: 62, height: 20)
        addSubview(timeField)

        configureIconButton(pauseButton, icon: .pause, tint: .white, toolTip: L("暂停录制"), action: #selector(pauseTapped))
        pauseButton.frame = NSRect(x: 132, y: 10, width: 28, height: 28)
        configureIconButton(stopButton, icon: .square, tint: .systemRed, toolTip: L("停止录制"), action: #selector(stopTapped))
        stopButton.frame = NSRect(x: 168, y: 10, width: 28, height: 28)

        sourceSegmented.controlSize = .small
        sourceSegmented.segmentStyle = .rounded
        sourceSegmented.appearance = NSAppearance(named: .darkAqua)
        sourceSegmented.selectedSegment = -1
        sourceSegmented.target = self
        sourceSegmented.action = #selector(sourceChanged)
        sourceSegmented.isHidden = true
        sourceSegmented.setAccessibilityLabel(L("录音来源"))
        addSubview(sourceSegmented)

        startPulse()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    @objc private func sourceChanged() {
        let index = sourceSegmented.selectedSegment
        guard AudioRecorderController.Source.allCases.indices.contains(index) else { return }
        onSourceChange?(AudioRecorderController.Source.allCases[index])
    }

    private func layout(for state: AudioRecorderController.State) {
        if state == .ready {
            sourceSegmented.isHidden = false
            sourceSegmented.frame = NSRect(x: 130, y: 11, width: 210, height: 26)
            pauseButton.frame = NSRect(x: 350, y: 10, width: 28, height: 28)
            stopButton.frame = NSRect(x: 386, y: 10, width: 28, height: 28)
        } else {
            sourceSegmented.isHidden = true
            pauseButton.frame = NSRect(x: 132, y: 10, width: 28, height: 28)
            stopButton.frame = NSRect(x: 168, y: 10, width: 28, height: 28)
        }
    }

    private func configureIconButton(_ button: HoverIconButton, icon: LucideIcon, tint: NSColor, toolTip: String, action: Selector) {
        button.cornerRadius = 14
        button.hoverFillColor = NSColor.white.withAlphaComponent(0.16)
        button.pressFillColor = NSColor.white.withAlphaComponent(0.28)
        button.inactiveTintColor = tint
        button.showsActiveBorder = false
        button.image = icon.image(size: 12, accessibilityDescription: toolTip)
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.target = self
        button.action = action
        addSubview(button)
    }

    @objc private func pauseTapped() {
        if state == .ready {
            guard sourceSegmented.selectedSegment >= 0 else { return }
            onStart?()
        } else {
            onPause?()
        }
    }

    @objc private func stopTapped() {
        state == .ready ? onCancel?() : onStop?()
    }

    // MARK: 动画

    private func startPulse() {
        paused = false
        dot.layer?.opacity = 1.0
        for bar in bars { bar.layer?.transform = CATransform3DIdentity }
        guard !Motion.reduceMotion else { return }

        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.25
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.layer?.add(pulse, forKey: "pulse")

        for (index, bar) in bars.enumerated() {
            let bounce = CABasicAnimation(keyPath: "transform.scale.y")
            bounce.fromValue = 0.35
            bounce.toValue = 1.5
            bounce.duration = 0.5
            bounce.autoreverses = true
            bounce.repeatCount = .infinity
            bounce.beginTime = CACurrentMediaTime() + Double(index) * 0.12
            bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.layer?.add(bounce, forKey: "bounce")
        }
    }

    private func stopAnimations() {
        dot.layer?.removeAnimation(forKey: "pulse")
        bars.forEach { $0.layer?.removeAnimation(forKey: "bounce") }
        paused = true
        let applyRest = {
            self.dot.layer?.opacity = 0.7
            for bar in self.bars {
                bar.layer?.transform = CATransform3DMakeScale(1, 0.4, 1)
            }
        }
        if Motion.reduceMotion {
            applyRest()
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.fast
                context.allowsImplicitAnimation = true
                applyRest()
            }
        }
    }

    // MARK: 状态

    func apply(state: AudioRecorderController.State, elapsed: TimeInterval, source: AudioRecorderController.Source?) {
        let previous = self.state
        self.state = state
        layout(for: state)
        if let source, let index = AudioRecorderController.Source.allCases.firstIndex(of: source) {
            sourceSegmented.selectedSegment = index
        } else {
            sourceSegmented.selectedSegment = -1
        }
        let hasSource = source != nil
        pauseButton.isEnabled = state != .ready || hasSource
        pauseButton.alphaValue = state == .ready && !hasSource ? 0.35 : 1
        let seconds = Int(elapsed)
        timeField.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)

        if state == .idle {
            stopAnimations()
            return
        }
        // 待开始：橙色静止点 + 播放键（开始）+ 叉号（取消）
        if state == .ready {
            guard previous != .ready else { return }
            stopAnimations()
            timeField.stringValue = L("待开始")
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            bars.forEach { $0.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.9).cgColor }
            let startTitle = L("开始录音")
            pauseButton.image = LucideIcon.play.image(size: 12, accessibilityDescription: startTitle)
            pauseButton.toolTip = startTitle
            pauseButton.setAccessibilityLabel(startTitle)
            let cancelTitle = L("取消")
            stopButton.image = LucideIcon.x.image(size: 12, accessibilityDescription: cancelTitle)
            stopButton.toolTip = cancelTitle
            stopButton.setAccessibilityLabel(cancelTitle)
            return
        }

        if state == .paused, !paused {
            stopAnimations()
            let resumeTitle = L("继续录制")
            pauseButton.image = LucideIcon.play.image(size: 12, accessibilityDescription: resumeTitle)
            pauseButton.toolTip = resumeTitle
            pauseButton.setAccessibilityLabel(resumeTitle)
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            bars.forEach { $0.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.9).cgColor }
        } else if state == .recording, paused {
            startPulse()
            let stopTitle = L("停止录制")
            stopButton.image = LucideIcon.square.image(size: 12, accessibilityDescription: stopTitle)
            stopButton.toolTip = stopTitle
            stopButton.setAccessibilityLabel(stopTitle)
            let pauseTitle = L("暂停录制")
            pauseButton.image = LucideIcon.pause.image(size: 12, accessibilityDescription: pauseTitle)
            pauseButton.toolTip = pauseTitle
            pauseButton.setAccessibilityLabel(pauseTitle)
            dot.layer?.backgroundColor = NSColor.systemRed.cgColor
            bars.forEach { $0.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor }
        }
    }
}
