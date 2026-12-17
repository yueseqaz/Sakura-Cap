// [INPUT]: 依赖 RecordingController、SelectionController、WindowPicker 与 WindowPresentation。
// [OUTPUT]: 提供录制模式提示浮层，在尚未选定录制方式时展示屏幕提示词。
// [POS]: UI 的录制准备提示层，对应截屏顶部的操作提示词且绝不进入采集画面。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import Combine

/// 打开录制 HUD、尚未选定 全屏 / 区域 / 窗口 时，在 HUD 所在屏幕顶部显示一行提示词。
/// 仅做视觉提示：ignoresMouseEvents、sharingType = .none，不阻挡下方窗口操作。
@MainActor
final class RecordingModeHintController {
    private let controller: RecordingController
    private var window: NSWindow?
    private var pillSize: NSSize = .zero
    private var cancellables = Set<AnyCancellable>()

    init(controller: RecordingController) {
        self.controller = controller
        controller.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        controller.$targetChosen
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        controller.$preferredDisplayID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        controller.$sessionTarget
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        SelectionController.shared.$isActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        if #available(macOS 14.0, *) {
            WindowPicker.shared.$isPresenting
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.sync() }
                .store(in: &cancellables)
        }
    }

    /// 对应截屏选区顶部的提示词：用户选了区域/窗口后让位给各自的选择层。
    private func sync() {
        let pickingWindow: Bool
        if #available(macOS 14.0, *) {
            pickingWindow = WindowPicker.shared.isPresenting
        } else {
            pickingWindow = false
        }
        let shouldShow = controller.state == .ready && !controller.targetChosen
            && !SelectionController.shared.isActive && !pickingWindow
        if shouldShow {
            show()
        } else {
            hide()
        }
    }

    private func targetScreen() -> NSScreen? {
        if let id = controller.hudDisplayID,
           let screen = NSScreen.screens.first(where: { $0.displayID == id }) {
            return screen
        }
        return NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func show() {
        guard let screen = targetScreen() else { return }
        let window = window ?? makeWindow()
        self.window = window
        let pill = pillSize
        // 与截屏提示一致：屏幕顶部居中，但落在菜单栏下方可见范围内
        let frame = NSRect(x: screen.visibleFrame.midX - pill.width / 2,
                           y: screen.visibleFrame.maxY - pill.height - 24,
                           width: pill.width, height: pill.height)
        if window.isVisible {
            if window.frame != frame { window.setFrame(frame, display: true) }
            return
        }
        window.setFrame(frame, display: true)
        Motion.fadeInWindow(window, finalOrigin: frame.origin,
                            slideY: Motion.reduceMotion ? 0 : -6,
                            duration: Motion.fast)
    }

    private func hide() {
        guard let window, window.isVisible else { return }
        Motion.fadeOutWindow(window, duration: Motion.fast)
    }

    private func makeWindow() -> NSWindow {
        let text = L("选择录制模式开始录制")
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let pillSize = NSSize(width: ceil(textSize.width) + 32, height: ceil(textSize.height) + 18)
        self.pillSize = pillSize
        let view = HintPillView(frame: NSRect(origin: .zero, size: pillSize),
                                attributedText: NSAttributedString(string: text, attributes: attributes))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: pillSize),
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = WindowPresentation.Levels.recordingHUD
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .none
        window.contentView = view
        return window
    }
}

private final class HintPillView: NSView {
    private let attributedText: NSAttributedString

    init(frame: NSRect, attributedText: NSAttributedString) {
        self.attributedText = attributedText
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        NSColor.black.withAlphaComponent(0.58).setFill()
        pill.fill()
        let size = attributedText.size()
        attributedText.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                                        y: (bounds.height - size.height) / 2))
    }
}
