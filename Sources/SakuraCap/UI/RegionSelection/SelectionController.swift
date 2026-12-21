import AppKit
import Combine
import CoreGraphics
import QuartzCore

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
    case recordGIF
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

/// 独立窗口模式下截图选区的单键快捷动作（对齐 MSnip：C 复制 / S 保存 / P 贴图 / T 识字 / Y 翻译）。
enum ScreenshotShortcutAction: Equatable {
    case edit
    case copy
    case save
    case pin
    case ocr
    case translate
}

@MainActor
final class SelectionController: NSObject, ObservableObject {
    static let shared = SelectionController()

    var onPicked: ((SelectionResult) -> Void)?
    var onCancelled: ((SelectionIntent) -> Void)?

    private(set) var currentIntent: SelectionIntent = .displayOnly
    private(set) var currentPurpose: SelectionPurpose = .record
    private(set) var screenshotShortcutAction: ScreenshotShortcutAction = .edit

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
        screenshotShortcutAction = .edit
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
            if event.keyCode == 53 { // Esc：区域截图逐层退回由覆盖层处理，其余用途直接取消
                guard let self else { return nil }
                if self.currentPurpose == .screenshot, self.currentIntent == .regionOnly {
                    return event
                }
                self.finish(result: nil)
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

    fileprivate func setScreenshotShortcutAction(_ action: ScreenshotShortcutAction) {
        screenshotShortcutAction = action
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
            if controller?.currentPurpose == .screenshot,
               controller?.currentIntent == .regionOnly,
               overlayView.clearScreenshotSelectionIfNeeded() {
                return
            }
            controller?.finish(result: nil)
            return
        }
        super.keyDown(with: event)
    }

    func clearScreenshotSelectionIfNeeded() -> Bool {
        overlayView.clearScreenshotSelectionIfNeeded()
    }
}

final class SelectionOverlayView: NSView {
    private let screen: NSScreen
    private weak var controller: SelectionController?

    private var anchor: NSPoint?
    private var currentPoint: NSPoint?
    private var isDraggingRegion = false
    private var hoveredDisplayID: CGDirectDisplayID = 0

    // 区域截图（独立窗口模式）的窗口吸附与可调整选区
    private enum ScreenshotDrag { case create(CGPoint), move(CGPoint, CGRect), resize(Int, CGRect) }
    private var screenshotDrag: ScreenshotDrag?
    private var pendingSelection: CGRect?
    private var autoSnapEnabled = true
    private var showShortcutTips = true
    private var hoverCandidates: [WindowSnapCandidate] = []
    private var hoverIndex: Int?
    private var hoverOffset: CGPoint = .zero
    private var pointerPoint: CGPoint = .zero
    private var hoverTrackingArea: NSTrackingArea?
    private var hoverScrollGate = SnapScrollGate()
    private var displayedHoverRect: CGRect?
    private var snapSpring = SnapSpring()
    private var snapTimer: Timer?
    private var lastSnapTick: CFTimeInterval = 0

    private var isScreenshotRegion: Bool {
        controller?.currentIntent == .regionOnly && controller?.currentPurpose == .screenshot
    }

    init(frame: CGRect, screen: NSScreen, controller: SelectionController) {
        self.screen = screen
        self.controller = controller
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(windowSnapAXDidChange),
                                               name: WindowSnap.axCandidatesDidChangeNotification, object: nil)
    }

    @objc private func windowSnapAXDidChange() {
        guard isScreenshotRegion, controller?.isActive == true, pendingSelection == nil else { return }
        if refreshHover(atAppKit: pointerPoint, preserve: true) {
            syncHoverGlide()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        if controller?.currentIntent == .regionOnly {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    // MARK: - 区域截图：悬停吸附与可调整选区

    private var hoverCandidate: WindowSnapCandidate? {
        guard let hoverIndex, hoverCandidates.indices.contains(hoverIndex) else { return nil }
        return hoverCandidates[hoverIndex]
    }

    private var hoverRect: CGRect? {
        guard autoSnapEnabled, pendingSelection == nil, let candidate = hoverCandidate else { return nil }
        let base = WindowSnap.localAppKitRect(for: candidate, screen: screen)
        guard base.width >= 2, base.height >= 2 else { return nil }
        return base.offsetBy(dx: hoverOffset.x, dy: -hoverOffset.y).intersection(bounds)
    }

    private var activeHoverRect: CGRect? {
        guard autoSnapEnabled, pendingSelection == nil else { return nil }
        return displayedHoverRect ?? hoverRect
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { stopHoverGlide() }
    }

    /// 悬停框用临界阻尼弹簧平滑滑到新目标，切换层级/窗口时保持速度连续。
    private func syncHoverGlide(forceImmediate: Bool = false) {
        guard autoSnapEnabled, pendingSelection == nil, let target = hoverRect else {
            stopHoverGlide()
            snapSpring.reset(to: .zero)
            if displayedHoverRect != nil {
                displayedHoverRect = nil
                needsDisplay = true
            }
            return
        }
        if Motion.reduceMotion || forceImmediate || displayedHoverRect == nil {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            needsDisplay = true
            return
        }
        if let from = displayedHoverRect,
           max(abs(target.minX - from.minX), abs(target.minY - from.minY),
               abs(target.maxX - from.maxX), abs(target.maxY - from.maxY)) < 0.75,
           snapTimer == nil {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            needsDisplay = true
            return
        }
        if snapTimer == nil {
            let from = displayedHoverRect ?? target
            snapSpring.reset(to: from)
            displayedHoverRect = from
            lastSnapTick = 0
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
                Task { @MainActor in
                    guard let self else { t.invalidate(); return }
                    self.stepHoverGlide()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            snapTimer = timer
        }
        needsDisplay = true
    }

    private func stepHoverGlide() {
        guard autoSnapEnabled, pendingSelection == nil, let target = hoverRect else {
            stopHoverGlide()
            snapSpring.reset(to: .zero)
            displayedHoverRect = nil
            needsDisplay = true
            return
        }
        let now = CACurrentMediaTime()
        let dt: CGFloat = lastSnapTick > 0 ? CGFloat(now - lastSnapTick) : (1.0 / 60.0)
        lastSnapTick = now
        let moving = snapSpring.step(toward: target, dt: dt)
        displayedHoverRect = snapSpring.rect
        needsDisplay = true
        if !moving {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            needsDisplay = true
        }
    }

    private func stopHoverGlide() {
        snapTimer?.invalidate()
        snapTimer = nil
        lastSnapTick = 0
    }

    private func topLeftPoint(fromAppKit point: CGPoint) -> CGPoint {
        WindowSnap.localTopLeftPoint(fromAppKit: point, screen: screen)
    }

    private func candidateRect(atAppKit point: CGPoint) -> CGRect? {
        let localTopLeft = topLeftPoint(fromAppKit: point)
        guard let candidate = WindowSnap.candidates(on: screen, atLocalTopLeft: localTopLeft).first(where: {
            WindowSnap.localTopLeftRect(for: $0, screen: screen).contains(localTopLeft)
        }) else { return nil }
        let rect = WindowSnap.localAppKitRect(for: candidate, screen: screen).intersection(bounds)
        return rect.width >= 2 && rect.height >= 2 ? rect : nil
    }

    @discardableResult
    private func refreshHover(atAppKit point: CGPoint, preserve: Bool) -> Bool {
        let oldCandidate = hoverCandidate
        let oldRect = hoverRect
        let oldOffset = hoverOffset
        let localTopLeft = topLeftPoint(fromAppKit: point)
        let hits = WindowSnap.candidates(on: screen, atLocalTopLeft: localTopLeft).filter {
            WindowSnap.localTopLeftRect(for: $0, screen: screen).contains(localTopLeft)
        }
        hoverCandidates = hits
        if preserve, let old = oldCandidate {
            if let index = hits.firstIndex(where: { $0.identity == old.identity }) {
                // 保持当前层级（默认窗口层），不被后到的 AX 控件强行顶掉
                hoverIndex = index
            } else if let index = hits.firstIndex(where: { $0.windowID == old.windowID && $0.identity.hasPrefix("win-") }) {
                // 离开小控件后先退回同一窗口，不跨窗乱跳
                hoverIndex = index
                hoverOffset = .zero
            } else {
                hoverIndex = hits.isEmpty ? nil : 0
                hoverOffset = .zero
            }
        } else {
            hoverIndex = hits.isEmpty ? nil : 0
            hoverOffset = .zero
        }
        let changed = oldCandidate?.identity != hoverCandidate?.identity
            || oldRect != hoverRect
            || oldOffset != hoverOffset
        if changed { hoverScrollGate.reset() }
        return changed
    }

    private func cycleHover(delta: Int, atAppKit point: CGPoint) {
        guard autoSnapEnabled else { return }
        refreshHover(atAppKit: point, preserve: true)
        guard !hoverCandidates.isEmpty else { return }
        let count = hoverCandidates.count
        hoverIndex = (((hoverIndex ?? 0) + delta) % count + count) % count
        hoverOffset = .zero
        syncHoverGlide()
    }

    private func saveScreenshotRegion(_ rect: CGRect) {
        guard rect.width >= 2, rect.height >= 2 else { return }
        WindowSnap.saveLastRegion(WindowSnap.localTopLeftRect(fromAppKit: rect, screen: screen),
                                  for: screen.displayID)
    }

    private func finishScreenshotRegion(_ rect: CGRect) {
        let clipped = rect.intersection(bounds)
        guard clipped.width >= 8, clipped.height >= 8 else {
            Toast.show(title: L("选区过小，请拖动框选更大区域"), detail: nil, level: .screenSaver + 2)
            needsDisplay = true
            return
        }
        saveScreenshotRegion(clipped)
        let (scaleX, scaleY) = DisplayPixelMetrics.scale(screen.displayID)
        let selection = RegionSelection(
            displayID: screen.displayID,
            sckRect: ScreenCoordinate.sckSourceRect(fromAppKitLocalRect: clipped, in: screen),
            pixelWidth: max(2, Int((clipped.width * scaleX).rounded())),
            pixelHeight: max(2, Int((clipped.height * scaleY).rounded())))
        controller?.finish(result: .region(selection))
    }

    private func confirmPendingScreenshot() {
        if let pendingSelection {
            finishScreenshotRegion(pendingSelection)
            return
        }
        if autoSnapEnabled, let rect = hoverRect ?? candidateRect(atAppKit: pointerPoint) {
            finishScreenshotRegion(rect)
        } else {
            controller?.finish(result: .display(screen.displayID))
        }
    }

    private func handlePoints(for rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.midX, y: rect.maxY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.midY),
         CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.midX, y: rect.minY),
         CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.minX, y: rect.midY)]
    }

    private func handleIndex(at point: CGPoint, for rect: CGRect) -> Int? {
        if let index = handlePoints(for: rect).firstIndex(where: { abs($0.x - point.x) <= 7 && abs($0.y - point.y) <= 7 }) {
            return index
        }
        guard rect.insetBy(dx: -7, dy: -7).contains(point) else { return nil }
        if abs(point.x - rect.minX) <= 7 { return 7 }
        if abs(point.x - rect.maxX) <= 7 { return 3 }
        if abs(point.y - rect.maxY) <= 7 { return 1 }
        if abs(point.y - rect.minY) <= 7 { return 5 }
        return nil
    }

    private func nudgeScreenshot(dx: CGFloat, dy: CGFloat) -> Bool {
        if let rect = pendingSelection {
            let x = min(max(0, rect.minX + dx), max(0, bounds.width - rect.width))
            let y = min(max(0, rect.minY + dy), max(0, bounds.height - rect.height))
            pendingSelection = CGRect(x: x, y: y, width: rect.width, height: rect.height)
            needsDisplay = true
            return true
        }
        guard autoSnapEnabled, let candidate = hoverCandidate else { return false }
        let base = WindowSnap.localTopLeftRect(for: candidate, screen: screen)
        // AppKit dy 向上为正，左上原点方向相反
        let dxTop = dx, dyTop = -dy
        let x = min(max(-base.minX, hoverOffset.x + dxTop), max(0, bounds.width - base.maxX))
        let y = min(max(-base.minY, hoverOffset.y + dyTop), max(0, bounds.height - base.maxY))
        hoverOffset = CGPoint(x: x, y: y)
        syncHoverGlide()
        return true
    }

    private func snapScreenshotToWindow() -> Bool {
        var candidate = hoverCandidate
        if candidate == nil {
            let local = topLeftPoint(fromAppKit: pointerPoint)
            candidate = WindowSnap.candidates(on: screen, atLocalTopLeft: local).first {
                WindowSnap.localTopLeftRect(for: $0, screen: screen).contains(local)
            }
        }
        if candidate == nil, let selection = pendingSelection {
            let mid = CGPoint(x: selection.midX, y: screen.frame.height - selection.midY)
            candidate = WindowSnap.candidates(on: screen, atLocalTopLeft: mid).first {
                WindowSnap.localTopLeftRect(for: $0, screen: screen).contains(mid)
            }
        }
        guard let candidate else { return false }
        let rect = WindowSnap.localAppKitRect(for: candidate, screen: screen).intersection(bounds)
        guard rect.width >= 2, rect.height >= 2 else { return false }
        hoverCandidates = [candidate]
        hoverIndex = 0
        hoverOffset = .zero
        stopHoverGlide()
        displayedHoverRect = nil
        pendingSelection = rect
        needsDisplay = true
        return true
    }

    private func restoreLastScreenshotRegion() -> Bool {
        guard let saved = WindowSnap.lastRegion(for: screen.displayID, viewSize: bounds.size) else { return false }
        stopHoverGlide()
        displayedHoverRect = nil
        pendingSelection = WindowSnap.localAppKitRect(fromLocalTopLeft: saved, screen: screen).intersection(bounds)
        needsDisplay = true
        return true
    }

    private func toggleAutoSnap() {
        autoSnapEnabled.toggle()
        hoverOffset = .zero
        syncHoverGlide()
        Toast.show(title: autoSnapEnabled ? L("已开启自动识别窗口") : L("已关闭自动识别窗口"),
                   detail: L("仅本次截图生效"), level: WindowPresentation.Levels.captureToast)
    }

    /// Esc / 右键逐层退回：先清掉已框选的区域，再退出截图（对齐 MSnip）。
    func clearScreenshotSelectionIfNeeded() -> Bool {
        guard pendingSelection != nil else { return false }
        pendingSelection = nil
        screenshotDrag = nil
        if autoSnapEnabled { _ = refreshHover(atAppKit: pointerPoint, preserve: true) }
        syncHoverGlide()
        needsDisplay = true
        return true
    }

    private func commitScreenshotShortcut(_ action: ScreenshotShortcutAction) -> Bool {
        guard pendingSelection != nil || hoverRect != nil || candidateRect(atAppKit: pointerPoint) != nil else {
            return false
        }
        controller?.setScreenshotShortcutAction(action)
        confirmPendingScreenshot()
        return true
    }

    private func resizeScreenshotSelection(keyCode: UInt16, expand: Bool) -> Bool {
        guard let rect = pendingSelection else { return false }
        let top = WindowSnap.localTopLeftRect(fromAppKit: rect, screen: screen)
        var next = top
        let minimum: CGFloat = 8
        switch keyCode {
        case 123:
            if expand { next.origin.x -= 1; next.size.width += 1 }
            else if next.width > minimum { next.size.width -= 1 }
        case 124:
            if expand { next.size.width += 1 }
            else if next.width > minimum { next.origin.x += 1; next.size.width -= 1 }
        case 126:
            if expand { next.origin.y -= 1; next.size.height += 1 }
            else if next.height > minimum { next.size.height -= 1 }
        case 125:
            if expand { next.size.height += 1 }
            else if next.height > minimum { next.origin.y += 1; next.size.height -= 1 }
        default: return false
        }
        let converted = WindowSnap.localAppKitRect(fromLocalTopLeft: next, screen: screen).intersection(bounds)
        guard converted.width >= 2, converted.height >= 2 else { return true }
        pendingSelection = converted
        needsDisplay = true
        return true
    }

    private func handleScreenshotKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            if !clearScreenshotSelectionIfNeeded() { controller?.finish(result: nil) }
            return true
        }
        guard !modifiers.contains(.command), !modifiers.contains(.option) else { return false }
        let expand = modifiers.contains(.control)
        let shrink = modifiers.contains(.shift) && !expand
        switch event.keyCode {
        case 123, 124, 125, 126:
            if pendingSelection != nil, expand || shrink {
                return resizeScreenshotSelection(keyCode: event.keyCode, expand: expand)
            }
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 123: return nudgeScreenshot(dx: -step, dy: 0)
            case 124: return nudgeScreenshot(dx: step, dy: 0)
            case 125: return nudgeScreenshot(dx: 0, dy: -step)
            case 126: return nudgeScreenshot(dx: 0, dy: step)
            default: break
            }
        case 36, 76:
            confirmPendingScreenshot()
            return true
        default: break
        }
        guard !modifiers.contains(.control), let key = screenshotShortcutKey(for: event) else { return false }
        switch key {
        case "u":
            toggleAutoSnap()
            return true
        case "f", "w":
            return snapScreenshotToWindow()
        case "e":
            return restoreLastScreenshotRegion()
        case "h":
            showShortcutTips.toggle()
            needsDisplay = true
            return true
        case "q":
            controller?.finish(result: nil)
            return true
        case "c":
            return commitScreenshotShortcut(.copy)
        case "s":
            return commitScreenshotShortcut(.save)
        case "p":
            return commitScreenshotShortcut(.pin)
        case "t":
            return commitScreenshotShortcut(.ocr)
        case "y":
            return commitScreenshotShortcut(.translate)
        default:
            return false
        }
    }

    private func screenshotMouseDown(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        window?.makeFirstResponder(self)
        if event.clickCount >= 2 {
            if let selection = pendingSelection, selection.contains(point) {
                finishScreenshotRegion(selection)
            } else {
                controller?.finish(result: .display(screen.displayID))
            }
            return
        }
        if let selection = pendingSelection, let handle = handleIndex(at: point, for: selection) {
            screenshotDrag = .resize(handle, selection)
            return
        }
        if let selection = pendingSelection, selection.contains(point) {
            screenshotDrag = .move(point, selection)
            return
        }
        if autoSnapEnabled, refreshHover(atAppKit: point, preserve: true) { syncHoverGlide() }
        screenshotDrag = .create(point)
    }

    private func screenshotDragUpdated(to point: CGPoint) {
        pointerPoint = point
        switch screenshotDrag {
        case .create(let anchor):
            let rect = CGRect(x: min(point.x, anchor.x), y: min(point.y, anchor.y),
                              width: abs(point.x - anchor.x), height: abs(point.y - anchor.y)).intersection(bounds)
            guard max(rect.width, rect.height) >= 3 else { return }
            pendingSelection = rect
        case .move(let anchor, let rect):
            pendingSelection = CGRect(x: max(0, min(bounds.width - rect.width, rect.minX + point.x - anchor.x)),
                                      y: max(0, min(bounds.height - rect.height, rect.minY + point.y - anchor.y)),
                                      width: rect.width, height: rect.height)
        case .resize(let index, let rect):
            var left = rect.minX, right = rect.maxX, bottom = rect.minY, top = rect.maxY
            if [0, 6, 7].contains(index) { left = min(right - 2, max(0, point.x)) }
            if [2, 3, 4].contains(index) { right = max(left + 2, min(bounds.width, point.x)) }
            if [0, 1, 2].contains(index) { top = max(bottom + 2, min(bounds.height, point.y)) }
            if [4, 5, 6].contains(index) { bottom = min(top - 2, max(0, point.y)) }
            pendingSelection = CGRect(x: left, y: bottom, width: right - left, height: max(2, top - bottom))
        case nil:
            break
        }
        if pendingSelection != nil {
            stopHoverGlide()
            displayedHoverRect = nil
        }
        needsDisplay = true
    }

    private func screenshotMouseUp(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        let finished = screenshotDrag
        screenshotDragUpdated(to: point)
        screenshotDrag = nil
        if case .create(let anchor)? = finished {
            let moved = hypot(point.x - anchor.x, point.y - anchor.y) >= 3
            if !moved, autoSnapEnabled {
                if let rect = hoverRect ?? candidateRect(atAppKit: point) {
                    pendingSelection = rect
                }
            }
        }
        if pendingSelection != nil {
            stopHoverGlide()
            displayedHoverRect = nil
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard isScreenshotRegion else { return }
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        // 只有吸附目标真正变化时才重绘整屏遮罩，鼠标在同一窗口内移动不再全屏刷帧闪烁
        if refreshHover(atAppKit: point, preserve: true) {
            syncHoverGlide()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard isScreenshotRegion, pendingSelection == nil, autoSnapEnabled else {
            super.scrollWheel(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        if refreshHover(atAppKit: point, preserve: true) { syncHoverGlide() }
        guard hoverCandidates.count > 1 else { super.scrollWheel(with: event); return }
        guard let delta = hoverScrollGate.step(for: event) else { return }
        cycleHover(delta: delta, atAppKit: point)
    }

    override func rightMouseDown(with event: NSEvent) {
        if isScreenshotRegion {
            if clearScreenshotSelectionIfNeeded() { return }
            controller?.finish(result: nil)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    func refreshHover(displayID: CGDirectDisplayID) {
        hoveredDisplayID = displayID
        needsDisplay = true
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        if isScreenshotRegion {
            screenshotMouseDown(event)
            return
        }
        anchor = convert(event.locationInWindow, from: nil)
        currentPoint = anchor
        isDraggingRegion = false
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if isScreenshotRegion {
            screenshotDragUpdated(to: convert(event.locationInWindow, from: nil))
            return
        }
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
        if isScreenshotRegion {
            screenshotMouseUp(event)
            return
        }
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
        if isScreenshotRegion {
            if handleScreenshotKey(event) { return }
        }
        if event.keyCode == 53 {
            controller?.finish(result: nil)
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        if isScreenshotRegion {
            drawScreenshotOverlay()
            return
        }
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
        case .recordGIF: return L("拖拽框选 GIF 录制区域（区域不跨屏），按 Esc 取消")
        }
    }

    // MARK: - 区域截图绘制

    private func drawScreenshotOverlay() {
        let accent = NSColor.controlAccentColor
        let active = pendingSelection ?? activeHoverRect ?? hoverRect
        fillDim(cutout: active)
        if let selection = pendingSelection {
            drawBorder(selection, color: accent, lineWidth: 2.5)
            for point in handlePoints(for: selection) {
                let handle = NSBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
                NSColor.white.setFill()
                handle.fill()
                accent.setStroke()
                handle.lineWidth = 1.5
                handle.stroke()
            }
            let pillY = selection.maxY + 24 <= bounds.height - 16
                ? selection.maxY + 24
                : (selection.minY - 24 >= 16 ? selection.minY - 24 : selection.maxY - 24)
            drawPill("\(Int(selection.width)) × \(Int(selection.height))",
                     center: NSPoint(x: selection.midX, y: pillY))
            drawPill(L("↩ 编辑 · C 复制 · S 保存 · T 识字 · Y 翻译 · F 对齐窗口 · U 自动识别 · E 上次选区 · H 快捷键"),
                     center: NSPoint(x: bounds.midX, y: bounds.height - 48))
        } else if let hover = activeHoverRect ?? hoverRect, let candidate = hoverCandidate {
            drawBorder(hover, color: accent, lineWidth: 2.5)
            var label = candidate.displayName
            label += "  \(Int(hover.width)) × \(Int(hover.height))"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let size = (label as NSString).size(withAttributes: attributes)
            let rawY = hover.maxY + 24 <= bounds.height - 16 ? hover.maxY + 24 : hover.minY - 24
            let labelRect = CGRect(x: max(12, min(bounds.width - size.width - 24, hover.minX)),
                                   y: min(max(12, rawY), bounds.height - 28),
                                   width: size.width + 16, height: 24)
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: labelRect, xRadius: 6, yRadius: 6).fill()
            (label as NSString).draw(at: NSPoint(x: labelRect.minX + 8, y: labelRect.minY + 4),
                                     withAttributes: attributes)
            drawPill(L("单击/拖拽框选 · 滚轮切层级 · 方向键微调 · U 自动识别 · F 对齐窗口 · 右键/Esc 取消"),
                     center: NSPoint(x: bounds.midX, y: bounds.height - 48))
        } else {
            drawPill(L("拖拽框选截图区域 · 双击全屏 · 滚轮切层级 · U 自动识别 · 右键/Esc 取消"),
                     center: NSPoint(x: bounds.midX, y: bounds.height - 48))
        }
        let coversAlmostEverything = pendingSelection.map {
            $0.width > bounds.width * 0.85 && $0.height > bounds.height * 0.8
        } ?? false
        if showShortcutTips, !coversAlmostEverything {
            ScreenshotShortcutTips.draw(in: bounds, flipped: false)
        }
    }

    /// 全屏压暗，cutout 区域镂空不压暗
    private func fillDim(cutout: CGRect?) {
        let mask = NSBezierPath(rect: bounds)
        if let cutout {
            mask.append(NSBezierPath(rect: cutout))
        }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.12).setFill()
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
