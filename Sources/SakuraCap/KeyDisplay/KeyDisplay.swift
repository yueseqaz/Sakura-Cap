import AppKit
import Combine
import SwiftUI

/// 按键显示引擎：录制期间收到按键 → 在「录制区域左下角」浮出按键文本，约 1 秒后淡出。
/// 窗口 sharingType = .readOnly（可被 ScreenCaptureKit 录进视频，与点击指示同理）。
@MainActor
final class KeyDisplay: ObservableObject {
    static let shared = KeyDisplay()

    @Published private(set) var isMonitoring = false
    @Published private(set) var permissionDenied = false

    private let monitor = KeyboardMonitor()
    private var window: KeyDisplayWindow?
    private var fadeTimer: Timer?
    private var fadeGeneration: UInt64 = 0
    private var capturing = false
    private var captureOverride: Bool?
    private var settingsCancellable: AnyCancellable?

    private init() {
        monitor.onKey = { [weak self] label in self?.handle(label) }
    }

    /// 订阅设置：开关打开即监听、关闭即停止（订阅时先按当前值执行一次）。
    /// 启动时调用一次；之后 UI 只改设置，引擎自己跟进。
    func startObservingSettings() {
        guard settingsCancellable == nil else { return }
        settingsCancellable = AppSettings.shared.$keyDisplayEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self, self.captureOverride == nil else { return }
                if enabled { self.start() } else { self.stop() }
            }
    }

    /// 启动监听（面板打开开关或开始录制时调用）。返回 false = 缺输入监控权限。
    @discardableResult
    func start() -> Bool {
        permissionDenied = false
        // CGEvent.tapCreate 无权限时也可能返回非 nil 但收不到事件，故先用 preflight 判定
        if !PermissionCenter.inputMonitoringGranted() {
            PermissionCenter.requestInputMonitoring()
        }
        let granted = PermissionCenter.inputMonitoringGranted()
        let ok = granted && monitor.start()
        isMonitoring = ok
        permissionDenied = !ok
        if !ok {
            Log.indicator.error("按键监听不可用：缺少「输入监控」权限（kTCCServiceListenEvent）")
        }
        return ok
    }

    func stop() {
        monitor.stop()
        isMonitoring = false
        fadeGeneration &+= 1
        fadeTimer?.invalidate()
        fadeTimer = nil
        if let window {
            Motion.fadeOutWindow(window, duration: 0.12)
        }
    }

    func beginCapture(showOverride: Bool? = nil) {
        capturing = true
        captureOverride = showOverride
        if showOverride != false { start() }
    }

    func endCapture() {
        capturing = false
        let restoreMonitoring = captureOverride != nil
        captureOverride = nil
        if restoreMonitoring, !AppSettings.shared.keyDisplayEnabled { stop() }
        fadeGeneration &+= 1
        fadeTimer?.invalidate()
        fadeTimer = nil
        if let window {
            self.window = nil
            Motion.fadeOutWindow(window, duration: 0.12, close: true)
        }
    }

    private func handle(_ label: String) {
        guard capturing, isMonitoring, !label.isEmpty, captureOverride ?? AppSettings.shared.keyDisplayEnabled else { return }
        show(label)
    }

    private func show(_ label: String) {
        guard let rect = Self.targetRect() else { return }
        fadeGeneration &+= 1
        let rawSize = KeyDisplayView.size(for: label)
        let inset: CGFloat = 24
        let maxW = max(120, rect.width - inset * 2)
        let size = NSSize(width: min(rawSize.width, maxW), height: rawSize.height)
        let window = self.window ?? KeyDisplayWindow(size: size)
        self.window = window
        let wasVisible = window.isVisible && window.alphaValue > 0.05
        let targetFrame = NSRect(x: rect.minX + inset, y: rect.minY + inset,
                                 width: size.width, height: size.height)
        window.update(label: label)
        if !wasVisible {
            window.setFrame(targetFrame, display: true)
            Motion.fadeInWindow(window, finalOrigin: targetFrame.origin, duration: 0.10)
        } else {
            Motion.setFrame(window, to: targetFrame, display: true, animate: true, duration: 0.08)
            window.alphaValue = 1
            window.orderFrontRegardless()
        }
        fadeTimer?.invalidate()
        let activeGen = fadeGeneration
        fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.fadeGeneration == activeGen else { return }
                self.fadeOut(generation: activeGen)
            }
        }
    }

    private func fadeOut(generation: UInt64) {
        guard let window, generation == fadeGeneration else { return }
        guard !Motion.reduceMotion else {
            window.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.fadeGeneration == generation else { return }
                self.window?.orderOut(nil)
            }
        })
    }

    /// 目标区域：全屏模式取所录屏幕；区域模式取选区内。按键窗口落在其左下角。
    private static func targetRect() -> NSRect? {
        RecordingTarget.rect()
    }
}

/// 按键覆盖层窗口：不可点击穿透、置顶、可被录制
final class KeyDisplayWindow: NSWindow {
    private let displayView: KeyDisplayView

    init(size: NSSize) {
        displayView = KeyDisplayView(frame: NSRect(origin: .zero, size: size))
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: .borderless, backing: .buffered, defer: false)
        // 淡出回调在 close() 后仍使用窗口，生命周期由 Swift 管理。
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        level = WindowPresentation.Levels.recordingOverlay
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly // 与点击指示同理：可被 SCK 录进视频
        hasShadow = false
        contentView = displayView
        alphaValue = 0
    }

    func update(label: String) {
        displayView.label = label
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 绘制：半透明深色圆角框 + 白色按键文本
final class KeyDisplayView: NSView {
    var label: String = "" { didSet { needsDisplay = true } }

    private static let textAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
        .foregroundColor: NSColor.white,
    ]

    static func size(for label: String) -> NSSize {
        let textSize = NSAttributedString(string: label, attributes: textAttributes).size()
        return NSSize(width: ceil(textSize.width) + 40, height: ceil(textSize.height) + 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 12, yRadius: 12)
        NSColor.black.withAlphaComponent(0.62).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        path.lineWidth = 1
        path.stroke()

        let text = NSAttributedString(string: label, attributes: Self.textAttributes)
        let size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}
