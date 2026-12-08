// [INPUT]: 依赖窗口呈现策略、Lucide 原生图标与模态确认入口。
// [OUTPUT]: 执行窗口生命周期、矢量绘制与模态呈现断言。
// [POS]: verify_window_presentation.sh 的原生界面回归入口。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

func L(_ key: String) -> String { key }

@main
@MainActor
enum WindowPresentationChecks {
    private static var checks = 0

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            verifyIcons()
            await verifyWindows()
            verifyAlerts()
            print("Window presentation regressions passed: \(checks) assertions")
            exit(0)
        }
        app.run()
    }

    private static func rasterize(_ image: NSImage, size: Int = 32) -> NSBitmapImageRep {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    private static func verifyIcons() {
        for icon in LucideIcon.allCases {
            for size in [12, 16, 24] {
                let image = icon.image(size: CGFloat(size), accessibilityDescription: icon.rawValue)
                check(image.isTemplate, "AppKit must tint \(icon) using the control's state")
                check(image.size == NSSize(width: size, height: size), "Native icon size must be explicit")
                check(image.accessibilityDescription == icon.rawValue, "Controls retain their accessible description")
                check(image.representations.contains { $0 is NSPDFImageRep }, "\(icon) must retain its vector representation")
                let bitmap = rasterize(image, size: size * 2)
                let visible = (0..<bitmap.pixelsWide).contains { x in
                    (0..<bitmap.pixelsHigh).contains { y in bitmap.colorAt(x: x, y: y)!.alphaComponent > 0.5 }
                }
                check(visible, "\(icon) must render at \(size) points")
            }
        }
        let first = LucideIcon.copy.image(size: 12, accessibilityDescription: "first")
        let second = LucideIcon.copy.image(size: 24, accessibilityDescription: "second")
        first.size = NSSize(width: 8, height: 8)
        check(second.size == NSSize(width: 24, height: 24) && second.accessibilityDescription == "second",
              "Cached vectors must not leak size or accessibility mutations between controls")
        for (outline, filled) in [(LucideIcon.circle, LucideIcon.circleFilled),
                                   (.rectangleHorizontal, .rectangleHorizontalFilled)] {
            check(rasterize(outline.image()).colorAt(x: 16, y: 16)!.alphaComponent < 0.05,
                  "Outline shape controls must retain a transparent center")
            check(rasterize(filled.image()).colorAt(x: 16, y: 16)!.alphaComponent > 0.95,
                  "Filled shape controls must remain distinguishable")
        }
        for color in [NSColor.red, .white, .systemYellow] {
            let image = LucideIcon.aperture.tintedImage(color, size: 17, accessibilityDescription: "Sakura-Cap")
            check(!image.isTemplate && image.size == NSSize(width: 17, height: 17),
                  "Menu bar state colors must retain the compact icon size")
            check(image.accessibilityDescription == "Sakura-Cap", "The menu bar retains its accessible name")
            let bitmap = rasterize(image)
            let expected = color.usingColorSpace(.sRGB)!
            let samples = (0..<32).flatMap { x in
                (0..<32).compactMap { y -> NSColor? in
                    guard let sample = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          sample.alphaComponent > 0.9 else { return nil }
                    return sample
                }
            }
            check(!samples.isEmpty && samples.allSatisfy {
                abs($0.redComponent - expected.redComponent) < 0.03 &&
                abs($0.greenComponent - expected.greenComponent) < 0.03 &&
                abs($0.blueComponent - expected.blueComponent) < 0.03
            }, "Tinted vector drawing must preserve the recording state color")
        }
        if let directory = ProcessInfo.processInfo.environment["SAKURA_ICON_PREVIEW_DIR"] {
            writeIconPreviews(to: directory)
        }
    }

    private static func writeIconPreviews(to directory: String) {
        try! FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let icons = LucideIcon.allCases
        let columns = 8
        let size = NSSize(width: 960, height: CGFloat((icons.count + columns - 1) / columns) * 76 + 40)
        for dark in [false, true] {
            let image = NSImage(size: size, flipped: true) { rect in
                (dark ? NSColor(calibratedWhite: 0.07, alpha: 1) : .white).setFill()
                rect.fill()
                for (index, icon) in icons.enumerated() {
                    let x = CGFloat(index % columns) * 120 + 12
                    let y = CGFloat(index / columns) * 76 + 20
                    let color: NSColor = dark ? .white : .black
                    icon.tintedImage(color, size: 24).draw(in: NSRect(x: x + 36, y: y, width: 24, height: 24))
                    icon.tintedImage(color, size: 12).draw(in: NSRect(x: x + 66, y: y + 12, width: 12, height: 12))
                    (icon.rawValue as NSString).draw(in: NSRect(x: x, y: y + 32, width: 112, height: 28),
                        withAttributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: color])
                }
                return true
            }
            let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
            let path = URL(fileURLWithPath: directory).appendingPathComponent("lucide-\(dark ? "dark" : "light").png")
            try! bitmap.representation(using: .png, properties: [:])!.write(to: path)
        }
    }

    private static func makeWindow(_ title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 280),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        return window
    }

    private static func verifyWindows() async {
        let window = makeWindow("Test document")
        defer { window.close() }
        WindowPresentation.configure(window, supportsFullScreen: true)
        WindowPresentation.configure(window, supportsFullScreen: true)
        check(window.level == .normal, "Documents must start at the normal level")
        check(window.collectionBehavior == [.fullScreenPrimary], "Documents must not join all Spaces or other apps' fullscreen")
        check(window.styleMask.contains(.miniaturizable), "Documents must allow minimization")
        check(window.titlebarAccessoryViewControllers.count == 1, "Repeated registration must not duplicate pin controls")
        let accessory = window.titlebarAccessoryViewControllers[0]
        let pin = accessory.view.subviews.compactMap { $0 as? NSButton }.first!
        check(pin.identifier?.rawValue == "windowPinToggle" && pin.state == .off, "Pinning must be explicit and off by default")
        pin.performClick(nil)
        check(WindowPresentation.isPinned(window) && window.level == .floating, "Pin button must enable floating")
        check(!window.collectionBehavior.contains(.canJoinAllSpaces), "Pinning must not silently join every Space")
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        check(window.level == .normal && !pin.isEnabled, "Fullscreen must suspend floating")
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        check(window.level == .floating && pin.isEnabled, "Fullscreen exit must restore explicit pinning")
        WindowPresentation.setFullScreen(true, for: window)
        WindowPresentation.setFullScreen(false, for: window)
        check(window.level == .floating, "Failed fullscreen entry must restore explicit pinning")
        pin.performClick(nil)
        check(!WindowPresentation.isPinned(window) && window.level == .normal, "Unpinning must restore the normal level")
        window.makeKeyAndOrderFront(nil)
        check(WindowPresentation.openedWindows.contains(window), "Open documents must be recoverable from the menu")
        window.miniaturize(nil)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(window.isMiniaturized && WindowPresentation.openedWindows.contains(window), "Minimized documents must remain recoverable")
        let menu = WindowPresentation.windowsMenuItem().submenu!
        let index = menu.items.firstIndex { ($0.representedObject as? NSWindow) === window }!
        menu.performActionForItem(at: index)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(!window.isMiniaturized && window.isVisible && window.level == .normal, "Window menu must restore without pinning")
        window.close()
        check(!WindowPresentation.openedWindows.contains(window), "Closed retained documents must not appear in the menu")
        window.makeKeyAndOrderFront(nil)
        check(WindowPresentation.openedWindows.contains(window), "Reopening retained documents must restore their menu entry")

        let overlay = makeWindow("Capture overlay")
        overlay.level = .screenSaver
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        overlay.orderFront(nil)
        defer { overlay.close() }
        check(!WindowPresentation.openedWindows.contains(overlay), "Capture overlays must not be registered as documents")
        check(overlay.level == .screenSaver, "The document policy must not change capture overlays")

        let progress = makeWindow("Background progress")
        defer { progress.close() }
        WindowPresentation.configure(progress, allowsPinning: false)
        check(progress.level == .normal && progress.titlebarAccessoryViewControllers.isEmpty,
              "Background progress must not float or require a pin control")
    }

    private static func verifyAlerts() {
        let owner = makeWindow("Alert owner")
        WindowPresentation.configure(owner)
        owner.makeKeyAndOrderFront(nil)
        defer { owner.close() }
        for pinned in [false, true] {
            WindowPresentation.setPinned(pinned, for: owner)
            let alert = NSAlert()
            alert.messageText = "Document confirmation"
            alert.addButton(withTitle: "OK")
            dismiss(alert) {
                check(alert.window.sheetParent === owner, "Document confirmations must be attached sheets")
                check(alert.window.level < .screenSaver, "Document sheets must never use the capture-overlay level")
            }
            check(runModalAlert(alert, for: owner) == .alertFirstButtonReturn, "Sheet must preserve synchronous response semantics")
            check(owner.level == (pinned ? .floating : .normal), "Closing a sheet must not alter the owner's pin setting")
        }
        owner.orderOut(nil)
        let alert = NSAlert()
        alert.addButton(withTitle: "OK")
        let originalLevel = alert.window.level
        dismiss(alert) {
            check(alert.window.sheetParent == nil && alert.window.level == .modalPanel, "Standalone alerts must use an ordinary modal level")
        }
        check(runModalAlert(alert, for: owner) == .alertFirstButtonReturn, "Standalone response must be preserved")
        check(alert.window.level == originalLevel, "Standalone alert level must be restored")

        let overlay = makeWindow("Active capture")
        overlay.level = .screenSaver + 2
        overlay.orderFront(nil)
        defer { overlay.close() }
        let captureAlert = NSAlert()
        captureAlert.addButton(withTitle: "OK")
        let captureLevel = captureAlert.window.level
        dismiss(captureAlert) {
            check(captureAlert.window.level > overlay.level, "An overlay alert must be above its own overlay (alert \(captureAlert.window.level.rawValue), overlay \(overlay.level.rawValue))")
        }
        check(runModalAlert(captureAlert, for: overlay) == .alertFirstButtonReturn, "Capture alert must remain operable")
        check(captureAlert.window.level == captureLevel, "Temporary capture elevation must be restored")
    }

    private static func dismiss(_ alert: NSAlert, inspect: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                inspect()
                alert.buttons[0].performClick(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        RunLoop.main.add(timer, forMode: .common)
    }
}
