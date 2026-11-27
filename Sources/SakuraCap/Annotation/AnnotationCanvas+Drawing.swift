import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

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
                      color: annotation.color, lineWidth: annotation.lineWidth)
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
            drawNumber(annotation.text, at: viewPoint(point), color: annotation.color)
        case .mosaic:
            drawMosaic(annotation)
        case .magnifier:
            drawMagnifier(annotation)
        case .crop, .select:
            break
        }
    }

    private func drawArrow(from start: CGPoint, to end: CGPoint, color: NSColor, lineWidth: CGFloat) {
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.move(to: start)
        path.line(to: end)
        color.setStroke()
        path.stroke()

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

    private func drawNumber(_ text: String, at point: CGPoint, color: NSColor) {
        let radius: CGFloat = 18
        let circle = NSBezierPath(ovalIn: NSRect(x: point.x - radius, y: point.y - radius,
                                                 width: radius * 2, height: radius * 2))
        color.setFill()
        circle.fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .bold),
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
        let line = NSBezierPath()
        line.move(to: pa)
        line.line(to: pb)
        line.lineWidth = 2
        line.lineCapStyle = .round
        NSColor.controlAccentColor.setStroke()
        line.stroke()

        for p in [pa, pb] {
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
            NSColor.white.setFill()
            dot.fill()
            NSColor.controlAccentColor.setStroke()
            dot.lineWidth = 2
            dot.stroke()
        }

        let dx = Int((abs(b.x - a.x) * measurementScale).rounded())
        let dy = Int((abs(b.y - a.y) * measurementScale).rounded())
        let distance = Int((hypot(b.x - a.x, b.y - a.y) * measurementScale).rounded())
        let mainAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.8),
        ]
        let main = NSAttributedString(string: "\(distance) px", attributes: mainAttrs)
        let sub = NSAttributedString(string: "Δx \(dx)  Δy \(dy)", attributes: subAttrs)
        let mainSize = main.size(), subSize = sub.size()
        let pad: CGFloat = 7
        let boxW = max(mainSize.width, subSize.width) + pad * 2
        let boxH = mainSize.height + subSize.height + pad * 1.4
        let mid = NSPoint(x: (pa.x + pb.x) / 2, y: (pa.y + pb.y) / 2)
        var box = NSRect(x: mid.x + 12, y: mid.y - boxH / 2, width: boxW, height: boxH)
        if box.maxX > bounds.maxX - 4 { box.origin.x = mid.x - 12 - boxW }
        if box.minY < 4 { box.origin.y = 4 }
        if box.maxY > bounds.maxY - 4 { box.origin.y = bounds.maxY - 4 - boxH }
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        main.draw(at: NSPoint(x: box.minX + pad, y: box.minY + pad * 0.7))
        sub.draw(at: NSPoint(x: box.minX + pad, y: box.minY + pad * 0.7 + mainSize.height))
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
