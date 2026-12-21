import AppKit
import QuartzCore

final class InlineScreenshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class InlineScreenshotView: NSView {
    let canvas: AnnotationCanvas
    private let selectionOverlay: InlineScreenshotSelectionView
    var onSelectionChanged: (() -> Void)?
    var onCancel: (() -> Void)?
    var adjustingSelection = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    var autoSnapEnabled = true {
        didSet {
            hoverOffset = .zero
            refreshSelection()
        }
    }
    var showShortcutTips = true {
        didSet { refreshSelection() }
    }
    private var recognitionSelectionActive = false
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
    var selection: CGRect? {
        guard let rect = canvas.exportRegion else { return nil }
        let a = canvas.viewPoint(rect.origin)
        let b = canvas.viewPoint(CGPoint(x: rect.maxX, y: rect.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private enum Drag { case create(CGPoint), move(CGPoint, CGRect), resize(Int, CGRect) }
    private var drag: Drag?
    var isDraggingSelection: Bool { drag != nil }

    private var currentScreen: NSScreen? {
        window?.screen ?? NSScreen.screens.first { $0.frame.size == bounds.size } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private var hoverCandidate: WindowSnapCandidate? {
        guard let hoverIndex, hoverCandidates.indices.contains(hoverIndex) else { return nil }
        return hoverCandidates[hoverIndex]
    }

    private var hoverRect: CGRect? {
        guard autoSnapEnabled, selection == nil, let candidate = hoverCandidate, let screen = currentScreen else { return nil }
        let base = WindowSnap.localTopLeftRect(for: candidate, screen: screen)
        guard base.width >= 2, base.height >= 2 else { return nil }
        return base.offsetBy(dx: hoverOffset.x, dy: hoverOffset.y).intersection(bounds)
    }

    private var activeHoverRect: CGRect? {
        guard autoSnapEnabled, selection == nil else { return nil }
        return displayedHoverRect ?? hoverRect
    }

    private func refreshHover(at point: CGPoint, preserve: Bool) -> Bool {
        guard let screen = currentScreen else { return false }
        let oldCandidate = hoverCandidate
        let oldRect = hoverRect
        let oldID = oldCandidate?.identity
        let hits = WindowSnap.candidates(on: screen, atLocalTopLeft: point).filter {
            WindowSnap.localTopLeftRect(for: $0, screen: screen).contains(point)
        }
        hoverCandidates = hits
        if preserve, let oldID, let index = hits.firstIndex(where: { $0.identity == oldID }) {
            // 保持当前层级不被后到的 AX 控件顶掉；离开小控件时先退回同一窗口。
            hoverIndex = index
        } else if preserve, let old = oldCandidate,
                  let index = hits.firstIndex(where: { $0.windowID == old.windowID && $0.identity.hasPrefix("win-") }) {
            hoverIndex = index
            hoverOffset = .zero
        } else {
            hoverIndex = hits.isEmpty ? nil : 0
            hoverOffset = .zero
        }
        let changed = oldID != hoverCandidate?.identity || oldRect != hoverRect
        if changed { hoverScrollGate.reset() }
        return changed
    }

    /// 让悬停框通过临界阻尼弹簧平滑滑到新目标，杜绝切换时的瞬移与闪烁。
    private func syncHoverGlide(forceImmediate: Bool = false) {
        guard autoSnapEnabled, selection == nil, let target = hoverRect else {
            stopHoverGlide()
            snapSpring.reset(to: .zero)
            if displayedHoverRect != nil {
                displayedHoverRect = nil
                refreshSelection()
            }
            return
        }
        if Motion.reduceMotion || forceImmediate || displayedHoverRect == nil {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            refreshSelection()
            return
        }
        if let from = displayedHoverRect,
           max(abs(target.minX - from.minX), abs(target.minY - from.minY),
               abs(target.maxX - from.maxX), abs(target.maxY - from.maxY)) < 0.75,
           snapTimer == nil {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            refreshSelection()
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
        refreshSelection()
    }

    private func stepHoverGlide() {
        guard autoSnapEnabled, selection == nil, let target = hoverRect else {
            stopHoverGlide()
            snapSpring.reset(to: .zero)
            displayedHoverRect = nil
            refreshSelection()
            return
        }
        let now = CACurrentMediaTime()
        let dt: CGFloat = lastSnapTick > 0 ? CGFloat(now - lastSnapTick) : (1.0 / 60.0)
        lastSnapTick = now
        let moving = snapSpring.step(toward: target, dt: dt)
        displayedHoverRect = snapSpring.rect
        selectionOverlay.needsDisplay = true
        if !moving {
            stopHoverGlide()
            snapSpring.reset(to: target)
            displayedHoverRect = target
            selectionOverlay.needsDisplay = true
        }
    }

    private func stopHoverGlide() {
        snapTimer?.invalidate()
        snapTimer = nil
        lastSnapTick = 0
    }

    private func cycleHover(delta: Int, at point: CGPoint) {
        guard autoSnapEnabled else { return }
        _ = refreshHover(at: point, preserve: true)
        guard !hoverCandidates.isEmpty else { return }
        let count = hoverCandidates.count
        let current = hoverIndex ?? 0
        hoverIndex = ((current + delta) % count + count) % count
        hoverOffset = .zero
        syncHoverGlide()
    }

    private func nudgeSelection(dx: CGFloat, dy: CGFloat, expand: Bool = false, shrink: Bool = false) -> Bool {
        if let rect = selection {
            if expand || shrink {
                var next = rect
                let minimum: CGFloat = 8
                if expand {
                    // ⌃+方向键：向该方向扩边 1pt（对齐 MSnip）
                    if dx < 0 { next.origin.x -= 1; next.size.width += 1 }
                    if dx > 0 { next.size.width += 1 }
                    if dy < 0 { next.origin.y -= 1; next.size.height += 1 }
                    if dy > 0 { next.size.height += 1 }
                } else {
                    // ⇧+方向键：从该方向收边 1pt，最小保留 8pt
                    if dx < 0, next.width > minimum { next.size.width -= 1 }
                    if dx > 0, next.width > minimum { next.origin.x += 1; next.size.width -= 1 }
                    if dy < 0, next.height > minimum { next.size.height -= 1 }
                    if dy > 0, next.height > minimum { next.origin.y += 1; next.size.height -= 1 }
                }
                setSelection(next.intersection(bounds))
                return true
            }
            let x = min(max(0, rect.minX + dx), max(0, bounds.width - rect.width))
            let y = min(max(0, rect.minY + dy), max(0, bounds.height - rect.height))
            setSelection(CGRect(x: x, y: y, width: rect.width, height: rect.height))
            return true
        }
        guard autoSnapEnabled, let candidate = hoverCandidate, let screen = currentScreen else { return false }
        let base = WindowSnap.localTopLeftRect(for: candidate, screen: screen)
        let x = min(max(-base.minX, hoverOffset.x + dx), max(0, bounds.width - base.maxX))
        let y = min(max(-base.minY, hoverOffset.y + dy), max(0, bounds.height - base.maxY))
        hoverOffset = CGPoint(x: x, y: y)
        syncHoverGlide()
        return true
    }

    /// 按 MSnip 单键工具快捷键前，如果还没有选区则直接采用当前悬停吸附框。
    func acceptHoverSelection() -> Bool {
        if selection != nil { return true }
        guard let rect = hoverRect else { return false }
        setSelection(rect)
        saveCurrentRegion()
        return true
    }

    func snapToWindow() -> Bool {
        let screen = currentScreen
        var candidate = hoverCandidate
        if candidate == nil, let screen {
            candidate = WindowSnap.candidate(atLocalTopLeft: pointerPoint, on: screen)
            if candidate == nil, let rect = selection {
                candidate = WindowSnap.candidate(atLocalTopLeft: CGPoint(x: rect.midX, y: rect.midY), on: screen)
            }
        }
        guard let candidate, let screen else { return false }
        let rect = WindowSnap.localTopLeftRect(for: candidate, screen: screen)
        guard rect.width >= 2, rect.height >= 2 else { return false }
        hoverCandidates = [candidate]
        hoverIndex = 0
        hoverOffset = .zero
        setSelection(rect)
        saveCurrentRegion()
        return true
    }

    func restoreLastRegion() -> Bool {
        guard let screen = currentScreen, let displayID = screen.displayID as CGDirectDisplayID?,
              let saved = WindowSnap.lastRegion(for: displayID, viewSize: bounds.size) else { return false }
        setSelection(saved)
        return true
    }

    private func saveCurrentRegion() {
        guard let screen = currentScreen, let rect = selection else { return }
        WindowSnap.saveLastRegion(rect, for: screen.displayID)
    }

    func toggleAutoSnap() {
        autoSnapEnabled.toggle()
        hoverOffset = .zero
        syncHoverGlide()
        Toast.show(title: autoSnapEnabled ? L("已开启自动识别窗口") : L("已关闭自动识别窗口"),
                   detail: L("仅本次截图生效"), level: WindowPresentation.Levels.captureToast)
    }

    /// 处理选区阶段的快捷键（对齐 MSnip）：
    /// 方向键平移 1pt、⌃+方向键扩边、⇧+方向键收边；F 对齐窗口、U 自动识别、E 上次选区。
    func handleSelectionKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !modifiers.contains(.command), !modifiers.contains(.option) else { return false }
        let expand = modifiers.contains(.control)
        let shrink = modifiers.contains(.shift) && !expand
        let step: CGFloat = 1
        switch event.keyCode {
        case 123: return nudgeSelection(dx: -step, dy: 0, expand: expand, shrink: shrink)
        case 124: return nudgeSelection(dx: step, dy: 0, expand: expand, shrink: shrink)
        case 125: return nudgeSelection(dx: 0, dy: step, expand: expand, shrink: shrink)
        case 126: return nudgeSelection(dx: 0, dy: -step, expand: expand, shrink: shrink)
        default: break
        }
        guard !modifiers.contains(.control) else { return false }
        switch screenshotShortcutKey(for: event) {
        case "u":
            toggleAutoSnap()
            return true
        case "f":
            return snapToWindow()
        case "e":
            return restoreLastRegion()
        default:
            return false
        }
    }

    init(frame: CGRect, image: CGImage) {
        canvas = AnnotationCanvas(frame: CGRect(origin: .zero, size: frame.size))
        selectionOverlay = InlineScreenshotSelectionView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        canvas.baseImage = image
        canvas.usesExportCrop = true
        // 冻结画面本就铺满全屏，禁止缩小到露出四周黑边（放大不受影响）
        canvas.minZoom = 1
        canvas.autoresizingMask = [.width, .height]
        addSubview(canvas)
        selectionOverlay.owner = self
        selectionOverlay.autoresizingMask = [.width, .height]
        addSubview(selectionOverlay)
        NotificationCenter.default.addObserver(self, selector: #selector(windowSnapAXDidChange),
                                               name: WindowSnap.axCandidatesDidChangeNotification, object: nil)
    }

    @objc private func windowSnapAXDidChange() {
        guard window?.isVisible == true else { return }
        if refreshHover(at: pointerPoint, preserve: true) {
            syncHoverGlide()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { stopHoverGlide() }
    }

    func setSelection(_ rect: CGRect?, notify: Bool = true) {
        let clipped = rect?.standardized.intersection(bounds)
        if let clipped, !clipped.isNull, clipped.width >= 2, clipped.height >= 2, let image = canvas.baseImage {
            let a = canvas.imagePoint(clipped.origin)
            let b = canvas.imagePoint(CGPoint(x: clipped.maxX, y: clipped.maxY))
            let pixels = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            canvas.exportRegion = pixels.isNull || pixels.isEmpty ? nil : pixels
        } else { canvas.exportRegion = nil }
        if clipped != nil {
            stopHoverGlide()
            displayedHoverRect = nil
        }
        refreshSelection()
        if notify, selection != nil { onSelectionChanged?() }
    }

    func refreshSelection() {
        selectionOverlay.needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func setRecognitionSelectionActive(_ active: Bool) {
        recognitionSelectionActive = active
        refreshSelection()
    }

    var pixelSelection: CGRect? {
        canvas.exportRegion?.integral
    }

    static func pixelRect(_ rect: CGRect, viewSize: CGSize, imageSize: CGSize) -> CGRect? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let scaled = CGRect(x: rect.minX * imageSize.width / viewSize.width,
                            y: rect.minY * imageSize.height / viewSize.height,
                            width: rect.width * imageSize.width / viewSize.width,
                            height: rect.height * imageSize.height / viewSize.height)
            .integral.intersection(CGRect(origin: .zero, size: imageSize))
        return scaled.isNull || scaled.isEmpty ? nil : scaled
    }

    func renderedSelection() -> CGImage? {
        canvas.finishTextEditing()
        guard pixelSelection != nil else { return nil }
        return canvas.renderedImage()
    }

    private var handles: [CGPoint] {
        guard let r = selection else { return [] }
        return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY),
                CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
    }

    private func handle(at point: CGPoint) -> Int? {
        if let index = handles.firstIndex(where: { abs($0.x - point.x) <= 7 && abs($0.y - point.y) <= 7 }) {
            return index
        }
        guard let selection, selection.insetBy(dx: -7, dy: -7).contains(point) else { return nil }
        if abs(point.x - selection.minX) <= 7 { return 7 }
        if abs(point.x - selection.maxX) <= 7 { return 3 }
        if abs(point.y - selection.minY) <= 7 { return 1 }
        if abs(point.y - selection.maxY) <= 7 { return 5 }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if recognitionSelectionActive {
            return canvas.hitTest(convert(local, to: canvas.superview)) ?? canvas
        }
        if !adjustingSelection, let selection, selection.contains(local), handle(at: local) == nil {
            return canvas.hitTest(convert(local, to: canvas.superview)) ?? canvas
        }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        if adjustingSelection, !recognitionSelectionActive, autoSnapEnabled {
            // 只有吸附目标真的变化时才重绘/启动过渡，同一窗口内移动不再全屏刷帧。
            if refreshHover(at: point, preserve: true) {
                syncHoverGlide()
            }
        } else if !autoSnapEnabled || selection != nil {
            // 仍记录鼠标下的窗口，供 F/W 对齐窗口使用
            _ = refreshHover(at: point, preserve: true)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard adjustingSelection, !recognitionSelectionActive else { super.rightMouseDown(with: event); return }
        onCancel?()
    }

    override func scrollWheel(with event: NSEvent) {
        if adjustingSelection, !recognitionSelectionActive, selection == nil, autoSnapEnabled {
            let point = convert(event.locationInWindow, from: nil)
            pointerPoint = point
            if refreshHover(at: point, preserve: true) { syncHoverGlide() }
            if hoverCandidates.count > 1 {
                if let delta = hoverScrollGate.step(for: event) {
                    cycleHover(delta: delta, at: point)
                }
                return
            }
        }
        canvas.scrollWheel(with: event); refreshSelection()
    }
    override func magnify(with event: NSEvent) { canvas.magnify(with: event); refreshSelection() }

    override func resetCursorRects() {
        super.resetCursorRects()
        addVisibleCursorRect(bounds, cursor: .crosshair)
        if recognitionSelectionActive { return }
        guard let selection else { return }
        let insideCursor: NSCursor
        if adjustingSelection {
            insideCursor = .openHand
        } else {
            insideCursor = canvas.tool == .text ? .iBeam : (canvas.tool == .select ? .arrow : .crosshair)
        }
        addVisibleCursorRect(selection.insetBy(dx: 7, dy: 7), cursor: insideCursor)
        for (index, point) in handles.enumerated() {
            let cursor: NSCursor = [1, 5].contains(index) ? .resizeUpDown : ([3, 7].contains(index) ? .resizeLeftRight : .crosshair)
            addVisibleCursorRect(CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14), cursor: cursor)
        }
    }

    private func addVisibleCursorRect(_ rect: CGRect, cursor: NSCursor) {
        // Insetting a tiny selection or clipping an offscreen handle can produce
        // CGRect.null (infinite origin), which AppKit rejects with an exception.
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return }
        let visible = rect.intersection(bounds)
        guard visible.origin.x.isFinite, visible.origin.y.isFinite,
              visible.width.isFinite, visible.height.isFinite,
              visible.width > 0, visible.height > 0 else { return }
        addCursorRect(visible, cursor: cursor)
    }

    override func mouseDown(with event: NSEvent) {
        canvas.finishTextEditing()
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        // 双击空白处选中整屏：原地标注没有「全屏入口」，整屏只是框选的一种手势。
        if event.clickCount == 2, handle(at: point) == nil,
           selection == nil || !(selection?.contains(point) ?? false) {
            drag = nil
            setSelection(bounds)
            adjustingSelection = true
            window?.makeKey()
            window?.makeFirstResponder(self)
            return
        }
        if let selection, let handle = handle(at: point) {
            drag = .resize(handle, selection)
        } else if let selection, selection.contains(point), adjustingSelection {
            drag = .move(point, selection)
        } else {
            if adjustingSelection, !recognitionSelectionActive, autoSnapEnabled {
                if refreshHover(at: point, preserve: true) { syncHoverGlide() }
            }
            drag = .create(point)
            adjustingSelection = true
        }
        window?.makeFirstResponder(self)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        switch drag {
        case .create(let anchor):
            guard hypot(point.x - anchor.x, point.y - anchor.y) >= 3 else { return }
            setSelection(CGRect(x: min(point.x, anchor.x), y: min(point.y, anchor.y),
                                width: abs(point.x - anchor.x), height: abs(point.y - anchor.y)))
        case .move(let anchor, let rect):
            setSelection(CGRect(x: max(0, min(bounds.width - rect.width, rect.minX + point.x - anchor.x)),
                                y: max(0, min(bounds.height - rect.height, rect.minY + point.y - anchor.y)),
                                width: rect.width, height: rect.height))
        case .resize(let index, let rect):
            var left = rect.minX, right = rect.maxX, top = rect.minY, bottom = rect.maxY
            if [0, 6, 7].contains(index) { left = min(right - 2, max(0, point.x)) }
            if [2, 3, 4].contains(index) { right = max(left + 2, min(bounds.width, point.x)) }
            if [0, 1, 2].contains(index) { top = min(bottom - 2, max(0, point.y)) }
            if [4, 5, 6].contains(index) { bottom = max(top + 2, min(bounds.height, point.y)) }
            setSelection(CGRect(x: left, y: top, width: right - left, height: bottom - top))
        case nil: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointerPoint = point
        let finishedDrag = drag
        mouseDragged(with: event)
        drag = nil
        if case .create(let anchor)? = finishedDrag {
            let moved = hypot(point.x - anchor.x, point.y - anchor.y) >= 3
            if !moved, adjustingSelection, !recognitionSelectionActive, autoSnapEnabled {
                if let rect = hoverRect {
                    setSelection(rect)
                }
            }
        }
        if selection != nil {
            if finishedDrag != nil { saveCurrentRegion() }
            onSelectionChanged?()
        }
    }

    fileprivate func drawSelection() {
        if recognitionSelectionActive {
            guard let selection else { return }
            let border = NSBezierPath(rect: selection)
            border.lineWidth = 1
            border.setLineDash([5, 4], count: 2, phase: 0)
            NSColor.systemBlue.withAlphaComponent(0.72).setStroke()
            border.stroke()
            return
        }
        let dimAlpha: CGFloat = 0.12
        let hovering = selection == nil && adjustingSelection && autoSnapEnabled
        if hovering, let hover = activeHoverRect {
            // 只画一次镂空遮罩：此前悬停分支又叠了一层全屏压暗，导致画面高达 ~70% 变黑。
            let mask = NSBezierPath(rect: bounds)
            mask.appendRect(hover)
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(dimAlpha).setFill()
            mask.fill()
            let border = NSBezierPath(rect: hover)
            border.lineWidth = 1.5
            NSColor.systemBlue.setStroke()
            border.stroke()
            if let candidate = hoverCandidate {
                var labelText = candidate.displayName
                if let pixels = Self.pixelRect(hover, viewSize: bounds.size,
                                               imageSize: canvas.imageSize) {
                    labelText += "  \(Int(pixels.width)) × \(Int(pixels.height))"
                }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: NSColor.white
                ]
                let size = labelText.size(withAttributes: attributes)
                let y = hover.minY - 26 >= 8 ? hover.minY - 26 : min(hover.maxY + 6, bounds.maxY - 25)
                let label = CGRect(x: max(8, min(bounds.maxX - size.width - 20, hover.minX)),
                                   y: y, width: size.width + 12, height: 20)
                NSColor.black.withAlphaComponent(0.68).setFill()
                NSBezierPath(roundedRect: label, xRadius: 5, yRadius: 5).fill()
                labelText.draw(at: CGPoint(x: label.minX + 6, y: label.minY + 3), withAttributes: attributes)
            }
        } else {
            let mask = NSBezierPath(rect: bounds)
            if let selection { mask.appendRect(selection) }
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(dimAlpha).setFill()
            mask.fill()
            if let selection {
                NSColor.systemBlue.setStroke()
                let border = NSBezierPath(rect: selection)
                border.lineWidth = 1.5
                border.stroke()
                for point in handles {
                    let handle = NSBezierPath(ovalIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6))
                    NSColor.white.setFill()
                    handle.fill()
                    handle.stroke()
                }
                if let pixels = pixelSelection {
                    let text = "\(Int(pixels.width)) × \(Int(pixels.height)) px"
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                        .foregroundColor: NSColor.white
                    ]
                    let size = text.size(withAttributes: attributes)
                    let labelY: CGFloat
                    if selection.minY - 27 >= 8 {
                        labelY = selection.minY - 27
                    } else if selection.maxY + 27 <= bounds.maxY - 8 {
                        labelY = selection.maxY + 6
                    } else {
                        labelY = selection.minY + 8
                    }
                    let label = CGRect(x: max(8, min(bounds.maxX - size.width - 20, selection.minX)),
                                       y: labelY,
                                       width: size.width + 12, height: 21)
                    NSColor.black.withAlphaComponent(0.65).setFill()
                    NSBezierPath(roundedRect: label, xRadius: 5, yRadius: 5).fill()
                    text.draw(at: CGPoint(x: label.minX + 6, y: label.minY + 3), withAttributes: attributes)
                }
            } else if hoverRect == nil || !autoSnapEnabled || !adjustingSelection {
                let text = L("单击吸附窗口 · 拖拽框选 · 滚轮切层级 · U 自动识别 · 右键/Esc 取消")
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16, weight: .medium),
                                                                .foregroundColor: NSColor.white]
                let size = text.size(withAttributes: attributes)
                text.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: 40), withAttributes: attributes)
            }
        }
        let coversAlmostEverything = selection.map {
            $0.width > bounds.width * 0.85 && $0.height > bounds.height * 0.8
        } ?? false
        if showShortcutTips, !coversAlmostEverything {
            ScreenshotShortcutTips.draw(in: bounds, flipped: true)
        }
    }
}

/// 物理键码 → 单字母快捷键标记（中文输入法与 Caps Lock 下仍零延迟生效，对齐 MSnip）。
func screenshotShortcutKey(for event: NSEvent) -> String? {
    switch Int(event.keyCode) {
    case 0: return "a"; case 11: return "b"; case 8: return "c"; case 2: return "d"
    case 14: return "e"; case 3: return "f"; case 5: return "g"; case 4: return "h"
    case 34: return "i"; case 38: return "j"; case 40: return "k"; case 37: return "l"
    case 46: return "m"; case 45: return "n"; case 31: return "o"; case 35: return "p"
    case 12: return "q"; case 15: return "r"; case 1: return "s"; case 17: return "t"
    case 32: return "u"; case 9: return "v"; case 13: return "w"; case 7: return "x"
    case 16: return "y"; case 6: return "z"
    case 27: return "-"; case 24: return "="; case 33: return "["
    case 30: return "]"; case 43: return ","; case 47: return "."
    default: return event.charactersIgnoringModifiers?.lowercased()
    }
}

/// 截图画布左下角的快捷键提示卡（原地截图与独立窗口选区共用绘制）。
enum ScreenshotShortcutTips {
    static let rows: [(key: String, desc: String)] = [
        ("C / S / P", L("复制 / 保存 / 贴图")),
        ("T / Y", L("识字 / 翻译")),
        ("R A D W N M", L("矩形 箭头 画笔 文字 序号 马赛克")),
        ("↑↓←→ / ⌃⇧", L("移动或缩放选区 / 调整标注大小")),
        ("F / U / E", L("对齐窗口 / 自动识别 / 上次选区")),
        ("I / O / Z", L("取色 / 放大镜 / 测量")),
        ("H / Q / Esc", L("快捷键提示 / 直接退出 / 逐层退回")),
    ]

    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .bold)
    private static let keyFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
    private static let descFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let tipFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)

    static func size() -> CGSize {
        let padX: CGFloat = 16
        let titleH: CGFloat = 28
        let rowH: CGFloat = 27
        var maxKey: CGFloat = 0
        var maxDesc: CGFloat = 0
        for row in rows {
            maxKey = max(maxKey, ceil((row.key as NSString).size(withAttributes: [.font: keyFont]).width + 14))
            maxDesc = max(maxDesc, ceil((row.desc as NSString).size(withAttributes: [.font: descFont]).width))
        }
        let width = max(240, padX * 2 + maxKey + 12 + maxDesc)
        let height = titleH + 8 + CGFloat(rows.count) * rowH + 10
        return CGSize(width: width, height: height)
    }

    static func draw(in viewBounds: CGRect, flipped: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let card = size()
        let x: CGFloat = 18
        let top: CGFloat = flipped ? viewBounds.height - card.height - 20 : 20
        context.saveGState()
        defer { context.restoreGState() }
        if flipped {
            context.translateBy(x: x, y: top)
        } else {
            // 非翻转视图（AppKit 左下原点）：转换到卡片左上原点
            context.translateBy(x: x, y: top + card.height)
            context.scaleBy(x: 1, y: -1)
        }
        let rect = CGRect(origin: .zero, size: card)
        let background = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        NSColor.black.withAlphaComponent(0.68).setFill()
        background.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        background.lineWidth = 0.75
        background.stroke()

        let padX: CGFloat = 16
        let titleAttr: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92)]
        (L("快捷键操作") as NSString).draw(at: CGPoint(x: padX, y: 8), withAttributes: titleAttr)
        let hideAttr: [NSAttributedString.Key: Any] = [.font: tipFont, .foregroundColor: NSColor.white.withAlphaComponent(0.55)]
        let hide = L("按 H 隐藏")
        let hideSize = (hide as NSString).size(withAttributes: hideAttr)
        (hide as NSString).draw(at: CGPoint(x: rect.width - padX - hideSize.width, y: 10), withAttributes: hideAttr)
        NSColor.white.withAlphaComponent(0.14).setFill()
        NSBezierPath(rect: CGRect(x: padX, y: 28, width: rect.width - padX * 2, height: 1)).fill()

        var indicatorX: CGFloat = padX
        var maxKeyWidth: CGFloat = 0
        for row in rows {
            maxKeyWidth = max(maxKeyWidth, ceil((row.key as NSString).size(withAttributes: [.font: keyFont]).width + 14))
        }
        indicatorX += maxKeyWidth
        let keyAttr: [NSAttributedString.Key: Any] = [.font: keyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.95)]
        let descAttr: [NSAttributedString.Key: Any] = [.font: descFont, .foregroundColor: NSColor.white.withAlphaComponent(0.9)]
        for (index, row) in rows.enumerated() {
            let y = 37 + CGFloat(index) * 27
            let keyWidth = ceil((row.key as NSString).size(withAttributes: [.font: keyFont]).width + 14)
            let capRect = CGRect(x: indicatorX - keyWidth, y: y, width: keyWidth, height: 21)
            let cap = NSBezierPath(roundedRect: capRect, xRadius: 5, yRadius: 5)
            NSColor.white.withAlphaComponent(0.14).setFill()
            cap.fill()
            NSColor.white.withAlphaComponent(0.24).setStroke()
            cap.lineWidth = 0.6
            cap.stroke()
            let keySize = (row.key as NSString).size(withAttributes: [.font: keyFont])
            (row.key as NSString).draw(at: CGPoint(x: capRect.midX - keySize.width / 2, y: capRect.minY + 3),
                                       withAttributes: keyAttr)
            (row.desc as NSString).draw(at: CGPoint(x: indicatorX + 12, y: y + 2), withAttributes: descAttr)
        }
    }
}

private final class InlineScreenshotSelectionView: NSView {
    weak var owner: InlineScreenshotView?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { owner?.drawSelection() }
}
