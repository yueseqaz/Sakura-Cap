import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

private let measureCaliperCoral = NSColor(calibratedRed: 0.965, green: 0.255, blue: 0.376, alpha: 1)

extension AnnotationCanvas {
    override func draw(_ dirtyRect: NSRect) {
        if showsBaseImage, let baseImage {
            NSImage(cgImage: baseImage, size: imageSize)
                .draw(in: NSRect(origin: displayOrigin, size: CGSize(width: imageSize.width * displayScale,
                                                                     height: imageSize.height * displayScale)))
        }
        if let watermark, let image = WatermarkRenderer.image(for: watermark, size: imageSize),
           let canvasImage = WatermarkRenderer.verticallyFlipped(image) {
            NSImage(cgImage: canvasImage, size: imageSize)
                .draw(in: NSRect(origin: displayOrigin, size: CGSize(width: imageSize.width * displayScale,
                                                                     height: imageSize.height * displayScale)),
                      from: .zero, operation: .sourceOver, fraction: 1)
        }
        var all = annotations
        if let current { all.append(current) }
        for annotation in all { draw(annotation) }
        if let index = selectedIndex, annotations.indices.contains(index) {
            drawSelection(annotations[index])
        }
        if let cropRect, tool == .crop { drawCropOverlay(cropRect) }
        if recognitionAction != nil { drawOCRSelection() }
        if let a = measureStart, let b = measureEnd { drawMeasure(from: a, to: b) }
        if isMeasuring, measureStart == nil, measureCaliper != nil { drawPixelCaliper() }
        if isPickingColor { drawColorPickOverlay() }
    }

    private func draw(_ annotation: Annotation) {
        switch annotation.tool {
        case .pen:
            guard annotation.points.count > 1 else { return }
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: viewPoint(annotation.points[0]))
            for point in annotation.points.dropFirst() { path.line(to: viewPoint(point)) }
            annotation.color.setStroke()
            path.stroke()
        case .arrow:
            guard annotation.points.count >= 2 else { return }
            drawArrow(from: viewPoint(annotation.points[0]), to: viewPoint(annotation.points[1]),
                      color: annotation.color, lineWidth: annotation.lineWidth,
                      style: annotation.arrowStyle)
        case .rectangle, .ellipse:
            guard annotation.points.count >= 2 else { return }
            let a = viewPoint(annotation.points[0]), b = viewPoint(annotation.points[1])
            let rect = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            let path = annotation.tool == .ellipse ? NSBezierPath(ovalIn: rect) : NSBezierPath(rect: rect)
            if annotation.isFilled {
                annotation.color.setFill()
                path.fill()
            } else {
                path.lineWidth = annotation.lineWidth
                annotation.color.setStroke()
                path.stroke()
            }
        case .text:
            guard let point = annotation.points.first else { return }
            let layout = textLayout(for: annotation.text, at: point, lineWidth: annotation.lineWidth,
                                    textWidth: annotation.textWidth, fontSize: annotation.fontSize)
            guard !layout.rect.isEmpty else { return }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: layout.font,
                .foregroundColor: annotation.color,
                .paragraphStyle: textParagraphStyle,
            ]
            let viewRect = NSRect(origin: viewPoint(layout.rect.origin),
                                   size: CGSize(width: layout.rect.width * displayScale,
                                                height: layout.rect.height * displayScale))
            // Keep annotation text inside the source image, including when a
            // user starts typing close to an edge or drags it past the edge.
            NSGraphicsContext.saveGraphicsState()
            let imageRect = NSRect(origin: viewPoint(.zero),
                                    size: CGSize(width: imageSize.width * displayScale,
                                                 height: imageSize.height * displayScale))
            NSBezierPath(rect: imageRect).addClip()
            // In a flipped view AppKit lays the first line's glyphs slightly
            // above the drawing rect. Give it a real screen-space safety area
            // (small source fonts still need a few pixels when zoomed out),
            // then keep that expanded rect inside the image clip.
            let topPadding = max(4, ceil(layout.font.ascender * 0.18))
            let bottomPadding = max(4, ceil(abs(layout.font.descender) * 0.35))
            var contentRect = viewRect.offsetBy(dx: 0, dy: topPadding)
            contentRect.size.height += topPadding + bottomPadding
            if contentRect.maxY > imageRect.maxY {
                contentRect.origin.y -= contentRect.maxY - imageRect.maxY
            }
            if contentRect.minY < imageRect.minY {
                contentRect.origin.y = imageRect.minY
            }
            NSAttributedString(string: annotation.text, attributes: attributes)
                .draw(with: contentRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            NSGraphicsContext.restoreGraphicsState()
        case .number:
            guard let point = annotation.points.first else { return }
            drawNumber(annotation.text, at: viewPoint(point), color: annotation.color,
                       diameter: (annotation.numberSize ?? 36) * displayScale)
        case .mosaic:
            drawMosaic(annotation)
        case .magnifier:
            drawMagnifier(annotation)
        case .crop, .select:
            break
        }
    }

    private func drawArrow(from start: CGPoint, to end: CGPoint, color: NSColor, lineWidth: CGFloat,
                           style: ArrowStyle) {
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.move(to: start)
        path.line(to: end)
        color.setStroke()
        path.stroke()
        guard style == .arrow else { return }

        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = max(14, lineWidth * 5)
        let spread: CGFloat = .pi / 7
        let head = NSBezierPath()
        head.lineWidth = lineWidth
        head.lineCapStyle = .round
        head.move(to: CGPoint(x: end.x - cos(angle - spread) * length, y: end.y - sin(angle - spread) * length))
        head.line(to: end)
        head.line(to: CGPoint(x: end.x - cos(angle + spread) * length, y: end.y - sin(angle + spread) * length))
        color.setStroke()
        head.stroke()
    }

    private func drawNumber(_ text: String, at point: CGPoint, color: NSColor, diameter: CGFloat) {
        let radius = max(4, diameter / 2)
        let circle = NSBezierPath(ovalIn: NSRect(x: point.x - radius, y: point.y - radius,
                                                 width: radius * 2, height: radius * 2))
        color.setFill()
        circle.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(7, diameter * 0.54), weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let string = NSAttributedString(string: text, attributes: attributes)
        let size = string.size()
        string.draw(at: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2))
    }

    private func drawMosaic(_ annotation: Annotation) {
        guard annotation.points.count >= 2 else { return }
        let region = imageRect(annotation.points[0], annotation.points[1])
        let viewRect = NSRect(origin: viewPoint(region.origin),
                              size: CGSize(width: region.width * displayScale, height: region.height * displayScale))
        if let image = mosaicImage(region: region, style: annotation.mosaicStyle, strength: annotation.mosaicStrength) {
            image.draw(in: viewRect)
        } else {
            // 取不到取样时画一层半透明遮盖，至少挡住内容
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(rect: viewRect).fill()
        }
    }

    private func drawMagnifier(_ annotation: Annotation) {
        guard let baseImage, annotation.points.count >= 2 else { return }
        let region = imageRect(annotation.points[0], annotation.points[1])
        let diameter = min(region.width, region.height)
        guard diameter >= 2 else { return }
        let circle = CGRect(x: region.minX, y: region.minY, width: diameter, height: diameter)
        let viewRect = NSRect(origin: viewPoint(circle.origin),
                              size: CGSize(width: diameter * displayScale, height: diameter * displayScale))
        let sampleSize = diameter / 2
        let sample = CGRect(x: circle.midX - sampleSize / 2, y: circle.midY - sampleSize / 2,
                            width: sampleSize, height: sampleSize)
            .intersection(CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height))
        guard let pixels = baseImage.cropping(to: sample.integral) else { return }
        let path = NSBezierPath(ovalIn: viewRect)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        NSImage(cgImage: pixels, size: sample.size).draw(in: viewRect)
        NSGraphicsContext.restoreGraphicsState()
        path.lineWidth = max(2, annotation.lineWidth * displayScale)
        annotation.color.setStroke()
        path.stroke()
    }

    private func drawCropOverlay(_ rect: CGRect) {
        let viewRect = NSRect(origin: viewPoint(rect.origin),
                              size: CGSize(width: rect.width * displayScale, height: rect.height * displayScale))
        let mask = NSBezierPath(rect: bounds)
        mask.append(NSBezierPath(rect: viewRect))
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.45).setFill()
        mask.fill()
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: viewRect)
        border.lineWidth = 1.5
        border.stroke()
    }

    private func drawColorPickOverlay() {
        guard let hover = hoverPoint else { return }
        let vp = viewPoint(hover)
        let hex = hoverColor.map { hexString($0) } ?? "--"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: hex, attributes: attrs)
        let textSize = text.size()
        let pad: CGFloat = 8
        let swatch: CGFloat = 18
        let boxW = swatch + textSize.width + pad * 2 + 6
        let boxH = max(swatch, textSize.height) + pad
        var box = NSRect(x: vp.x + 14, y: vp.y - boxH / 2, width: boxW, height: boxH)
        if box.maxX > bounds.maxX - 4 { box.origin.x = vp.x - 14 - boxW }
        if box.minY < 4 { box.origin.y = 4 }
        if box.maxY > bounds.maxY - 4 { box.origin.y = bounds.maxY - 4 - boxH }
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        if let color = hoverColor {
            let swatchRect = NSRect(x: box.minX + pad, y: box.minY + (box.height - swatch) / 2, width: swatch, height: swatch)
            color.setFill()
            NSBezierPath(roundedRect: swatchRect, xRadius: 4, yRadius: 4).fill()
            NSColor.white.withAlphaComponent(0.45).setStroke()
            let border = NSBezierPath(roundedRect: swatchRect, xRadius: 4, yRadius: 4)
            border.lineWidth = 0.5
            border.stroke()
        }
        text.draw(at: NSPoint(x: box.minX + pad + swatch + 6, y: box.minY + (box.height - textSize.height) / 2))
    }

    private func hexString(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return "" }
        return String(format: "#%02X%02X%02X",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }

    private func drawMeasure(from a: CGPoint, to b: CGPoint) {
        let pa = viewPoint(a), pb = viewPoint(b)
        let coral = measureCaliperCoral
        let halo = NSColor.black.withAlphaComponent(0.55)
        let dxVector = pb.x - pa.x
        let dyVector = pb.y - pa.y
        let length = hypot(dxVector, dyVector)

        // 前端间距辅助虚线：把斜向距离拆成水平/垂直腿，直观看到 Δx / Δy
        if abs(dxVector) > 2, abs(dyVector) > 2 {
            let corner = CGPoint(x: pb.x, y: pa.y)
            let guide = NSBezierPath()
            guide.move(to: pa)
            guide.line(to: corner)
            guide.line(to: pb)
            guide.lineWidth = 1
            guide.setLineDash([4, 3], count: 2, phase: 0)
            coral.withAlphaComponent(0.48).setStroke()
            guide.stroke()
        }

        // 两点测距复用卡尺视觉：珊瑚红线 + 暗描边 + 两端垂直端帽
        let ruler = NSBezierPath()
        ruler.move(to: pa)
        ruler.line(to: pb)
        if length > 0.01 {
            let nx = -dyVector / length
            let ny = dxVector / length
            let capHalf: CGFloat = 7
            for p in [pa, pb] {
                ruler.move(to: CGPoint(x: p.x - nx * capHalf, y: p.y - ny * capHalf))
                ruler.line(to: CGPoint(x: p.x + nx * capHalf, y: p.y + ny * capHalf))
            }
        }
        ruler.lineCapStyle = .butt
        halo.setStroke()
        ruler.lineWidth = 3.2
        ruler.stroke()
        coral.setStroke()
        ruler.lineWidth = 1.6
        ruler.stroke()

        let dx = Int((abs(b.x - a.x) * measurementScale).rounded())
        let dy = Int((abs(b.y - a.y) * measurementScale).rounded())
        let distance = Int((hypot(b.x - a.x, b.y - a.y) * measurementScale).rounded())
        let cssScale = measurementCSSScale
        let usesCSS = cssScale > 1.01
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.86),
        ]
        let cssAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: coral.blended(withFraction: 0.35, of: .white) ?? coral,
        ]
        let distanceText = "\(distance) px"
        let mainBadgeSize = caliperBadgeSize(distanceText)
        let sub = NSAttributedString(string: "Δx \(dx)  Δy \(dy)", attributes: subAttrs)
        let css = usesCSS
            ? NSAttributedString(string: "CSS Δx \(measureValueString(CGFloat(dx) / cssScale))  Δy \(measureValueString(CGFloat(dy) / cssScale))  ·  \(measureValueString(CGFloat(distance) / cssScale)) px", attributes: cssAttrs)
            : nil
        let subSize = sub.size(), cssSize = css?.size() ?? .zero
        let pad: CGFloat = 6
        let boxW = max(mainBadgeSize.width, max(subSize.width, cssSize.width)) + pad * 2
        let boxH = mainBadgeSize.height + 4 + subSize.height + (css == nil ? 0 : cssSize.height) + pad * 1.4
        let mid = NSPoint(x: (pa.x + pb.x) / 2, y: (pa.y + pb.y) / 2)
        var box = NSRect(x: mid.x + 14, y: mid.y - boxH / 2, width: boxW, height: boxH)
        if box.maxX > bounds.maxX - 4 { box.origin.x = mid.x - 14 - boxW }
        if box.minY < 4 { box.origin.y = 4 }
        if box.maxY > bounds.maxY - 4 { box.origin.y = bounds.maxY - 4 - boxH }
        NSColor.black.withAlphaComponent(0.78).setFill()
        let boxPath = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        boxPath.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        boxPath.lineWidth = 0.75
        boxPath.stroke()
        let badgeTop = box.minY + pad * 0.7
        drawCaliperBadge(rect: NSRect(x: box.minX + pad, y: badgeTop,
                                      width: mainBadgeSize.width, height: mainBadgeSize.height),
                         text: distanceText, background: coral)
        let subTop = badgeTop + mainBadgeSize.height + 4
        sub.draw(at: NSPoint(x: box.minX + pad, y: subTop))
        css?.draw(at: NSPoint(x: box.minX + pad, y: subTop + subSize.height))
    }

    private func measureValueString(_ value: CGFloat) -> String {
        if abs(value - value.rounded()) < 0.05 { return "\(Int(value.rounded()))" }
        return String(format: "%.1f", value)
    }

    /// MSnip 式四向像素卡尺：沿光标向左右上下扫描色差边界，显示精确宽高；额外提供坐标与颜色供前端开发对照。
    private func drawPixelCaliper() {
        guard let m = measureCaliper, let sampler = measureSampler else { return }
        let scale = max(displayScale, 0.01)
        let origin = displayOrigin
        let cx = origin.x + (CGFloat(m.originX) + 0.5) * scale
        let cy = origin.y + (CGFloat(m.originY) + 0.5) * scale
        let leftX = origin.x + CGFloat(m.leftPx) * scale
        let rightX = origin.x + CGFloat(m.rightPx + 1) * scale
        let topY = origin.y + CGFloat(m.topPx) * scale
        let bottomY = origin.y + CGFloat(m.bottomPx + 1) * scale
        let rectW = rightX - leftX
        let rectH = bottomY - topY
        let coral = measureCaliperCoral

        if m.hitLeft, m.hitRight, m.hitTop, m.hitBottom, rectW >= 4, rectH >= 4,
           rectW < bounds.width * 0.95 || rectH < bounds.height * 0.95 {
            let box = NSRect(x: leftX, y: topY, width: rectW, height: rectH)
            coral.withAlphaComponent(0.06).setFill()
            NSBezierPath(rect: box).fill()
            let outline = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
            outline.lineWidth = 1
            outline.setLineDash([3, 3], count: 2, phase: 0)
            coral.withAlphaComponent(0.36).setStroke()
            outline.stroke()
        }

        let capHalf: CGFloat = 4.5
        func drawRays(color: NSColor, width: CGFloat) {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: leftX, y: cy))
            path.line(to: CGPoint(x: rightX, y: cy))
            if m.hitLeft {
                path.move(to: CGPoint(x: leftX + 0.5, y: cy - capHalf))
                path.line(to: CGPoint(x: leftX + 0.5, y: cy + capHalf))
            }
            if m.hitRight {
                path.move(to: CGPoint(x: rightX - 0.5, y: cy - capHalf))
                path.line(to: CGPoint(x: rightX - 0.5, y: cy + capHalf))
            }
            path.move(to: CGPoint(x: cx, y: topY))
            path.line(to: CGPoint(x: cx, y: bottomY))
            if m.hitTop {
                path.move(to: CGPoint(x: cx - capHalf, y: topY + 0.5))
                path.line(to: CGPoint(x: cx + capHalf, y: topY + 0.5))
            }
            if m.hitBottom {
                path.move(to: CGPoint(x: cx - capHalf, y: bottomY - 0.5))
                path.line(to: CGPoint(x: cx + capHalf, y: bottomY - 0.5))
            }
            color.setStroke()
            path.lineWidth = width
            path.stroke()
        }
        drawRays(color: NSColor.black.withAlphaComponent(0.55), width: 2.5)
        drawRays(color: coral, width: 1.2)

        let hText = "\(m.widthPx) px"
        let vText = "\(m.heightPx) px"
        let hSize = caliperBadgeSize(hText)
        let vSize = caliperBadgeSize(vText)
        let leftSegW = cx - leftX
        let rightSegW = rightX - cx
        let hAnchorX: CGFloat = (leftSegW >= rightSegW)
            ? (leftSegW >= hSize.width + 12 ? (leftX + leftSegW * 0.5) : (leftX + rectW * 0.5))
            : (rightSegW >= hSize.width + 12 ? (cx + rightSegW * 0.5) : (leftX + rectW * 0.5))
        let hY = (cy - hSize.height - 6 >= 8) ? (cy - hSize.height - 6) : (cy + 7)
        let hRect = NSRect(x: round(min(max(8, hAnchorX - hSize.width * 0.5), bounds.width - hSize.width - 8)),
                           y: round(min(max(8, hY), bounds.height - hSize.height - 8)),
                           width: hSize.width, height: hSize.height)
        let topSegH = cy - topY
        let bottomSegH = bottomY - cy
        let vAnchorY: CGFloat = (topSegH >= bottomSegH)
            ? (topSegH >= vSize.height + 12 ? (topY + topSegH * 0.5) : (topY + rectH * 0.5))
            : (bottomSegH >= vSize.height + 12 ? (cy + bottomSegH * 0.5) : (topY + rectH * 0.5))
        let vX = (cx + 8 + vSize.width <= bounds.width - 8) ? (cx + 8) : (cx - vSize.width - 8)
        var vRect = NSRect(x: round(min(max(8, vX), bounds.width - vSize.width - 8)),
                           y: round(min(max(8, vAnchorY - vSize.height * 0.5), bounds.height - vSize.height - 8)),
                           width: vSize.width, height: vSize.height)
        if vRect.intersects(hRect.insetBy(dx: -4, dy: -4)) {
            let shiftedY = (cy + 10 + vSize.height <= bounds.height - 8) ? (cy + 10) : max(8, hRect.minY - vSize.height - 6)
            vRect.origin.y = round(shiftedY)
        }
        drawCaliperBadge(rect: hRect, text: hText, background: coral)
        drawCaliperBadge(rect: vRect, text: vText, background: coral)

        // 前端开发辅助信息胶囊：取样颜色 HEX、原图坐标，Retina 下同时给出 CSS 逻辑尺寸/坐标。
        let hex = sampler.hexString(px: m.originX, py: m.originY)
        let line1Text = "\(hex)   x \(m.originX), y \(m.originY)"
        let cssScale = measurementCSSScale
        let line2Text: String? = cssScale > 1.01
            ? "CSS \(measureValueString(CGFloat(m.widthPx) / cssScale)) × \(measureValueString(CGFloat(m.heightPx) / cssScale)) px · x \(measureValueString(CGFloat(m.originX) / cssScale)), y \(measureValueString(CGFloat(m.originY) / cssScale))"
            : nil
        let infoAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let cssAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: coral.blended(withFraction: 0.35, of: .white) ?? coral,
        ]
        let line1 = NSAttributedString(string: line1Text, attributes: infoAttrs)
        let line2 = line2Text.map { NSAttributedString(string: $0, attributes: cssAttrs) }
        let line1Size = line1.size(), line2Size = line2?.size() ?? .zero
        let padX: CGFloat = 8, padY: CGFloat = 5
        let infoW = max(line1Size.width, line2Size.width) + padX * 2
        let infoH = line1Size.height + (line2 == nil ? 0 : line2Size.height) + padY * 2
        var info = NSRect(x: cx + 14, y: cy + 16, width: infoW, height: infoH)
        if info.maxX > bounds.maxX - 8 { info.origin.x = cx - 14 - infoW }
        if info.maxY > bounds.maxY - 8 { info.origin.y = cy - 16 - infoH }
        if info.minX < 8 { info.origin.x = 8 }
        if info.minY < 8 { info.origin.y = 8 }
        NSColor.black.withAlphaComponent(0.78).setFill()
        let infoPath = NSBezierPath(roundedRect: info, xRadius: 6, yRadius: 6)
        infoPath.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        infoPath.lineWidth = 0.75
        infoPath.stroke()
        line1.draw(at: NSPoint(x: info.minX + padX, y: info.minY + padY))
        line2?.draw(at: NSPoint(x: info.minX + padX, y: info.minY + padY + line1Size.height))
    }

    private static let caliperBadgeAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold),
        .foregroundColor: NSColor.white,
    ]

    private func caliperBadgeSize(_ text: String) -> CGSize {
        let size = (text as NSString).size(withAttributes: Self.caliperBadgeAttrs)
        return CGSize(width: ceil(size.width + 12), height: 19)
    }

    private func drawCaliperBadge(rect: NSRect, text: String, background: NSColor) {
        background.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        let size = (text as NSString).size(withAttributes: Self.caliperBadgeAttrs)
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                withAttributes: Self.caliperBadgeAttrs)
    }

    private func drawOCRSelection() {
        // 顶部提示
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let string = NSAttributedString(string: L("拖拽框选要识别的文字（Esc 取消）"), attributes: attrs)
        let textSize = string.size()
        let pad: CGFloat = 8
        let box = NSRect(x: bounds.midX - textSize.width / 2 - pad, y: 10,
                         width: textSize.width + pad * 2, height: textSize.height + pad * 1.5)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8).fill()
        string.draw(at: NSPoint(x: box.minX + pad, y: box.minY + pad * 0.75))

        // 选区边框
        if let ocrRect {
            let viewRect = NSRect(origin: viewPoint(ocrRect.origin),
                                  size: CGSize(width: ocrRect.width * displayScale, height: ocrRect.height * displayScale))
            let border = NSBezierPath(rect: viewRect)
            border.lineWidth = 1.5
            let pattern: [CGFloat] = [5, 3]
            border.setLineDash(pattern, count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke()
            border.stroke()
        }
    }

    private func drawSelection(_ a: Annotation) {
        let box = boundingBox(a)
        let viewRect = NSRect(origin: viewPoint(box.origin),
                              size: CGSize(width: box.width * displayScale, height: box.height * displayScale))
        let border = NSBezierPath(rect: viewRect)
        border.lineWidth = 1
        let pattern: [CGFloat] = [4, 3]
        border.setLineDash(pattern, count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        border.stroke()
        // A number's handle is its body. Drawing the usual white handle on top
        // of it hides the digit until the next repaint. Text uses four corner
        // handles so its wrapping width can be adjusted directly.
        let handles = a.tool == .number ? [] : handlePoints(a)
        for hp in handles {
            let vp = viewPoint(hp)
            let handle = NSBezierPath(ovalIn: NSRect(x: vp.x - 5, y: vp.y - 5, width: 10, height: 10))
            NSColor.white.setFill()
            handle.fill()
            NSColor.controlAccentColor.setStroke()
            handle.lineWidth = 1.5
            handle.stroke()
        }
    }

    // MARK: 马赛克

    private func mosaicImage(region: CGRect, style: MosaicStyle, strength: CGFloat) -> NSImage? {
        guard region.width >= 4, region.height >= 4, let source = sourceImage(for: region) else { return nil }
        guard let cg = Self.mosaicCGImage(source: source, style: style, strength: strength,
                                          context: ciContext) else { return nil }
        return NSImage(cgImage: cg, size: region.size)
    }

    private static func mosaicCGImage(source: CGImage, style: MosaicStyle, strength: CGFloat,
                                      context: CIContext) -> CGImage? {
        guard let output = mosaicCIImage(source: CIImage(cgImage: source), style: style, strength: strength) else {
            return nil
        }
        return context.createCGImage(output, from: output.extent)
    }

    static func mosaicImage(source: CIImage, style: MosaicStyle, strength: CGFloat) -> CIImage? {
        mosaicCIImage(source: source, style: style, strength: strength)
    }

    private static func mosaicCIImage(source: CIImage, style: MosaicStyle, strength: CGFloat) -> CIImage? {
        let extent = source.extent
        let factor = min(10, max(1, strength))
        let output: CIImage?
        switch style {
        case .pixelate:
            let filter = CIFilter.pixellate()
            filter.inputImage = source
            filter.scale = Float(max(4, extent.width * factor / 96))
            filter.center = CGPoint(x: extent.midX, y: extent.midY)
            output = filter.outputImage
        case .blur:
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = source.clampedToExtent()
            filter.radius = Float(max(2, extent.width * factor / 120))
            output = filter.outputImage?.cropped(to: extent)
        case .hexagon:
            let filter = CIFilter.hexagonalPixellate()
            filter.inputImage = source
            filter.scale = Float(max(4, extent.width * factor / 96))
            filter.center = CGPoint(x: extent.midX, y: extent.midY)
            output = filter.outputImage
        }
        return output?.cropped(to: extent)
    }

    /// Renders annotations into a transparent image for video composition.
    /// Coordinates are source-image pixels, matching the normal editor model.
    static func renderedAnnotationsImage(annotations: [Annotation], size: CGSize) -> CGImage? {
        guard size.width >= 1, size.height >= 1,
              annotations.contains(where: { $0.tool != .mosaic }) else { return nil }
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: width, height: height))
        canvas.showsBaseImage = false
        canvas.annotations = annotations.filter { $0.tool != .mosaic }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB,
                                            bitmapFormat: .alphaFirst, bytesPerRow: width * 4,
                                            bitsPerPixel: 32) else { return nil }
        canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
        return bitmap.cgImage
    }

    /// 取区域像素：优先底图裁剪；否则向覆盖层要「窗口之下」的截图。
    private func sourceImage(for region: CGRect) -> CGImage? {
        let rect = region.integral
        if let baseImage {
            // CGImage.cropping 为左上原点，与图片坐标一致，不要翻转
            return baseImage.cropping(to: rect)
        }
        return captureSource?(rect)
    }
}
