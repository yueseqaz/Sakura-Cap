// [INPUT]: 依赖 AppKit、标注值模型与文字水印渲染。
// [OUTPUT]: 提供共享画布、坐标、选中状态与撤销快照。
// [POS]: 图片、桌面和视频标注的画布入口，连接交互与绘制扩展。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// 通用标注画布：可带底图（图片编辑）或不带（直播覆盖层）。
/// 支持 画笔/箭头/矩形/文字/序号/马赛克/裁剪，以及撤销、重做。
final class AnnotationCanvas: NSView, NSTextFieldDelegate {
    var tool: AnnotationTool = .select {
        didSet {
            // A direct toolbar switch should keep the requested tool. Text
            // commits triggered by focus loss switch back to selection below.
            commitActiveField(switchToSelection: false)
            // 切换到绘制工具时清掉选中，避免下一个图形先被当成“编辑旧标注”
            if tool != .select {
                endWatermarkEditing()
                selectedIndex = nil
                // A toolbar switch is an explicit new action, so it should
                // not consume its first click as text-selection confirmation.
                awaitingTextSelectionClick = false
            }
            cancelTransient()
            needsDisplay = true
        }
    }
    var colorEditing = false
    var colorEditHasSnapshot = false
    var color: NSColor = .systemRed
    var mosaicStyle: MosaicStyle = .pixelate
    var mosaicStrength: CGFloat = 4
    var lineWidth: CGFloat = 4
    var shapeFilled: Bool = false
    var arrowStyle: ArrowStyle = .arrow
    var textFontSize: CGFloat = 28
    /// 字号滑块的撤销合并窗口：一次拖动只记一条撤销
    var lastTextSizeEdit: Date = .distantPast
    /// 序号圆牌直径（源图像素）。滑杆连续调节，旧标注按 36 兜底。
    var numberSize: CGFloat = 40
    var lastNumberSizeEdit: Date = .distantPast
    var measurementScale: CGFloat = 1
    /// 源图像素 / 屏幕逻辑点的比例，用于把裁剪结果折算成逻辑尺寸（OCR 展示策略等）。
    var pointScale: CGFloat = 1
    var allowCrop = true
    var allowsImageNavigation = true
    // In-place captures keep the frozen desktop and its coordinates intact when cropping.
    var usesExportCrop = false
    var exportRegion: CGRect?
    /// Video annotation uses this canvas over an AVPlayer frame, so the frame
    /// supplies dimensions and mosaic samples without being painted twice.
    var showsBaseImage = true

    /// 底图（图片编辑时提供；直播覆盖层为 nil）
    var baseImage: CGImage? {
        didSet {
            if oldValue?.width != baseImage?.width || oldValue?.height != baseImage?.height {
                zoom = 1
                panOffset = .zero
            }
            measureSampler = nil
            if isMeasuring, let baseImage {
                measureSampler = PixelSampler(cgImage: baseImage)
            }
            needsDisplay = true
        }
    }
    /// 直播覆盖层用：截取某区域「本窗口之下」的画面，供马赛克取样
    var captureSource: ((CGRect) -> CGImage?)?
    /// Optional watermark rendered above the base image and below drawing annotations.
    var watermark: WatermarkConfiguration? {
        didSet {
            needsDisplay = true
        }
    }

    /// 变更回调（用于刷新撤销/重做按钮状态、编辑器脏标记）
    var onChange: (() -> Void)?
    var onMeasurementCompleted: (() -> Void)?

    var annotations: [Annotation] = []
    var current: Annotation?
    struct Snapshot {
        let baseImage: CGImage?
        let annotations: [Annotation]
        let watermark: WatermarkConfiguration?
        let exportRegion: CGRect?
        let restoresExportRegion: Bool
    }
    var undoStack: [Snapshot] = []
    var redoStack: [Snapshot] = []
    var activeField: NSTextField?
    var pendingTextPoint: CGPoint = .zero
    var awaitingTextSelectionClick = false
    private(set) var cropRect: CGRect? // 图片坐标
    var cropAnchor: CGPoint?

    // 一次性识别框选（图片坐标）
    enum RecognitionAction: Int { case ocr, barcode, translate }
    var onRecognitionSelection: ((RecognitionAction, CGRect) -> Void)?
    private(set) var recognitionAction: RecognitionAction?
    var ocrRect: CGRect?
    var ocrAnchor: CGPoint?

    // 吸管 / 测量（一次性）
    var onColorPicked: ((NSColor) -> Void)?
    private(set) var isPickingColor = false
    var isMeasuring = false
    var measureStart: CGPoint?
    var measureEnd: CGPoint?
    enum MeasureDrag { case start, end }
    var measureDrag: MeasureDrag?
    var measureHoverPoint: CGPoint?
    var measureCaliper: PixelCaliperResult?
    var measureSampler: PixelSampler?
    var measurePressPoint: CGPoint?
    var measurePressMoved = false
    var hasMeasurement: Bool { measureStart != nil }
    var hoverColor: NSColor?
    var hoverPoint: CGPoint?

    // 选中/编辑
    var selectedIndex: Int?
    var dragState: DragState = .none
    var dragLast: CGPoint = .zero
    struct TextResizeStart {
        let index: Int
        let handle: Int
        let rect: CGRect
        let fontSize: CGFloat
        let textWidth: CGFloat
    }
    var textResizeStart: TextResizeStart?
    var panning = false
    var panStartView: CGPoint = .zero
    var panStartOffset: CGPoint = .zero
    enum DragState: Equatable { case none, move, handle(Int) }
    enum WatermarkDrag { case move }
    private(set) var watermarkEditing = false
    var watermarkDrag: WatermarkDrag?
    var watermarkDragOffset: CGPoint = .zero

    let ciContext = CIContext(options: [.cacheIntermediates: false])

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var selectedAnnotation: Annotation? {
        guard let selectedIndex else { return nil }
        return annotations[safe: selectedIndex]
    }

    var currentTextFontSize: CGFloat {
        if let selected = selectedAnnotation, selected.tool == .text {
            return min(112, selected.fontSize ?? selected.lineWidth * 7)
        }
        return min(112, textFontSize)
    }

    static let textFontSizes: [CGFloat] = [12, 16, 20, 24, 28, 32, 40, 48, 56, 64, 72,
                                            84, 96, 112]

    static let textFontSizePresets: [CGFloat] = [20, 36, 64]
    static let numberSizePresets: [CGFloat] = [28, 48, 76]
    static let numberSizeRange: ClosedRange<CGFloat> = 20...140

    var currentNumberSize: CGFloat {
        let raw: CGFloat
        if let selected = selectedAnnotation, selected.tool == .number {
            raw = selected.numberSize ?? 36
        } else {
            raw = numberSize
        }
        return min(Self.numberSizeRange.upperBound, max(Self.numberSizeRange.lowerBound, raw))
    }

    var currentArrowStyle: ArrowStyle {
        if let selected = selectedAnnotation, selected.tool == .arrow {
            return selected.arrowStyle
        }
        return arrowStyle
    }

    /// 当前应显示的马赛克程度：选中的马赛克优先，否则用工具默认值
    var currentMosaicStrength: CGFloat {
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].tool == .mosaic {
            return annotations[index].mosaicStrength
        }
        return mosaicStrength
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        if recognitionAction != nil || isPickingColor || isMeasuring || measureStart != nil { addCursorRect(bounds, cursor: .crosshair) }
    }

    override func cancelOperation(_ sender: Any?) { cancelTransient() }

    override func keyDown(with event: NSEvent) {
        // 53 = Esc
        if event.keyCode == 53 {
            if watermarkEditing {
                endWatermarkEditing()
                return
            }
            if recognitionAction != nil || isPickingColor || isMeasuring || measureStart != nil {
                cancelTransient()
                return
            }
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if modifiers.contains(.shift) { redo() } else { undo() }
            return
        }
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "y" {
            redo()
            return
        }
        super.keyDown(with: event)
    }

    func cancelTransient() {
        endRecognitionSelection()
        endColorPick()
        endMeasure()
    }

    // MARK: 识别框选

    func beginRecognitionSelection(_ action: RecognitionAction) {
        leaveMagnifierMode()
        cancelTransient()
        recognitionAction = action
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func endRecognitionSelection() {
        guard recognitionAction != nil || ocrRect != nil else { return }
        recognitionAction = nil
        ocrRect = nil
        ocrAnchor = nil
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    // MARK: 吸管 / 测量

    func beginColorPick() {
        leaveMagnifierMode()
        cancelTransient()
        isPickingColor = true
        window?.acceptsMouseMovedEvents = true
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func endColorPick() {
        guard isPickingColor || hoverPoint != nil else { return }
        isPickingColor = false
        hoverColor = nil
        hoverPoint = nil
        window?.acceptsMouseMovedEvents = false
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    func beginMeasure() {
        leaveMagnifierMode()
        cancelTransient()
        isMeasuring = true
        measureStart = nil
        measureEnd = nil
        measureHoverPoint = nil
        measureCaliper = nil
        measurePressPoint = nil
        measurePressMoved = false
        measureSampler = baseImage.flatMap { PixelSampler(cgImage: $0) }
        window?.acceptsMouseMovedEvents = true
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    /// Utility modes take over the canvas, so the magnifier must not remain
    /// visually selected while color picking, measuring, or selecting OCR.
    func leaveMagnifierMode() {
        if tool == .magnifier { tool = .select }
    }

    func endMeasure() {
        guard isMeasuring || measureStart != nil || measureCaliper != nil else { return }
        isMeasuring = false
        measureStart = nil
        measureEnd = nil
        measureDrag = nil
        measureHoverPoint = nil
        measureCaliper = nil
        measurePressPoint = nil
        measurePressMoved = false
        measureSampler = nil
        window?.acceptsMouseMovedEvents = false
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    /// 当前物理像素与 CSS 逻辑像素的换算比例（Retina 下 2x 截图时 CSS 值减半）。
    var measurementCSSScale: CGFloat {
        if pointScale > 1.01 { return pointScale }
        return max(measurementScale, 1)
    }

    /// 读取底图某点的像素颜色（图片坐标）
    func colorAt(imagePoint point: CGPoint) -> NSColor? {
        guard let baseImage else { return nil }
        let x = Int(point.x.rounded(.down)), y = Int(point.y.rounded(.down))
        guard x >= 0, y >= 0, x < baseImage.width, y < baseImage.height else { return nil }
        let rep = NSBitmapImageRep(cgImage: baseImage)
        return rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
    }

    // MARK: 坐标换算（图片像素 ↔ 视图）

    /// 缩放倍数（1 = 适应窗口）；滚轮/按钮调整
    var zoom: CGFloat = 1
    /// 缩放下限。原地标注的画布就是整屏冻结图，缩到比窗口还小会露出黑边，故钳到 1
    var minZoom: CGFloat = 0.2
    var panOffset: CGPoint = .zero

    var imageSize: CGSize {
        if let baseImage { return CGSize(width: baseImage.width, height: baseImage.height) }
        return bounds.size
    }

    var textBounds: CGRect {
        // Keep text layout independent from the live crop rectangle. Resizing
        // a selection must not reflow or hide characters that are already on
        // the canvas; export cropping clips the final bitmap afterward.
        CGRect(origin: .zero, size: imageSize)
    }

    private var fitScale: CGFloat {
        let size = imageSize
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        // Never enlarge a small region screenshot in the editor. It is a
        // preview choice only; export remains at the source pixel dimensions.
        return min(1, min(bounds.width / size.width, bounds.height / size.height))
    }

    var displayScale: CGFloat { fitScale * zoom }

    private var baseDisplayOrigin: CGPoint {
        let size = imageSize
        let scale = displayScale
        return CGPoint(x: (bounds.width - size.width * scale) / 2,
                       y: (bounds.height - size.height * scale) / 2)
    }

    var displayOrigin: CGPoint {
        CGPoint(x: baseDisplayOrigin.x + panOffset.x, y: baseDisplayOrigin.y + panOffset.y)
    }

    func zoomIn() { zoomBy(1.25) }
    func zoomOut() { zoomBy(0.8) }
    func resetZoom() {
        finishTextEditing()
        zoom = 1
        panOffset = .zero
        needsDisplay = true
        onChange?()
    }

    private func zoomBy(_ factor: CGFloat) {
        zoom(at: CGPoint(x: bounds.midX, y: bounds.midY), factor: factor)
    }

    /// 以某个视图点为锚点缩放（保持该点下的图像不动）
    func zoom(at viewPoint: CGPoint, factor: CGFloat) {
        finishTextEditing()
        // Keep zoom centered on the image rather than following the cursor.
        // This makes toolbar, trackpad and wheel zoom behave consistently.
        zoom = min(20, max(minZoom, zoom * factor))
        panOffset = .zero
        needsDisplay = true
        onChange?()
    }

    override func scrollWheel(with event: NSEvent) {
        guard allowsImageNavigation else { return }
        if event.modifierFlags.contains(.command) {
            finishTextEditing()
            // ⌘ + 滚轮：平移画面
            panOffset.x += event.scrollingDeltaX
            panOffset.y += event.scrollingDeltaY
            needsDisplay = true
            onChange?()
        } else {
            // 单独滚轮：缩放
            let factor = min(1.18, max(0.85, pow(1.02, event.scrollingDeltaY)))
            zoom(at: CGPoint(x: bounds.midX, y: bounds.midY), factor: factor)
        }
    }

    override func magnify(with event: NSEvent) {
        guard allowsImageNavigation else { return }
        zoom(at: CGPoint(x: bounds.midX, y: bounds.midY), factor: 1 + event.magnification)
    }

    func imagePoint(_ viewPoint: CGPoint) -> CGPoint {
        let scale = displayScale
        let origin = displayOrigin
        return CGPoint(x: (viewPoint.x - origin.x) / scale, y: (viewPoint.y - origin.y) / scale)
    }

    func isInsideImage(_ point: CGPoint) -> Bool {
        let size = imageSize
        return point.x >= 0 && point.y >= 0 && point.x <= size.width && point.y <= size.height
    }

    func viewPoint(_ imagePoint: CGPoint) -> CGPoint {
        let scale = displayScale
        let origin = displayOrigin
        return CGPoint(x: imagePoint.x * scale + origin.x, y: imagePoint.y * scale + origin.y)
    }

    func loadAnnotations(_ saved: [Annotation]) {
        finishTextEditing()
        annotations = saved
        selectedIndex = nil
        undoStack.removeAll()
        redoStack.removeAll()
        needsDisplay = true
    }

    func applyWatermark(_ value: WatermarkConfiguration?) {
        guard watermark != value else { return }
        pushUndo()
        watermark = value
        onChange?()
    }

    func beginWatermarkEditing() {
        watermarkEditing = true
        selectedIndex = nil
        needsDisplay = true
    }

    func endWatermarkEditing() {
        watermarkEditing = false
        watermarkDrag = nil
        watermarkDragOffset = .zero
        needsDisplay = true
    }

    /// Updates the visible watermark while a settings control is being dragged.
    /// Live previews intentionally do not add one undo snapshot per slider tick.
    func previewWatermark(_ value: WatermarkConfiguration) {
        watermark = value
        onChange?()
    }

    func setColorEditing(_ active: Bool) {
        colorEditing = active
        colorEditHasSnapshot = false
    }

    func pushColorUndo() {
        guard !colorEditing || !colorEditHasSnapshot else { return }
        pushUndo()
        if colorEditing { colorEditHasSnapshot = true }
    }

    // MARK: 撤销 / 重做

    func snapshot(restoringExportRegion: Bool = false) -> Snapshot {
        Snapshot(baseImage: baseImage, annotations: annotations, watermark: watermark,
                 exportRegion: exportRegion,
                 restoresExportRegion: restoringExportRegion)
    }

    func pushUndo(restoringExportRegion: Bool = false) {
        undoStack.append(snapshot(restoringExportRegion: restoringExportRegion))
        redoStack.removeAll()
    }

    private func restore(_ state: Snapshot) {
        baseImage = state.baseImage
        annotations = state.annotations
        watermark = state.watermark
        if state.restoresExportRegion { exportRegion = state.exportRegion }
        selectedIndex = nil
        needsDisplay = true
        onChange?()
    }

    /// 裁剪：立即把底图换成裁剪区域；标注随之平移，完全落在外面的丢掉，剩下的夹到边界内
    func applyCrop(_ rect: CGRect) {
        guard let baseImage else { return }
        if usesExportCrop {
            let bounds = exportRegion ?? CGRect(origin: .zero, size: imageSize)
            let clipped = rect.integral.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            pushUndo(restoringExportRegion: true)
            exportRegion = clipped
            selectedIndex = nil
            onChange?()
            return
        }
        let integral = rect.integral
        let region = CGRect(origin: .zero, size: CGSize(width: integral.width, height: integral.height))
        guard integral.width >= 4, integral.height >= 4,
              let cropped = baseImage.cropping(to: integral) else { return }
        pushUndo()
        annotations = annotations.compactMap { annotation in
            var updated = annotation
            updated.points = updated.points.map { CGPoint(x: $0.x - integral.minX, y: $0.y - integral.minY) }
            guard boundingBox(updated).intersects(region) else { return nil }
            updated.points = updated.points.map {
                CGPoint(x: min(max(0, $0.x), region.width), y: min(max(0, $0.y), region.height))
            }
            return updated
        }
        self.baseImage = cropped
        selectedIndex = nil
        onChange?()
    }

    func undo() {
        setColorEditing(false)
        guard let last = undoStack.popLast() else { return }
        redoStack.append(snapshot(restoringExportRegion: last.restoresExportRegion))
        restore(last)
    }

    func redo() {
        setColorEditing(false)
        guard let next = redoStack.popLast() else { return }
        undoStack.append(snapshot(restoringExportRegion: next.restoresExportRegion))
        restore(next)
    }

    func clearAll() {
        pushUndo()
        annotations.removeAll()
        cropRect = nil
        needsDisplay = true
        onChange?()
    }

    /// 批量添加马赛克标注（自动脱敏用），整体记成一条撤销记录。
    func addMosaicRedactions(_ rects: [CGRect], strength: CGFloat = 6) {
        let valid = rects.filter { !$0.isNull && $0.width >= 2 && $0.height >= 2 }
        guard !valid.isEmpty else { return }
        pushUndo()
        selectedIndex = nil
        for rect in valid {
            var annotation = Annotation(tool: .mosaic,
                                        points: [CGPoint(x: rect.minX, y: rect.minY),
                                                 CGPoint(x: rect.maxX, y: rect.maxY)],
                                        color: .black)
            annotation.mosaicStyle = .pixelate
            annotation.mosaicStrength = strength
            annotations.append(annotation)
        }
        needsDisplay = true
        onChange?()
    }

    func setCropRect(_ rect: CGRect?) {
        cropRect = rect
    }

    // MARK: 导出（把标注烘焙进底图，供图片编辑器保存/复制）

    /// 新建一个 1:1 的同内容画布渲染成图，再按裁剪框裁切。
    func renderedImage() -> CGImage? {
        finishTextEditing()
        guard let baseImage else { return nil }
        let copy = AnnotationCanvas(frame: NSRect(origin: .zero, size: imageSize))
        copy.baseImage = baseImage
        copy.watermark = watermark
        copy.usesExportCrop = usesExportCrop
        copy.exportRegion = exportRegion
        copy.annotations = annotations
        // Create an explicitly sized bitmap. NSView's convenience bitmap rep
        // can use the Retina backing scale, which makes a small crop export at
        // a larger pixel size than the source screenshot.
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: baseImage.width,
                                         pixelsHigh: baseImage.height,
                                         bitsPerSample: 8,
                                         samplesPerPixel: 4,
                                         hasAlpha: true,
                                         isPlanar: false,
                                         colorSpaceName: .deviceRGB,
                                         bitmapFormat: .alphaFirst,
                                         bytesPerRow: baseImage.width * 4,
                                         bitsPerPixel: 32) else { return nil }
        copy.cacheDisplay(in: copy.bounds, to: rep)
        guard let cg = rep.cgImage else { return nil }
        if let cropRect = usesExportCrop ? exportRegion : cropRect {
            // CGImage.cropping 为左上原点，与图片坐标一致，不要翻转
            return cg.cropping(to: cropRect.integral) ?? cg
        }
        return cg
    }
}
