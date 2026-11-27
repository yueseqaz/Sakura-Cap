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
        hide()
        let content = AudioHUDView()
        content.onPause = { [weak controller] in controller?.togglePause() }
        content.onStop = { [weak controller] in controller?.stop() }
        content.apply(state: controller.state, elapsed: controller.elapsed)

        Publishers.CombineLatest(controller.$state, controller.$elapsed)
            .receive(on: DispatchQueue.main)
            .sink { [weak content, weak self] state, elapsed in
                content?.apply(state: state, elapsed: elapsed)
                if state == .idle {
                    self?.hide()
                }
            }
            .store(in: &cancellables)

        let screen = (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: 212, height: 48)
        let origin = NSPoint(x: screen.midX - size.width / 2,
                             y: screen.maxY - size.height - 12)
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovableByWindowBackground = true
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.contentView = content

        self.panel = panel
        Toast.reservedTopInset = 72
        Motion.fadeInWindow(panel,
                            finalOrigin: origin,
                            slideY: Motion.reduceMotion ? 0 : 8,
                            duration: Motion.fast)
    }

    func hide() {
        cancellables.removeAll()
        Toast.reservedTopInset = 0
        guard let panel else { return }
        self.panel = nil
        Motion.fadeOutWindow(panel,
                             slideY: Motion.reduceMotion ? 0 : 6,
                             duration: Motion.fast)
    }
}

/// 胶囊内容视图（纯 AppKit 绘制）
final class AudioHUDView: NSView {
    var onPause: (() -> Void)?
    var onStop: (() -> Void)?

    private let dot = NSView()
    private let timeField = NSTextField(labelWithString: "00:00")
    private var bars: [NSView] = []
    private let pauseButton = HoverIconButton()
    private let stopButton = HoverIconButton()
    private var paused = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 24
        layer?.masksToBounds = true

        let material = NSVisualEffectView(frame: .zero)
        material.material = .hudWindow
        material.blendingMode = .withinWindow
        material.state = .active
        material.autoresizingMask = [.width, .height]
        addSubview(material)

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

        configureIconButton(pauseButton, symbol: "pause.fill", tint: .white, toolTip: L("暂停录制"), action: #selector(pauseTapped))
        pauseButton.frame = NSRect(x: 132, y: 10, width: 28, height: 28)
        configureIconButton(stopButton, symbol: "stop.fill", tint: .systemRed, toolTip: L("停止录制"), action: #selector(stopTapped))
        stopButton.frame = NSRect(x: 168, y: 10, width: 28, height: 28)

        startPulse()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    private func configureIconButton(_ button: HoverIconButton, symbol: String, tint: NSColor, toolTip: String, action: Selector) {
        button.cornerRadius = 14
        button.hoverFillColor = NSColor.white.withAlphaComponent(0.16)
        button.pressFillColor = NSColor.white.withAlphaComponent(0.28)
        button.inactiveTintColor = tint
        button.showsActiveBorder = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .bold))
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.target = self
        button.action = action
        addSubview(button)
    }

    @objc private func pauseTapped() { onPause?() }
    @objc private func stopTapped() { onStop?() }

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

    func apply(state: AudioRecorderController.State, elapsed: TimeInterval) {
        let seconds = Int(elapsed)
        timeField.stringValue = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        if state == .paused, !paused {
            stopAnimations()
            let resumeTitle = L("继续录制")
            pauseButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: resumeTitle)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            pauseButton.toolTip = resumeTitle
            pauseButton.setAccessibilityLabel(resumeTitle)
            dot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            bars.forEach { $0.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.9).cgColor }
        } else if state == .recording, paused {
            startPulse()
            let pauseTitle = L("暂停录制")
            pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: pauseTitle)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .bold))
            pauseButton.toolTip = pauseTitle
            pauseButton.setAccessibilityLabel(pauseTitle)
            dot.layer?.backgroundColor = NSColor.systemRed.cgColor
            bars.forEach { $0.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor }
        }
    }
}
