import AppKit
import Combine
import CoreGraphics

/// 选择意图（菜单「开始录制」子菜单 / 设置面板入口）：
/// - displayOnly：全屏录制——蓝框高亮光标所在屏，单击即录该屏
/// - regionOnly ：框选区域——拖拽蓝框选区域
enum SelectionIntent {
    case displayOnly
    case regionOnly
}

/// 选区用途：录制 / 截图 / OCR / 滚动截屏 / 二维码
enum SelectionPurpose {
    case record
    case screenshot
    case ocr
    case scrolling
    case qr
    case translate
    case aiImage   // 截屏问 AI：直接给图（视觉模型）
    case aiOCR     // 截屏问 AI：先 OCR 再带文字
}

enum SelectionResult {
    case display(CGDirectDisplayID)
    case region(RegionSelection)
}

@MainActor
final class SelectionController: NSObject, ObservableObject {
    static let shared = SelectionController()

    var onPicked: ((SelectionResult) -> Void)?
    var onCancelled: ((SelectionIntent) -> Void)?

    private(set) var currentIntent: SelectionIntent = .displayOnly
    private(set) var currentPurpose: SelectionPurpose = .record

    private var windows: [SelectionOverlayWindow] = []
    private var keyMonitor: Any?
    private var hoverTimer: Timer?
    private var hoveredDisplayID: CGDirectDisplayID = 0
    private var previousApp: NSRunningApplication?
    private var frozenImages: [CGDirectDisplayID: CGImage] = [:]

    /// 覆盖层是否正在展示；供录制模式提示等外围层订阅。
    @Published private(set) var isActive = false

    func begin(_ intent: SelectionIntent, purpose: SelectionPurpose = .record,
               autoSelectHoveredDisplay: Bool = false,
               frozenImages: [CGDirectDisplayID: CGImage] = [:]) {
        guard windows.isEmpty else { return }
        currentIntent = intent
        currentPurpose = purpose
        self.frozenImages = frozenImages
        if autoSelectHoveredDisplay, intent == .displayOnly,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            onPicked?(.display(screen.displayID))
            return
        }
        previousApp = NSWorkspace.shared.frontmostApplication
        isActive = true
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let window = SelectionOverlayWindow(screen: screen, controller: self)
            if Motion.reduceMotion {
                window.makeKeyAndOrderFront(nil)
            } else {
                window.alphaValue = 0
                window.makeKeyAndOrderFront(nil)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.10
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    window.animator().alphaValue = 1
                }
            }
            window.makeFirstResponder(window.overlayView)
            windows.append(window)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                self?.finish(result: nil)
                return nil
            }
            return event
        }
        startHoverTimer()
        updateHover()
    }

    fileprivate func finish(result: SelectionResult?, animated: Bool = true, restoreFocus: Bool = true) {
        guard !windows.isEmpty else { return }
        hoverTimer?.invalidate()
        hoverTimer = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        let closingWindows = windows
        windows.removeAll()
        isActive = false
        hoveredDisplayID = 0
        if result == nil, animated, !Motion.reduceMotion {
            // 取消框选时温和淡出；确认选择则立刻撤出，绝不挡住紧接着的截图取帧
            for window in closingWindows {
                Motion.fadeOutWindow(window, duration: 0.08)
            }
        } else {
            closingWindows.forEach { $0.orderOut(nil) }
        }
        if result != nil, currentPurpose == .screenshot {
            // 截图使用触发时冻结的画面，直接交给编辑器；不再切焦点后二次抓屏
            onPicked?(result!)
        } else {
            if restoreFocus { restoreFocusIfNeeded() }
            if let result {
                onPicked?(result)
            } else {
                onCancelled?(currentIntent)
                frozenImages.removeAll()
            }
        }
    }

    /// 截屏 HUD 切换其他模式时立即收起框选层，不切走焦点
    func cancelCurrentOverlayForModeSwitch() {
        finish(result: nil, animated: false, restoreFocus: false)
    }

    /// 截屏 HUD 取消按钮：正常收起框选层并还焦点
    func cancelCurrentOverlay() {
        finish(result: nil, animated: false, restoreFocus: true)
    }

    func takeFrozenImage(for displayID: CGDirectDisplayID) -> CGImage? {
        guard let image = frozenImages[displayID] else { return nil }
        return image
    }

    func clearFrozenImages() {
        frozenImages.removeAll()
    }

    /// 框选覆盖层需要应用激活才能接收鼠标事件（begin 里 NSApp.activate）。
    /// 结束后把激活状态还给原应用，否则系统会把 SakuraCap 自己的窗口
    /// （更新弹窗、菜单面板等）顶到用户正在操作的页面前面，非常割裂。
    /// 后续流程中真正需要用户注意的窗口（编辑器/结果窗）都会自行 NSApp.activate。
    private func restoreFocusIfNeeded() {
        NSApp.deactivate()
        let previous = previousApp
        previousApp = nil
        // deactivate 偶发不生效：轻推原应用补位（框选前就是自己则交给系统处理）
        guard let previous, previous.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if NSApp.isActive, !previous.isActive {
                _ = previous.activate()
            }
        }
    }

    private func startHoverTimer() {
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    /// 悬停高亮光标所在屏（30ms 轮询 NSEvent.mouseLocation，无需权限，跨屏可靠）
    private func updateHover() {
        guard currentIntent == .displayOnly, !windows.isEmpty else { return }
        let mouse = NSEvent.mouseLocation // AppKit 全局（左下原点）
        let displayHit = NSScreen.screens.first { $0.frame.contains(mouse) }?.displayID ?? 0
        guard displayHit != hoveredDisplayID else { return }
        hoveredDisplayID = displayHit
        for window in windows {
            window.overlayView.refreshHover(displayID: displayHit)
        }
    }
}

@MainActor
final class RegionFrameOverlay {
    static let shared = RegionFrameOverlay()

    private var window: NSWindow?

    func show(region: RegionSelection) {
        hide()
        guard let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }) else { return }
        let localRect = ScreenCoordinate.appKitLocalRect(fromSCKRect: region.sckRect, in: screen)
        let rawFrame = CGRect(x: screen.frame.minX + localRect.minX,
                              y: screen.frame.minY + localRect.minY,
                              width: localRect.width,
                              height: localRect.height)
        // 外扩 3pt 并设 sharingType = .none，框线提示清晰且绝不录进画面
        let frame = rawFrame.insetBy(dx: -3, dy: -3).intersection(screen.frame)
        let window = NSWindow(contentRect: frame,
                              styleMask: .borderless,
                              backing: .buffered,
                              defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = WindowPresentation.Levels.captureChrome
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.sharingType = .none
        window.contentView = RegionFrameView(frame: NSRect(origin: .zero, size: frame.size))
        self.window = window
        Motion.fadeInWindow(window, finalOrigin: frame.origin, duration: Motion.fast)
    }

    func hide() {
        guard let window else { return }
        self.window = nil
        Motion.fadeOutWindow(window, duration: Motion.fast)
    }
}

private final class RegionFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemBlue.withAlphaComponent(0.95).setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 3
        path.stroke()
    }
}

final class SelectionOverlayWindow: NSWindow {
    let overlayView: SelectionOverlayView
    private weak var controller: SelectionController?

    init(screen: NSScreen, controller: SelectionController) {
        self.controller = controller
        overlayView = SelectionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                           screen: screen,
                                           controller: controller)
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        level = WindowPresentation.Levels.captureOverlay
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        contentView = overlayView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            controller?.finish(result: nil)
            return
        }
        super.keyDown(with: event)
    }
}

final class SelectionOverlayView: NSView {
    private let screen: NSScreen
    private weak var controller: SelectionController?

    private var anchor: NSPoint?
    private var currentPoint: NSPoint?
    private var isDraggingRegion = false
    private var hoveredDisplayID: CGDirectDisplayID = 0

    init(frame: CGRect, screen: NSScreen, controller: SelectionController) {
        self.screen = screen
        self.controller = controller
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        if controller?.currentIntent == .regionOnly {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    func refreshHover(displayID: CGDirectDisplayID) {
        hoveredDisplayID = displayID
        needsDisplay = true
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        anchor = convert(event.locationInWindow, from: nil)
        currentPoint = anchor
        isDraggingRegion = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard anchor != nil, controller?.currentIntent == .regionOnly else { return } // 仅框选模式响应拖拽
        currentPoint = convert(event.locationInWindow, from: nil)
        let recognition = controller?.currentPurpose == .ocr || controller?.currentPurpose == .qr || controller?.currentPurpose == .translate
        if !isDraggingRegion, let a = anchor, let c = currentPoint,
           Self.distance(a, c) > (recognition ? 2 : 6) {
            isDraggingRegion = true
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let a = anchor else { return }
        let c = convert(event.locationInWindow, from: nil)
        anchor = nil
        currentPoint = nil
        let dragging = isDraggingRegion
        isDraggingRegion = false

        if dragging {
            // 拖拽 → 区域（intersection(bounds)：越界部分钳制在本屏，区域不跨屏）
            let rect = Self.normalized(a, c).intersection(bounds)
            let recognition = controller?.currentPurpose == .ocr || controller?.currentPurpose == .qr || controller?.currentPurpose == .translate
            let minimum: CGFloat = recognition ? 3 : 24
            guard rect.width >= minimum, rect.height >= minimum else {
                Toast.show(title: L("选区过小，请拖动框选更大区域"), detail: nil, level: .screenSaver + 2)
                needsDisplay = true
                return
            }
            // 点→像素换算必须走 CGDisplayMode：CGDisplayPixelsWide 在现代 macOS
            // 上返回逻辑点，除以 frame 宽高恒为 1，会把选区按 1x 尺寸记录下来。
            let (scaleX, scaleY) = DisplayPixelMetrics.scale(screen.displayID)
            let selection = RegionSelection(
                displayID: screen.displayID,
                sckRect: ScreenCoordinate.sckSourceRect(fromAppKitLocalRect: rect, in: screen),
                pixelWidth: max(2, Int((rect.width * scaleX).rounded())),
                pixelHeight: max(2, Int((rect.height * scaleY).rounded())))
            controller?.finish(result: .region(selection))
            return
        }

        // 单击：全屏模式 → 录该屏；截屏模式双击 → 整屏截图；其他框选模式单击无操作
        if controller?.currentIntent == .displayOnly {
            controller?.finish(result: .display(screen.displayID))
        } else if controller?.currentPurpose == .screenshot, event.clickCount >= 2 {
            controller?.finish(result: .display(screen.displayID))
        } else {
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            controller?.finish(result: nil)
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.controlAccentColor

        // 拖拽框选进行中
        if isDraggingRegion, let a = anchor, let c = currentPoint {
            let rect = Self.normalized(a, c).intersection(bounds)
            fillDim(cutout: rect)
            drawBorder(rect, color: accent, lineWidth: 3)
            let pillY = rect.maxY + 24 <= bounds.height - 16
                ? rect.maxY + 24
                : (rect.minY - 24 >= 16 ? rect.minY - 24 : rect.maxY - 24)
            drawPill("\(Int(rect.width)) × \(Int(rect.height))",
                     center: NSPoint(x: rect.midX, y: pillY))
            return
        }

        switch controller?.currentIntent ?? .displayOnly {
        case .displayOnly:
            fillDim(cutout: nil)
            if hoveredDisplayID == screen.displayID {
                drawBorder(bounds.insetBy(dx: 4, dy: 4), color: accent, lineWidth: 8)
            }
            drawPill(L("点击要录制的屏幕，按 Esc 取消"),
                     center: NSPoint(x: bounds.midX, y: bounds.height - 48))
        case .regionOnly:
            fillDim(cutout: nil)
            drawPill(Self.regionHint(for: controller?.currentPurpose ?? .record),
                     center: NSPoint(x: bounds.midX, y: bounds.height - 48))
        }
    }

    private static func regionHint(for purpose: SelectionPurpose) -> String {
        switch purpose {
        case .screenshot: return L("拖拽框选截图区域，双击全屏，按 Esc 取消")
        case .ocr: return L("拖拽框选要识别文字的区域，按 Esc 取消")
        case .qr: return L("拖拽框选二维码或条码区域，按 Esc 取消")
        case .translate: return L("拖拽框选要翻译的区域，按 Esc 取消")
        case .scrolling: return L("拖拽框选滚动截屏区域，按 Esc 取消")
        case .aiImage, .aiOCR: return L("拖拽框选要提问的区域，按 Esc 取消")
        case .record: return L("拖拽框选录制区域（区域不跨屏），按 Esc 取消")
        }
    }

    /// 全屏压暗，cutout 区域镂空不压暗
    private func fillDim(cutout: CGRect?) {
        let mask = NSBezierPath(rect: bounds)
        if let cutout {
            mask.append(NSBezierPath(rect: cutout))
        }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.22).setFill()
        mask.fill()
    }

    private func drawBorder(_ rect: CGRect, color: NSColor, lineWidth: CGFloat) {
        // 单一描边，避免出现“蓝框 + 白框”的双层线
        color.setStroke()
        let path = NSBezierPath(rect: rect)
        path.lineWidth = lineWidth
        path.stroke()
    }

    private func drawPill(_ string: String, center: NSPoint) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let attributed = NSAttributedString(string: string, attributes: attributes)
        let size = attributed.size()
        let pillWidth = size.width + 24
        let pillHeight = size.height + 14
        let rawX = center.x - pillWidth / 2
        let clampedX = min(max(12, rawX), max(12, bounds.width - pillWidth - 12))
        let clampedY = min(max(12, center.y - 10), max(12, bounds.height - pillHeight - 12))
        let pillRect = NSRect(x: clampedX, y: clampedY, width: pillWidth, height: pillHeight)
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: 10, yRadius: 10)
        NSColor.black.withAlphaComponent(0.55).setFill()
        pill.fill()
        attributed.draw(at: NSPoint(x: pillRect.minX + 12, y: pillRect.minY + 7))
    }

    private static func normalized(_ a: NSPoint, _ b: NSPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private static func distance(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }
}
