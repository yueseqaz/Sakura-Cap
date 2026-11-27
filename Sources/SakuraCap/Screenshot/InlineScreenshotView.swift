import AppKit

final class InlineScreenshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class InlineScreenshotView: NSView {
    let canvas: AnnotationCanvas
    private let selectionOverlay: InlineScreenshotSelectionView
    var onSelectionChanged: (() -> Void)?
    var adjustingSelection = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private var recognitionSelectionActive = false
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
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSelection(_ rect: CGRect?, notify: Bool = true) {
        let clipped = rect?.standardized.intersection(bounds)
        if let clipped, !clipped.isNull, clipped.width >= 2, clipped.height >= 2, let image = canvas.baseImage {
            let a = canvas.imagePoint(clipped.origin)
            let b = canvas.imagePoint(CGPoint(x: clipped.maxX, y: clipped.maxY))
            let pixels = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            canvas.exportRegion = pixels.isNull || pixels.isEmpty ? nil : pixels
        } else { canvas.exportRegion = nil }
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

    override func scrollWheel(with event: NSEvent) { canvas.scrollWheel(with: event); refreshSelection() }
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
            drag = .create(point)
            adjustingSelection = true
        }
        window?.makeFirstResponder(self)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        switch drag {
        case .create(let anchor):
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
        mouseDragged(with: event)
        drag = nil
        if selection != nil {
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
        let mask = NSBezierPath(rect: bounds)
        if let selection { mask.appendRect(selection) }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.48).setFill()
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
        } else {
            let text = L("拖动框选区域 · 双击全屏 · Esc 取消")
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18, weight: .medium),
                                                            .foregroundColor: NSColor.white]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: 40), withAttributes: attributes)
        }
    }
}

private final class InlineScreenshotSelectionView: NSView {
    weak var owner: InlineScreenshotView?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { owner?.drawSelection() }
}
