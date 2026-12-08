// [INPUT]: 依赖共享选色器、标注画布和文字水印编辑器。
// [OUTPUT]: 验证颜色映射、最近色、连续撤销与水印模式布局。
// [POS]: 原地截图回归的中英文选色与水印验证组。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

@MainActor
enum ColorPaletteChecks {
    private static var count = 0
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        count += 1
    }
    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    static func run(image: CGImage) async -> Int {
        let domain = "com.sakura.color-checks.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        verifyColors(defaults, domain: domain)
        verifyDragging(image: image, recent: RecentColors(defaults: defaults))
        await verifyWatermark(image: image)
        await verifyDesktop()
        print("Shared color palette regressions passed: \(count) assertions")
        return count
    }

    private static func verifyColors(_ defaults: UserDefaults, domain: String) {
        for (hue, hex) in [(0.0, "#FF0000"), (1.0 / 6, "#FFFF00"), (2.0 / 6, "#00FF00"),
                           (0.5, "#00FFFF"), (4.0 / 6, "#0000FF"), (5.0 / 6, "#FF00FF"), (1.0, "#FF0000")] {
            var selection = ColorSelection(.red)
            selection.setHue(hue)
            check(selection.color.hexString == hex, "Hue sectors must produce sRGB \(hex)")
        }
        var selection = ColorSelection(NSColor(hex: "#007AFF")!)
        let hue = selection.hue
        selection.synchronize(.black)
        check(selection.hue == hue && selection.brightness == 0, "Black preserves the current hue")
        selection.synchronize(.white)
        check(selection.hue == hue && selection.saturation == 0, "Achromatic colors preserve the current hue")
        selection.setPlane(saturation: 2, brightness: -1)
        selection.setHue(-1)
        check(selection.saturation == 1 && selection.brightness == 0 && selection.hue == 0, "Color values are clamped")
        for hex in ["#123456", "#FF9500", "#FFFFFF", "#1C1C1E"] {
            check(ColorSelection(NSColor(hex: hex)!).color.hexString == hex, "Custom colors survive a full HSV round trip")
        }
        let recent = RecentColors(defaults: defaults)
        let other = RecentColors(defaults: defaults)
        for (_, color) in ColorPaletteView.commonColors { recent.record(color) }
        check(recent.colors.count == 6 && recent.colors.first?.hexString == "#FFFFFF", "Recent colors retain the last six choices")
        recent.record(NSColor(hex: "#007AFF")!)
        check(recent.colors.first?.hexString == "#007AFF" && Set(recent.colors.map(\.hexString)).count == 6,
              "Choosing a recent color moves it to the front without duplicating it")
        check(other.colors.map(\.hexString) == recent.colors.map(\.hexString), "Every palette sees the same persisted recent colors")
        let reloaded = RecentColors(defaults: UserDefaults(suiteName: domain)!)
        check(reloaded.colors.map(\.hexString) == recent.colors.map(\.hexString), "Reloading preferences restores the last six colors")
    }

    private static func event(_ type: NSEvent.EventType, _ point: CGPoint, in view: NSView) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                          windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private static func verifyDragging(image: CGImage, recent: RecentColors) {
        let canvas = AnnotationCanvas(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        canvas.baseImage = image
        canvas.annotations = [.init(tool: .rectangle, points: [CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 60)], color: .red)]
        canvas.selectedIndex = 0
        canvas.watermark = WatermarkConfiguration()
        let palette = ColorPaletteView(color: .red, recentColors: recent)
        let window = NSWindow(contentRect: palette.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = palette
        defer { window.close() }
        palette.onSelect = canvas.applyColor
        palette.onEditingChange = canvas.setColorEditing
        let plane = descendants(palette).compactMap { $0 as? ColorGradientControl }.first { $0.kind == .plane }!
        let hue = descendants(palette).compactMap { $0 as? ColorGradientControl }.first { $0.kind == .hue }!
        let previousRecent = recent.colors.map(\.hexString)
        plane.mouseDown(with: event(.leftMouseDown, CGPoint(x: 80, y: 20), in: plane))
        for x in stride(from: 100, through: 180, by: 20) {
            plane.mouseDragged(with: event(.leftMouseDragged, CGPoint(x: x, y: 45), in: plane))
        }
        let finalColor = canvas.annotations[0].color.hexString
        check(finalColor != "#FF0000" && canvas.colorEditing, "Dragging the plane previews the color before mouse-up")
        check(recent.colors.map(\.hexString) == previousRecent, "Intermediate drag colors never displace recent choices")
        plane.mouseUp(with: event(.leftMouseUp, CGPoint(x: 180, y: 45), in: plane))
        check(!canvas.colorEditing && recent.colors.first?.hexString == finalColor, "Mouse-up stores only the final color")
        check(canvas.watermark?.colorHex == "#FFFFFF", "Annotation colors never change the watermark")
        canvas.undo()
        check(canvas.annotations[0].color.hexString == "#FF0000" && !canvas.canUndo, "A whole color drag takes exactly one undo")
        canvas.redo()
        check(canvas.annotations[0].color.hexString == finalColor, "Redo restores the last drag color")
        canvas.selectedIndex = 0
        hue.mouseDown(with: event(.leftMouseDown, CGPoint(x: 120, y: 9), in: hue))
        hue.mouseUp(with: event(.leftMouseUp, CGPoint(x: 140, y: 9), in: hue))
        canvas.undo()
        check(canvas.annotations[0].color.hexString == finalColor, "A second gesture has its own undo boundary")
        canvas.undo()
        check(canvas.annotations[0].color.hexString == "#FF0000" && !canvas.canUndo, "Independent gestures leave no redundant undo entries")
        canvas.beginWatermarkEditing()
        canvas.selectedIndex = 0
        canvas.setColorEditing(true)
        canvas.applyColor(NSColor(hex: "#FFFFFF")!)
        check(!canvas.canUndo && canvas.annotations[0].color.hexString == "#FF0000", "Rechoosing the watermark color cannot edit an annotation")
        for hex in ["#123456", "#654321", "#1565FF"] { canvas.applyColor(NSColor(hex: hex)!) }
        canvas.setColorEditing(false)
        canvas.undo()
        check(canvas.watermark?.colorHex == "#FFFFFF" && canvas.annotations[0].color.hexString == "#FF0000" && !canvas.canUndo,
              "Watermark drag undo preserves annotations and uses one snapshot")
        check(!descendants(palette).contains { ($0 as? NSTextField)?.isEditable == true }, "The palette has no editable color codes")
        palette.synchronize(.red)
        palette.layoutSubtreeIfNeeded()
        let bitmap = plane.bitmapImageRepForCachingDisplay(in: plane.bounds)!
        plane.cacheDisplay(in: plane.bounds, to: bitmap)
        func pixel(_ x: CGFloat, _ y: CGFloat) -> NSColor {
            bitmap.colorAt(x: Int(x * CGFloat(bitmap.pixelsWide) / plane.bounds.width),
                           y: Int(y * CGFloat(bitmap.pixelsHigh) / plane.bounds.height))!.usingColorSpace(.sRGB)!
        }
        let white = pixel(4, 4), red = pixel(plane.bounds.width - 4, 4), black = pixel(80, plane.bounds.height - 4)
        check(white.redComponent > 0.85 && white.greenComponent > 0.85, "Plane top-left renders white")
        check(red.redComponent > 0.85 && red.redComponent > red.greenComponent * 2
              && red.redComponent > red.blueComponent * 2, "Plane top-right renders the current hue under the display profile")
        check(black.redComponent < 0.1 && black.greenComponent < 0.1, "Plane bottom renders black in flipped coordinates")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            save(palette, name: "palette-\(appearance.rawValue)")
        }
    }

    private static func verifyWatermark(image: CGImage) async {
        let editor = AnnotationEditorWindow(image: image, suggestedName: "watermark.png", source: .existingFile) { _ in }
        editor.makeKeyAndOrderFront(nil)
        let views = descendants(editor.contentView!)
        let canvas = views.compactMap { $0 as? AnnotationCanvas }.first!
        let mode = views.compactMap { $0 as? NSSegmentedControl }.first { $0.identifier?.rawValue == "watermark.mode" }!
        var config = WatermarkConfiguration()
        config.text = "Sakura"
        config.colorHex = "#1565FF"
        config.fontSize = 18
        config.rotation = -20
        config.customPosition = CGPoint(x: 0.3, y: 0.4)
        canvas.applyWatermark(config)
        canvas.beginWatermarkEditing()
        canvas.onChange?()
        let single = canvas.renderedImage()!
        mode.selectedSegment = 1
        mode.sendAction(mode.action!, to: mode.target)
        var tiled = config
        tiled.mode = .tiled
        check(canvas.watermark == tiled, "Mode changes preserve text, color, size, rotation and single position")
        let full = canvas.renderedImage()!
        check(single.width == full.width && (single.dataProvider!.data! as Data) != (full.dataProvider!.data! as Data),
              "Full-screen mode changes actual exported pixels")
        canvas.undo()
        check(canvas.watermark == config && mode.selectedSegment == 0, "Mode undo restores the model and the segmented control")
        canvas.redo()
        check(canvas.watermark == tiled && mode.selectedSegment == 1, "Mode redo restores full-screen editing")
        for width: CGFloat in [900, 1180] {
            editor.setContentSize(NSSize(width: width, height: 600))
            try? await Task.sleep(nanoseconds: 200_000_000)
            editor.contentView!.layoutSubtreeIfNeeded()
            for control in views.compactMap({ $0 as? NSControl }).filter({ !$0.isHiddenOrHasHiddenAncestor }) {
                let rect = control.convert(control.bounds, to: editor.contentView)
                check(editor.contentView!.bounds.insetBy(dx: -1, dy: -1).contains(rect), "Visible controls fit a \(width)-point image editor")
            }
            check(mode.bounds.width >= mode.intrinsicContentSize.width - 1, "Localized watermark mode labels remain readable")
        }
        save(editor.contentView!, name: "image-watermark")
        canvas.applyWatermark(nil)
        canvas.endWatermarkEditing()
        canvas.annotations.removeAll()
        editor.close()
    }

    private static func verifyDesktop() async {
        let controller = ScreenAnnotationController.shared
        check(!controller.isActive, "Desktop test starts without a prior session")
        controller.toggle()
        defer { controller.close() }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let toolbar = NSApp.windows.first { $0.isVisible && $0.contentView.map { descendants($0).contains { $0 is ColorPickerButton } } == true }!
        let button = descendants(toolbar.contentView!).compactMap { $0 as? ColorPickerButton }.first!
        button.performClick(nil)
        try? await Task.sleep(nanoseconds: 80_000_000)
        check(button.popover?.isShown == true && controller.isActive, "Desktop annotation opens the shared palette without ending the session")
        let palette = button.popover!.contentViewController!.view
        check(palette.window!.level.rawValue > toolbar.level.rawValue, "Desktop palette sits above its annotation toolbar")
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: palette.window!.windowNumber, context: nil,
                                     characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        check(controller.handleKeyDown(escape) == nil, "Desktop event routing consumes Escape while a palette is open")
        try? await Task.sleep(nanoseconds: 250_000_000)
        check(button.popover == nil && controller.isActive,
              "Escape closes the desktop palette before the session; shown=\(button.popover?.isShown == true), active=\(controller.isActive)")
        button.performClick(nil)
        let popover = button.popover!
        controller.close()
        try? await Task.sleep(nanoseconds: 250_000_000)
        check(!popover.isShown, "Ending desktop annotation closes any open palette")
    }

    private static func save(_ view: NSView, name: String) {
        guard let path = ProcessInfo.processInfo.environment["SAKURA_INLINE_PREVIEW_DIR"], !path.isEmpty,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let folder = URL(fileURLWithPath: path)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("\(name).png"))
    }
}
