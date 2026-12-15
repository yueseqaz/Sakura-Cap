// [INPUT]: 依赖AppKit、HoverIconButton 与 LucideIcon。
// [OUTPUT]: 提供图片贴图控制器与浮动窗口。
// [POS]: 标注模块的独立贴图入口，承载缩放与移动。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

/// 「定住」：把图片干干净净地贴在屏幕上（无边框、无标题栏），四周只有一圈红色虚线框。
/// 右上角有关闭 / 放大 / 缩小按钮；鼠标滚轮或 +/- 可等比例缩放；拖动可移动；双击或 Esc/⌘W 关闭。
@MainActor
final class PinnedImageController {
    static let shared = PinnedImageController()
    private var windows: [PinnedImageWindow] = []

    func pin(_ image: CGImage) {
        let window = PinnedImageWindow(image: image, offsetIndex: windows.count) { [weak self] closed in
            self?.windows.removeAll { $0 === closed }
        }
        windows.append(window)
        Motion.fadeInWindow(window,
                            finalOrigin: window.frame.origin,
                            slideY: Motion.reduceMotion ? 0 : -6,
                            duration: Motion.fast)
    }
}

final class PinnedImageWindow: NSWindow {
    private let pinnedView = PinnedImageView()
    private let onClose: (PinnedImageWindow) -> Void
    private let baseSize: NSSize
    private var zoom: CGFloat = 1
    private let minZoom: CGFloat
    private let maxZoom: CGFloat
    private var isClosing = false

    init(image: CGImage, offsetIndex: Int, onClose: @escaping (PinnedImageWindow) -> Void) {
        self.onClose = onClose
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = min(1, min(visible.width * 0.8 / CGFloat(image.width), visible.height * 0.8 / CGFloat(image.height)))
        baseSize = NSSize(width: max(40, CGFloat(image.width) * scale), height: max(40, CGFloat(image.height) * scale))
        minZoom = max(0.01, 6 / max(baseSize.width, baseSize.height))
        maxZoom = max(1, min(visible.width / baseSize.width, visible.height / baseSize.height))

        super.init(contentRect: NSRect(origin: .zero, size: baseSize),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        level = WindowPresentation.Levels.floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly // 可用于录制里当参考图
        isMovableByWindowBackground = true
        ignoresMouseEvents = false
        pinnedView.frame = NSRect(origin: .zero, size: baseSize)
        pinnedView.autoresizingMask = [.width, .height]
        pinnedView.image = image
        pinnedView.onDoubleClick = { [weak self] in self?.dismissAnimated() }
        contentView = pinnedView

        let controls = NSStackView(views: [
            makeControl(.zoomOut, L("缩小"), #selector(zoomOutTapped)),
            makeControl(.zoomIn, L("放大"), #selector(zoomInTapped)),
            makeControl(.x, L("关闭窗口"), #selector(closeTapped)),
        ])
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.translatesAutoresizingMaskIntoConstraints = false
        controls.alphaValue = 0
        pinnedView.controls = controls
        pinnedView.addSubview(controls)
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: pinnedView.topAnchor, constant: 8),
            controls.trailingAnchor.constraint(equalTo: pinnedView.trailingAnchor, constant: -8),
        ])

        let stagger = CGFloat(offsetIndex % 5) * 24
        let rawX = visible.midX - baseSize.width / 2 + stagger
        let rawY = visible.midY - baseSize.height / 2 + stagger
        let clampedX = min(max(visible.minX + 8, rawX), visible.maxX - baseSize.width - 8)
        let clampedY = min(max(visible.minY + 8, rawY), visible.maxY - baseSize.height - 8)
        setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
    }

    private func makeControl(_ icon: LucideIcon, _ label: String, _ action: Selector) -> HoverIconButton {
        let button = HoverIconButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        button.cornerRadius = 12
        button.showsActiveBorder = false
        button.hoverFillColor = NSColor.black.withAlphaComponent(0.72)
        button.pressFillColor = NSColor.black.withAlphaComponent(0.88)
        button.inactiveTintColor = .white
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        button.image = icon.image(size: 11, accessibilityDescription: label)
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    /// 等比例缩放，保持「左上角」不动并钳制在屏幕可见区域内
    func zoomBy(_ factor: CGFloat, animated: Bool = false) {
        let targetZoom = min(maxZoom, max(minZoom, zoom * factor))
        applyZoom(targetZoom, animated: animated)
    }

    private func applyZoom(_ newZoom: CGFloat, animated: Bool) {
        guard abs(newZoom - zoom) > 0.0001 else { return }
        zoom = newZoom
        let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        let size = NSSize(width: baseSize.width * zoom, height: baseSize.height * zoom)
        let rawY = topLeft.y - size.height
        let clampedX = min(max(visible.minX + 4, topLeft.x), max(visible.minX + 4, visible.maxX - size.width - 4))
        let clampedY = min(max(visible.minY + 4, rawY), max(visible.minY + 4, visible.maxY - size.height - 4))
        let targetFrame = NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
        Motion.setFrame(self, to: targetFrame, display: true, animate: animated, duration: Motion.fast)
    }

    @objc private func zoomInTapped() { zoomBy(1.12, animated: true) }
    @objc private func zoomOutTapped() { zoomBy(0.89, animated: true) }
    @objc private func closeTapped() { dismissAnimated() }

    func dismissAnimated() {
        guard !isClosing else { return }
        isClosing = true
        Motion.fadeOutWindow(self, duration: Motion.fast, close: true)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { dismissAnimated(); return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let char = event.charactersIgnoringModifiers?.lowercased()
        if mods.contains(.command), char == "w" { dismissAnimated(); return }
        switch char {
        case "+", "=": zoomBy(1.12, animated: true); return
        case "-", "_": zoomBy(0.89, animated: true); return
        case "0": applyZoom(1.0, animated: true); return
        default: break
        }
        super.keyDown(with: event)
    }

    override func close() {
        super.close()
        onClose(self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class PinnedImageView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    weak var controls: NSView?
    var onDoubleClick: (() -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { setControlsAlpha(1) }
    override func mouseExited(with event: NSEvent) { setControlsAlpha(0) }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    private func setControlsAlpha(_ alpha: CGFloat) {
        guard let controls else { return }
        if Motion.reduceMotion {
            controls.alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.fast
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            controls.animator().alphaValue = alpha
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image else { return }
        NSImage(cgImage: image, size: bounds.size).draw(in: bounds)

        // 红色虚线边框
        let border = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        border.lineWidth = 2
        let pattern: [CGFloat] = [6, 4]
        border.setLineDash(pattern, count: 2, phase: 0)
        NSColor.systemRed.setStroke()
        border.stroke()
    }

    override func scrollWheel(with event: NSEvent) {
        // 降敏：每格约 ±1.5%
        let factor = min(1.12, max(0.9, pow(1.012, event.scrollingDeltaY)))
        (window as? PinnedImageWindow)?.zoomBy(factor)
    }
}
