// [INPUT]: 依赖画布坐标、标注几何与文字水印配置。
// [OUTPUT]: 提供鼠标编辑、形状命中与属性变更。
// [POS]: 共享标注画布交互层，颜色拖动复用画布撤销事务。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

extension AnnotationCanvas {
    func imageRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func finishMeasureInteraction() {
        isMeasuring = false
        measureHoverPoint = nil
        measureCaliper = nil
        measurePressPoint = nil
        measurePressMoved = false
        window?.acceptsMouseMovedEvents = false
        window?.invalidateCursorRects(for: self)
        onChange?()
        onMeasurementCompleted?()
    }

    // MARK: 选中 / 编辑

    func handlePoints(_ a: Annotation) -> [CGPoint] {
        switch a.tool {
        case .pen, .select, .crop: return []
        case .text:
            let rect = textVisualRect(for: a)
            return [CGPoint(x: rect.minX, y: rect.minY),
                    CGPoint(x: rect.maxX, y: rect.minY),
                    CGPoint(x: rect.maxX, y: rect.maxY),
                    CGPoint(x: rect.minX, y: rect.maxY)]
        case .number: return a.points.first.map { [$0] } ?? []
        case .rectangle, .ellipse, .mosaic:
            // 矩形类按四角给出控制点，四个方向都能缩放
            guard a.points.count >= 2 else { return [] }
            let r = imageRect(a.points[0], a.points[1])
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        default: return a.points.count >= 2 ? [a.points[0], a.points[1]] : []
        }
    }

    func boundingBox(_ a: Annotation) -> CGRect {
        switch a.tool {
        case .pen:
            guard let first = a.points.first else { return .zero }
            var minX = first.x, minY = first.y, maxX = first.x, maxY = first.y
            for p in a.points {
                minX = min(minX, p.x); minY = min(minY, p.y)
                maxX = max(maxX, p.x); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).insetBy(dx: -8, dy: -8)
        case .text:
            return textVisualRect(for: a).insetBy(dx: -4, dy: -4)
        case .number:
            guard let p = a.points.first else { return .zero }
            let half = (a.numberSize ?? 36) / 2 + 2
            return CGRect(x: p.x - half, y: p.y - half, width: half * 2, height: half * 2)
        default:
            guard a.points.count >= 2 else { return .zero }
            return imageRect(a.points[0], a.points[1]).insetBy(dx: -8, dy: -8)
        }
    }

    private enum EditHit { case handle(Int), body, miss }

    /// 命中当前选中标注的可编辑区域：先看控制点，再看图形本体。
    private func editHit(on annotation: Annotation, at point: CGPoint) -> EditHit {
        let radius = 12 / max(displayScale, 0.01)
        for (h, hp) in handlePoints(annotation).enumerated()
        where hypot(hp.x - point.x, hp.y - point.y) <= radius {
            return .handle(h)
        }
        let slack = max(8 / max(displayScale, 0.01), annotation.lineWidth)
        return bodyContains(annotation, point: point, slack: slack) ? .body : .miss
    }

    /// 图形本体的命中判断（贴着线条/边框才命中，图形内部留空方便继续画新标注）
    private func bodyContains(_ a: Annotation, point: CGPoint, slack: CGFloat) -> Bool {
        switch a.tool {
        case .pen:
            guard a.points.count >= 2 else { return false }
            for i in 0..<(a.points.count - 1)
            where distanceToSegment(point, a.points[i], a.points[i + 1]) <= slack {
                return true
            }
            return false
        case .arrow:
            guard a.points.count >= 2 else { return false }
            return distanceToSegment(point, a.points[0], a.points[1]) <= slack
        case .rectangle, .ellipse:
            guard a.points.count >= 2 else { return false }
            let rect = imageRect(a.points[0], a.points[1])
            if a.isFilled {
                return rect.contains(point)
            }
            let outer = rect.insetBy(dx: -slack, dy: -slack)
            let inner = rect.insetBy(dx: slack, dy: slack)
            if !outer.contains(point) { return false }
            if a.tool == .rectangle {
                return !(inner.width > 0 && inner.height > 0 && inner.contains(point))
            }
            return ellipseContains(point, in: outer) && !ellipseContains(point, in: inner)
        case .mosaic:
            guard a.points.count >= 2 else { return false }
            return imageRect(a.points[0], a.points[1]).contains(point)
        case .magnifier:
            guard a.points.count >= 2 else { return false }
            let rect = imageRect(a.points[0], a.points[1])
            let diameter = min(rect.width, rect.height)
            guard diameter > 0 else { return false }
            return hypot(point.x - (rect.minX + diameter / 2), point.y - (rect.minY + diameter / 2)) <= diameter / 2 + slack
        case .text, .number:
            return boundingBox(a).contains(point)
        case .crop, .select:
            return false
        }
    }

    private func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared == 0 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    private func ellipseContains(_ point: CGPoint, in rect: CGRect) -> Bool {
        guard rect.width > 0, rect.height > 0 else { return false }
        let dx = (point.x - rect.midX) / (rect.width / 2)
        let dy = (point.y - rect.midY) / (rect.height / 2)
        return dx * dx + dy * dy <= 1
    }

    private func annotationHit(at point: CGPoint) -> (index: Int, handle: Int)? {
        let radius = 10 / max(displayScale, 0.01)
        for index in annotations.indices.reversed() {
            for (h, hp) in handlePoints(annotations[index]).enumerated()
            where hypot(hp.x - point.x, hp.y - point.y) <= radius {
                return (index, h)
            }
        }
        for index in annotations.indices.reversed() where boundingBox(annotations[index]).contains(point) {
            return (index, -1)
        }
        return nil
    }

    private func watermarkRect(_ config: WatermarkConfiguration) -> CGRect {
        let size = WatermarkRenderer.markSize(config)
        let anchor = config.customPosition ?? config.position.normalizedPoint
        return CGRect(x: anchor.x * imageSize.width - size.width * anchor.x,
                      y: anchor.y * imageSize.height - size.height * anchor.y,
                      width: size.width, height: size.height)
    }

    private func watermarkRotatedPoint(_ point: CGPoint, around center: CGPoint, degrees: CGFloat) -> CGPoint {
        let radians = degrees * .pi / 180
        let dx = point.x - center.x
        let dy = point.y - center.y
        return CGPoint(x: center.x + dx * cos(radians) - dy * sin(radians),
                       y: center.y + dx * sin(radians) + dy * cos(radians))
    }

    func applyColor(_ c: NSColor) {
        color = c
        if watermarkEditing {
            guard var value = watermark, value.colorHex != c.hexString else { return }
            pushColorUndo()
            value.colorHex = c.hexString
            watermark = value
        } else if let index = selectedIndex, annotations.indices.contains(index),
                  !annotations[index].color.isEqual(c) {
            pushColorUndo()
            annotations[index].color = c
        } else { return }
        needsDisplay = true
        onChange?()
    }

    func applyLineWidth(_ w: CGFloat) {
        lineWidth = w
        if var currentWatermark = watermark, watermarkEditing {
            // Reuse the existing 粗细 control for watermark text. The slider
            // range is intentionally broad enough to reach both light and
            // black system font weights.
            currentWatermark.fontWeight = max(-1, min(1, -0.5 + (w - 1) / 19 * 1.5))
            pushUndo()
            watermark = currentWatermark
            onChange?()
        }
        if let index = selectedIndex, annotations.indices.contains(index) {
            annotations[index].lineWidth = w
            needsDisplay = true
            onChange?()
        }
    }

    func applyShapeFilled(_ filled: Bool) {
        shapeFilled = filled
        guard let index = selectedIndex, annotations.indices.contains(index),
              annotations[index].tool == .rectangle || annotations[index].tool == .ellipse else {
            needsDisplay = true
            return
        }
        guard annotations[index].isFilled != filled else { return }
        pushUndo()
        annotations[index].isFilled = filled
        needsDisplay = true
        onChange?()
    }

    func applyTextFontSize(_ size: CGFloat) {
        let value = min(112, max(8, size))
        textFontSize = value
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].tool == .text {
            // 拖动滑块会连续触发：按时间窗合并成一次撤销，否则 ⌘Z 要按几十次
            if Date().timeIntervalSince(lastTextSizeEdit) > 0.6 { pushUndo() }
            lastTextSizeEdit = Date()
            annotations[index].fontSize = value
            needsDisplay = true
            onChange?()
        } else {
            lastTextSizeEdit = .distantPast
        }
        // 正在输入文字时同步更新输入框字号，拖动即可预览
        if let field = activeField {
            field.frame = editingFrame(for: field.stringValue)
            let scale = max(displayScale, 0.01)
            let widthInImage = max(1, field.bounds.width / scale)
            let metrics = textMetrics(for: field.stringValue.isEmpty ? " " : field.stringValue,
                                      lineWidth: textFontSize / 7, textWidth: widthInImage)
            field.font = NSFont.systemFont(ofSize: metrics.fontSize * scale, weight: .bold)
            needsDisplay = true
        }
    }

    func applyArrowStyle(_ style: ArrowStyle) {
        arrowStyle = style
        guard let index = selectedIndex, annotations.indices.contains(index),
              annotations[index].tool == .arrow else {
            needsDisplay = true
            return
        }
        guard annotations[index].arrowStyle != style else { return }
        pushUndo()
        annotations[index].arrowStyle = style
        needsDisplay = true
        onChange?()
    }

    func applyNumberSize(_ size: CGFloat) {
        let value = min(Self.numberSizeRange.upperBound, max(Self.numberSizeRange.lowerBound, size))
        numberSize = value
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].tool == .number {
            if Date().timeIntervalSince(lastNumberSizeEdit) > 0.6 { pushUndo() }
            lastNumberSizeEdit = Date()
            annotations[index].numberSize = value
            needsDisplay = true
            onChange?()
        } else {
            lastNumberSizeEdit = .distantPast
        }
    }

    func applyMosaicStyle(_ s: MosaicStyle) {
        mosaicStyle = s
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].tool == .mosaic {
            annotations[index].mosaicStyle = s
            needsDisplay = true
            onChange?()
        }
    }

    func applyMosaicStrength(_ s: CGFloat) {
        let clamped = min(10, max(1, s))
        mosaicStrength = clamped
        if let index = selectedIndex, annotations.indices.contains(index), annotations[index].tool == .mosaic {
            annotations[index].mosaicStrength = clamped
            needsDisplay = true
            onChange?()
        }
    }

    /// 方向键移动当前选中的标注（Shift 加速 5px），并限制在图片范围内。
    func nudgeSelectedAnnotation(dx: CGFloat, dy: CGFloat, step: CGFloat) -> Bool {
        guard let index = selectedIndex, annotations.indices.contains(index) else { return false }
        let box = boundingBox(annotations[index])
        let limit = CGRect(origin: .zero, size: imageSize)
        let moveX = min(max(-box.minX, dx * step), max(0, limit.maxX - box.maxX))
        let moveY = min(max(-box.minY, dy * step), max(0, limit.maxY - box.maxY))
        guard abs(moveX) > 0.001 || abs(moveY) > 0.001 else { return false }
        pushUndo()
        for k in annotations[index].points.indices {
            annotations[index].points[k].x += moveX
            annotations[index].points[k].y += moveY
        }
        needsDisplay = true
        onChange?()
        return true
    }

    func deleteSelected() {
        guard let index = selectedIndex, annotations.indices.contains(index) else { return }
        pushUndo()
        annotations.remove(at: index)
        selectedIndex = nil
        needsDisplay = true
        onChange?()
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        if activeField != nil {
            commitActiveField()
            // The click that ends editing only commits the text. Do not let
            // the same event continue into selection hit-testing and clear
            // the newly selected annotation again.
            return
        }
        textResizeStart = nil
        // The first click after finishing text only confirms its selection.
        // A subsequent click can select or move other annotations.
        if awaitingTextSelectionClick {
            awaitingTextSelectionClick = false
            needsDisplay = true
            return
        }
        let point = imagePoint(convert(event.locationInWindow, from: nil))
        let viewPoint = convert(event.locationInWindow, from: nil)
        if tool == .select, zoom > 1, event.buttonNumber == 2 {
            panning = true
            panStartView = viewPoint
            panStartOffset = panOffset
            return
        }
        if watermarkEditing, let config = watermark, config.mode == .single {
            let rect = watermarkRect(config)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let radius = 14 / max(displayScale, 0.01)
            let unrotatedPoint = watermarkRotatedPoint(point, around: center, degrees: -config.rotation)
            // 水印编辑模式下：点水印本体拖动挪位置；文字/旋转/大小都在工具栏上方参数条里改
            if rect.insetBy(dx: -radius, dy: -radius).contains(unrotatedPoint) {
                pushUndo()
                watermarkDrag = .move
                watermarkDragOffset = CGPoint(x: point.x - rect.midX, y: point.y - rect.midY)
                return
            }
        }
        // The canvas may be larger than a small screenshot. Do not create
        // annotations in the editor's empty area outside the source image.
        guard isInsideImage(point) else {
            selectedIndex = nil
            needsDisplay = true
            return
        }
        // OCR 取字框选（一次性）
        if recognitionAction != nil {
            ocrAnchor = point
            ocrRect = CGRect(origin: point, size: .zero)
            needsDisplay = true
            return
        }
        // 吸管：取像素色后回调（一次性）
        if isPickingColor {
            let picked = colorAt(imagePoint: point)
            endColorPick()
            if let picked { onColorPicked?(picked) }
            return
        }
        // 测量：悬停为 MSnip 式四向像素卡尺；点击两点（或按住拖动）测任意间距。
        if isMeasuring {
            if measureStart == nil {
                measureStart = point
                measureEnd = point
                measurePressPoint = point
                measurePressMoved = false
                measureCaliper = nil
                onChange?()
            } else {
                measureEnd = point
                finishMeasureInteraction()
            }
            needsDisplay = true
            return
        }
        // 测量完成后：拖动两个端点调整
        if !isMeasuring, let s = measureStart, let e = measureEnd {
            let radius = 14 / max(displayScale, 0.01)
            if hypot(point.x - s.x, point.y - s.y) <= radius {
                measureDrag = .start
                return
            }
            if hypot(point.x - e.x, point.y - e.y) <= radius {
                measureDrag = .end
                return
            }
        }
        // 刚画完的标注仍处于选中态：无需切回选择工具，直接拖拽它就能调整
        if tool != .select, tool != .crop,
           let index = selectedIndex, annotations.indices.contains(index) {
            switch editHit(on: annotations[index], at: point) {
            case .handle(let h):
                pushUndo()
                textResizeStart = textResizeStart(at: index, handle: h)
                dragState = .handle(h)
                dragLast = point
                onChange?()
                return
            case .body:
                pushUndo()
                dragState = .move
                dragLast = point
                onChange?()
                return
            case .miss:
                selectedIndex = nil
            }
        }
        switch tool {
        case .select:
            if let hit = annotationHit(at: point) {
                selectedIndex = hit.index
                pushUndo()
                textResizeStart = textResizeStart(at: hit.index, handle: hit.handle)
                dragState = hit.handle >= 0 ? .handle(hit.handle) : .move
                dragLast = point
                onChange?()
            } else {
                selectedIndex = nil
                dragState = .none
                // When zoomed in, dragging an empty area pans the image so its
                // corners can be inspected without changing annotation tools.
                if zoom > 1 {
                    panning = true
                    panStartView = viewPoint
                    panStartOffset = panOffset
                }
            }
        case .pen:
            current = Annotation(tool: .pen, points: [point], color: color, lineWidth: lineWidth)
        case .arrow, .rectangle, .ellipse, .mosaic, .magnifier:
            current = Annotation(tool: tool, points: [point, point], color: color,
                                 arrowStyle: arrowStyle, mosaicStyle: mosaicStyle,
                                 mosaicStrength: mosaicStrength,
                                 lineWidth: lineWidth, isFilled: shapeFilled)
        case .text:
            beginTextInput(at: point)
        case .number:
            commit(Annotation(tool: .number, points: [point], text: "\(nextNumber())", color: color,
                              numberSize: numberSize))
        case .crop:
            cropAnchor = point
            setCropRect(CGRect(origin: point, size: .zero))
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if panning {
            let viewPoint = convert(event.locationInWindow, from: nil)
            panOffset = CGPoint(x: panStartOffset.x + viewPoint.x - panStartView.x,
                                y: panStartOffset.y + viewPoint.y - panStartView.y)
            onChange?()
            needsDisplay = true
            return
        }
        let point = imagePoint(convert(event.locationInWindow, from: nil))
        if let drag = watermarkDrag, var config = watermark {
            switch drag {
            case .move:
                let center = CGPoint(x: point.x - watermarkDragOffset.x,
                                     y: point.y - watermarkDragOffset.y)
                config.customPosition = CGPoint(x: max(0, min(1, center.x / max(imageSize.width, 1))),
                                                y: max(0, min(1, center.y / max(imageSize.height, 1))))
            }
            watermark = config
            onChange?()
            needsDisplay = true
            return
        }
        if isMeasuring, measureStart != nil, let press = measurePressPoint {
            let threshold = 3 / max(displayScale, 0.01)
            if !measurePressMoved, hypot(point.x - press.x, point.y - press.y) >= threshold {
                measurePressMoved = true
            }
            if measurePressMoved { measureEnd = point }
            needsDisplay = true
            return
        }
        if let drag = measureDrag {
            switch drag {
            case .start: measureStart = point
            case .end: measureEnd = point
            }
            needsDisplay = true
            return
        }
        if recognitionAction != nil {
            if let anchor = ocrAnchor {
                let end = CGPoint(x: min(max(0, point.x), imageSize.width),
                                  y: min(max(0, point.y), imageSize.height))
                ocrRect = imageRect(anchor, end)
            }
            needsDisplay = true
            return
        }
        if tool == .crop {
            if let anchor = cropAnchor { setCropRect(imageRect(anchor, point)) }
        } else if dragState != .none, let index = selectedIndex, annotations.indices.contains(index) {
            switch dragState {
            case .move:
                let dx = point.x - dragLast.x
                let dy = point.y - dragLast.y
                for k in annotations[index].points.indices {
                    annotations[index].points[k].x += dx
                    annotations[index].points[k].y += dy
                }
                dragLast = point
            case .handle(let h):
                if annotations[index].tool == .text {
                    resizeTextAnnotation(at: index, handle: h, to: point)
                    onChange?()
                } else if [.rectangle, .ellipse, .mosaic].contains(annotations[index].tool) {
                    resizeShapeAnnotation(at: index, handle: h, to: point)
                    onChange?()
                } else if annotations[index].points.indices.contains(h) {
                    annotations[index].points[h] = annotations[index].tool == .magnifier
                        ? CGPoint(x: min(max(0, point.x), imageSize.width),
                                  y: min(max(0, point.y), imageSize.height)) : point
                }
            case .none:
                break
            }
        } else if var active = current {
            if active.tool == .pen { active.points.append(point) }
            else if active.points.count >= 2 {
                active.points[1] = active.tool == .magnifier
                    ? CGPoint(x: min(max(0, point.x), imageSize.width),
                              y: min(max(0, point.y), imageSize.height)) : point
            }
            current = active
        }
        needsDisplay = true
    }

    /// 矩形类按角缩放：拖动的角跟随光标，对角保持不动。
    private func resizeShapeAnnotation(at index: Int, handle: Int, to point: CGPoint) {
        guard annotations.indices.contains(index), annotations[index].points.count >= 2,
              (0..<4).contains(handle) else { return }
        let rect = imageRect(annotations[index].points[0], annotations[index].points[1])
        let fixed: CGPoint
        switch handle {
        case 0: fixed = CGPoint(x: rect.maxX, y: rect.maxY)   // 拖左上，锚右下
        case 1: fixed = CGPoint(x: rect.minX, y: rect.maxY)   // 拖右上，锚左下
        case 2: fixed = CGPoint(x: rect.minX, y: rect.minY)   // 拖右下，锚左上
        default: fixed = CGPoint(x: rect.maxX, y: rect.minY)  // 拖左下，锚右上
        }
        let clamped = CGPoint(x: min(max(0, point.x), imageSize.width),
                              y: min(max(0, point.y), imageSize.height))
        annotations[index].points = [fixed, clamped]
    }

    private func textResizeStart(at index: Int, handle: Int) -> TextResizeStart? {
        guard annotations.indices.contains(index), annotations[index].tool == .text,
              (0..<4).contains(handle), let point = annotations[index].points.first else { return nil }
        let annotation = annotations[index]
        let rect = textLayout(for: annotation.text, at: point, lineWidth: annotation.lineWidth,
                              textWidth: annotation.textWidth, fontSize: annotation.fontSize).rect
        let fontSize = min(112, annotation.fontSize ?? annotation.lineWidth * 7)
        return TextResizeStart(index: index, handle: handle, rect: rect, fontSize: fontSize,
                               textWidth: annotation.textWidth ?? rect.width)
    }

    /// 对角等比缩放：以对角为支点，按光标到支点的距离比例同时缩放文字框与字号，
    /// 四个角、四个方向都跟手。字号上限与参数条字号滑条一致（112）。
    private func resizeTextAnnotation(at index: Int, handle: Int, to point: CGPoint) {
        guard let start = textResizeStart, start.index == index, start.handle == handle,
              annotations.indices.contains(index), annotations[index].points.first != nil else { return }
        let bounds = textBounds
        let minimumWidth = min(24, max(1, bounds.width))
        let anchorX = (handle == 0 || handle == 3) ? start.rect.maxX : start.rect.minX
        let anchorY = (handle == 0 || handle == 1) ? start.rect.maxY : start.rect.minY
        let startDistance = max(1, hypot(start.rect.width, start.rect.height))
        let scale = max(0.15, hypot(point.x - anchorX, point.y - anchorY) / startDistance)
        let fontSize = min(112, max(8, start.fontSize * scale))
        // 字号触顶/触底后文字框同步停止缩放，拖拽手柄不会继续把文字框撑大。
        let appliedScale = start.fontSize > 0 ? fontSize / start.fontSize : scale
        let scaledWidth = min(bounds.width, max(minimumWidth, start.textWidth * appliedScale))
        let previewHeight = textLayout(for: annotations[index].text, at: .zero,
                                       lineWidth: annotations[index].lineWidth,
                                       textWidth: scaledWidth, fontSize: fontSize).rect.height
        let left = (handle == 0 || handle == 3) ? anchorX - scaledWidth : anchorX
        let top = (handle == 0 || handle == 1) ? anchorY - previewHeight : anchorY
        let clampedLeft = min(max(bounds.minX, left), max(bounds.minX, bounds.maxX - scaledWidth))
        let clampedTop = min(max(bounds.minY, top), max(bounds.minY, bounds.maxY - previewHeight))
        annotations[index].textWidth = scaledWidth
        annotations[index].fontSize = fontSize
        annotations[index].points[0].x = clampedLeft
        annotations[index].points[0].y = clampedTop
    }

    override func mouseMoved(with event: NSEvent) {
        let point = imagePoint(convert(event.locationInWindow, from: nil))
        if isPickingColor {
            hoverPoint = point
            hoverColor = colorAt(imagePoint: point)
            needsDisplay = true
            return
        }
        if isMeasuring {
            if measureStart == nil {
                guard isInsideImage(point), let baseImage else {
                    measureHoverPoint = nil
                    measureCaliper = nil
                    needsDisplay = true
                    return
                }
                measureHoverPoint = point
                if measureSampler == nil { measureSampler = PixelSampler(cgImage: baseImage) }
                let px = min(max(0, Int(point.x.rounded(.down))), baseImage.width - 1)
                let py = min(max(0, Int(point.y.rounded(.down))), baseImage.height - 1)
                measureCaliper = measureSampler?.measure(atX: px, y: py)
            } else {
                measureEnd = point
                measureCaliper = nil
            }
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        if panning {
            panning = false
            onChange?()
            needsDisplay = true
            return
        }
        if watermarkDrag != nil {
            watermarkDrag = nil
            watermarkDragOffset = .zero
            onChange?()
            needsDisplay = true
            return
        }
        if isMeasuring, let press = measurePressPoint {
            if measurePressMoved {
                measureEnd = imagePoint(convert(event.locationInWindow, from: nil))
                finishMeasureInteraction()
            }
            measurePressPoint = nil
            measurePressMoved = false
            needsDisplay = true
            return
        }
        measureDrag = nil
        if let action = recognitionAction {
            let point = imagePoint(convert(event.locationInWindow, from: nil))
            let end = CGPoint(x: min(max(0, point.x), imageSize.width),
                              y: min(max(0, point.y), imageSize.height))
            let rect = ocrAnchor.map { imageRect($0, end) }
            endRecognitionSelection()
            if let rect, rect.width >= 2, rect.height >= 2 { onRecognitionSelection?(action, rect) }
            return
        }
        if tool == .crop {
            cropAnchor = nil
            if let rect = cropRect, rect.width >= 8, rect.height >= 8 { applyCrop(rect) }
            setCropRect(nil)
            needsDisplay = true
            return
        }
        if dragState != .none {
            dragState = .none
            textResizeStart = nil
            onChange?()
            needsDisplay = true
            return
        }
        if tool == .select {
            onChange?()
            needsDisplay = true
            return
        }
        if let active = current {
            let validMagnifier = active.tool != .magnifier ||
                (active.points.count >= 2 && min(abs(active.points[1].x - active.points[0].x),
                                                  abs(active.points[1].y - active.points[0].y)) >= 8)
            if validMagnifier && (active.tool != .pen || active.points.count > 1) { commit(active) }
            current = nil
        }
        needsDisplay = true
    }

    private func commit(_ annotation: Annotation) {
        pushUndo()
        annotations.append(annotation)
        // 自动选中新标注，画完即可直接调整（拖控制点/本体），无需切回选择工具
        selectedIndex = annotations.count - 1
        needsDisplay = true
        onChange?()
    }

    private func nextNumber() -> Int {
        let used = annotations.filter { $0.tool == .number }.count
        return used + 1
    }

    // MARK: 文字（原地输入）

    struct TextLayout {
        let rect: CGRect
        let font: NSFont
    }

    var textParagraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        style.lineSpacing = 0
        return style
    }

    private var textVerticalPadding: CGFloat { 8 }

    /// Measures text in image coordinates and constrains it to the source
    /// image. The same layout is used by drawing, hit testing, and editing so
    /// a wrapped annotation cannot be painted outside the screenshot.
    private func measuredTextSize(_ text: String, font: NSFont, width: CGFloat) -> CGSize {
        let attributed = NSAttributedString(string: text,
                                            attributes: [.font: font, .paragraphStyle: textParagraphStyle])
        let measured = attributed.boundingRect(
            with: CGSize(width: max(1, width), height: 10_000_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        // Keep the extra space in the shared measurement used by both the
        // editor field and the committed drawing. It prevents ascenders and
        // descenders from being clipped at the text box edge.
        return CGSize(width: max(1, ceil(measured.width)),
                      height: max(1, ceil(measured.height) + textVerticalPadding))
    }

    /// 文字实际占用的矩形：宽度取最宽一行，而不是文本框的折行宽度。
    /// 绘制仍用完整的文本框宽度，避免 AppKit 重新折行。
    private func textVisualRect(for a: Annotation) -> CGRect {
        guard let point = a.points.first else { return .zero }
        let layout = textLayout(for: a.text, at: point, lineWidth: a.lineWidth,
                                textWidth: a.textWidth, fontSize: a.fontSize)
        let scale = max(displayScale, 0.01)
        let imageFont = NSFont.systemFont(ofSize: layout.font.pointSize / scale, weight: .bold)
        let measured = measuredTextSize(a.text, font: imageFont, width: max(1, layout.rect.width))
        return CGRect(origin: layout.rect.origin,
                      size: CGSize(width: min(layout.rect.width, max(1, measured.width)),
                                   height: min(layout.rect.height, max(1, measured.height))))
    }

    private func textMetrics(for text: String, lineWidth: CGFloat, textWidth: CGFloat) -> (fontSize: CGFloat, size: CGSize) {
        let requested = min(112, max(8, lineWidth * 7))
        let bounds = textBounds
        let availableHeight = max(1, bounds.height)
        var effective = requested
        var measured = measuredTextSize(text,
                                        font: NSFont.systemFont(ofSize: effective, weight: .bold),
                                        width: textWidth)
        if measured.height > availableHeight {
            var low: CGFloat = 6
            var high = requested
            for _ in 0..<12 {
                let candidate = (low + high) / 2
                let candidateSize = measuredTextSize(text,
                                                     font: NSFont.systemFont(ofSize: candidate, weight: .bold),
                                                     width: textWidth)
                if candidateSize.height <= availableHeight {
                    low = candidate
                } else {
                    high = candidate
                }
            }
            effective = low
            measured = measuredTextSize(text,
                                        font: NSFont.systemFont(ofSize: effective, weight: .bold),
                                        width: textWidth)
        }
        return (effective, measured)
    }

    func textLayout(for text: String, at point: CGPoint, lineWidth: CGFloat? = nil,
                    textWidth: CGFloat? = nil, fontSize: CGFloat? = nil) -> TextLayout {
        let bounds = textBounds
        let anchor = CGPoint(x: min(max(bounds.minX, point.x), max(bounds.minX, bounds.maxX - 1)),
                             y: min(max(bounds.minY, point.y), max(bounds.minY, bounds.maxY - 1)))
        // A committed annotation uses the same box width as its editor. Older
        // annotations have no stored width and continue to use the full image.
        let availableWidth = min(max(1, bounds.width), max(1, textWidth ?? bounds.width))
        let metrics = textMetrics(for: text, lineWidth: fontSize.map { $0 / 7 } ?? lineWidth ?? self.lineWidth,
                                  textWidth: availableWidth)

        // Keep the full text-box width for drawing. Using measured.width here
        // would make AppKit reflow the text with a narrower rectangle and lose
        // the exact soft wraps that were visible while editing.
        let size = CGSize(width: availableWidth,
                          height: min(max(1, bounds.height), metrics.size.height))
        let origin = CGPoint(x: min(anchor.x, max(bounds.minX, bounds.maxX - size.width)),
                             y: min(anchor.y, max(bounds.minY, bounds.maxY - size.height)))
        let font = NSFont.systemFont(ofSize: metrics.fontSize * displayScale, weight: .bold)
        return TextLayout(rect: CGRect(origin: origin, size: size), font: font)
    }

    private func editingFrame(for text: String) -> NSRect {
        let scale = max(displayScale, 0.01)
        let point = pendingTextPoint
        let bounds = textBounds
        let widthInImage = min(320 / scale, max(1, bounds.width))
        let metrics = textMetrics(for: text.isEmpty ? " " : text,
                                  lineWidth: textFontSize / 7, textWidth: widthInImage)
        let width = widthInImage * scale
        // Width is expressed in image points and can scale with the canvas,
        // but the field still needs a real screen-space minimum height. If the
        // canvas is fitted below 100%, scaling the old 38pt minimum made the
        // field shorter than its own glyphs and clipped half of a line.
        let screenFont = NSFont.systemFont(ofSize: metrics.fontSize * scale, weight: .bold)
        let topPadding = max(4, ceil(screenFont.ascender * 0.18))
        let bottomPadding = max(4, ceil(abs(screenFont.descender) * 0.35))
        let height = max(44, metrics.size.height * scale + topPadding + bottomPadding)
        let imageViewRect = NSRect(origin: displayOrigin,
                                   size: CGSize(width: bounds.width * scale, height: bounds.height * scale))
        let origin = viewPoint(point)
        let fieldHeight = min(height, imageViewRect.height)
        let clampedX = min(max(imageViewRect.minX, origin.x), max(imageViewRect.minX, imageViewRect.maxX - width))
        let clampedY = min(max(imageViewRect.minY, origin.y + topPadding),
                           max(imageViewRect.minY, imageViewRect.maxY - fieldHeight))
        return NSRect(x: clampedX, y: clampedY, width: width, height: fieldHeight)
    }

    private func beginTextInput(at point: CGPoint) {
        awaitingTextSelectionClick = false
        window?.makeKey()
        pendingTextPoint = point
        let field = NSTextField(frame: editingFrame(for: ""))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        let scale = max(displayScale, 0.01)
        let widthInImage = min(320 / scale, max(1, textBounds.width))
        let metrics = textMetrics(for: " ", lineWidth: textFontSize / 7, textWidth: widthInImage)
        field.font = NSFont.systemFont(ofSize: metrics.fontSize * scale, weight: .bold)
        field.textColor = color
        field.placeholderString = L("输入文字")
        field.usesSingleLineMode = false
        field.maximumNumberOfLines = 0
        field.lineBreakMode = .byCharWrapping
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.cell?.lineBreakMode = .byCharWrapping
        field.delegate = self
        addSubview(field)
        activeField = field
        window?.makeFirstResponder(field)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = activeField else { return }
        field.frame = editingFrame(for: field.stringValue)
        let scale = max(displayScale, 0.01)
        let widthInImage = max(1, field.bounds.width / scale)
        let metrics = textMetrics(for: field.stringValue.isEmpty ? " " : field.stringValue,
                                  lineWidth: textFontSize / 7, textWidth: widthInImage)
        field.font = NSFont.systemFont(ofSize: metrics.fontSize * scale, weight: .bold)
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitActiveField()
    }

    /// NSTextField normally treats Return as its action key. Let the field
    /// editor insert a newline instead; clicking away or switching tools still
    /// commits the annotation through `commitActiveField()`.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) ||
              commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) else { return false }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }

    func commitActiveField(switchToSelection: Bool = true) {
        guard let field = activeField else { return }
        let text = field.stringValue
        let textColor = field.textColor ?? color
        let point = pendingTextPoint
        let textWidth = max(1, field.bounds.width / max(displayScale, 0.01))
        // Removing a focused field can synchronously send an end-editing callback.
        // Retire it first so that callback cannot commit the same text again.
        activeField = nil
        field.delegate = nil
        field.removeFromSuperview()
        if !text.isEmpty {
            commit(Annotation(tool: .text, points: [point], text: text, textWidth: textWidth,
                              fontSize: textFontSize, color: textColor))
            awaitingTextSelectionClick = switchToSelection
            if switchToSelection { tool = .select }
            window?.makeFirstResponder(self)
            onChange?()
        }
        needsDisplay = true
    }

    func finishTextEditing() {
        commitActiveField()
    }
}
