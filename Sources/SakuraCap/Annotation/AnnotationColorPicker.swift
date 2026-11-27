import AppKit

/// An app-owned color menu; unlike NSColorWell it never opens the shared NSColorPanel.
final class AnnotationColorPicker: NSButton {
    var selectedColor: NSColor = .systemRed { didSet { updateAppearance() } }
    var onSelect: ((NSColor) -> Void)?
    var willPresentDialog: (() -> Void)?
    var didDismissDialog: (() -> Void)?

    private static let swatches: [(String, NSColor)] = [
        (L("红色"), .systemRed), (L("橙色"), .systemOrange), (L("黄色"), .systemYellow),
        (L("绿色"), .systemGreen), (L("青色"), .systemTeal), (L("蓝色"), .systemBlue),
        (L("紫色"), .systemPurple), (L("粉色"), .systemPink), (L("白色"), .white),
        (L("灰色"), .systemGray), (L("黑色"), .black)
    ]

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        title = ""
        target = self
        action = #selector(showColors)
        toolTip = L("标注颜色")
        setAccessibilityLabel(L("标注颜色"))
        widthAnchor.constraint(equalToConstant: 34).isActive = true
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func updateAppearance() {
        let color = selectedColor
        image = NSImage(size: NSSize(width: 17, height: 17), flipped: false) { rect in
            let path = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            color.setFill()
            path.fill()
            SettingsAppearance.border.setStroke()
            path.lineWidth = SettingsAppearance.borderWidth
            path.stroke()
            return true
        }
        imagePosition = .imageOnly
    }

    @objc private func showColors() {
        let menu = NSMenu()
        for (index, swatch) in Self.swatches.enumerated() {
            let item = NSMenuItem(title: swatch.0, action: #selector(chooseColor(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
                swatch.1.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                return true
            }
            let selectedHex = selectedColor.hexString.uppercased()
            item.state = selectedHex == swatch.1.hexString.uppercased() ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let hexCode = selectedColor.hexString.uppercased()
        let matchesPreset = Self.swatches.contains { $0.1.hexString.uppercased() == hexCode }
        let customTitle = matchesPreset ? "HEX…" : "HEX (\(hexCode))…"
        let custom = NSMenuItem(title: customTitle, action: #selector(enterHex), keyEquivalent: "")
        custom.target = self
        menu.addItem(custom)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
    }

    @objc private func chooseColor(_ item: NSMenuItem) {
        guard Self.swatches.indices.contains(item.tag) else { return }
        select(Self.swatches[item.tag].1)
    }

    @objc private func enterHex() {
        var draft = selectedColor.usingColorSpace(.sRGB).map {
            String(format: "#%02X%02X%02X", Int(($0.redComponent * 255).rounded()),
                   Int(($0.greenComponent * 255).rounded()), Int(($0.blueComponent * 255).rounded()))
        } ?? ""
        var errorNote: String?
        while true {
            let alert = NSAlert()
            alert.messageText = L("输入颜色 HEX")
            alert.informativeText = errorNote ?? "#RRGGBB"
            alert.addButton(withTitle: L("确定"))
            alert.addButton(withTitle: L("取消"))
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 210, height: 24))
            field.stringValue = draft
            alert.accessoryView = field
            willPresentDialog?()
            let response = alert.runModal()
            didDismissDialog?()
            guard response == .alertFirstButtonReturn else { return }
            draft = field.stringValue
            let hex = draft.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
            if hex.count == 6, let value = UInt32(hex, radix: 16) {
                select(NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255,
                               green: CGFloat((value >> 8) & 0xff) / 255,
                               blue: CGFloat(value & 0xff) / 255, alpha: 1))
                return
            }
            errorNote = L("格式无效，请输入 6 位 HEX（如 #FF3B30）")
        }
    }

    private func select(_ color: NSColor) {
        selectedColor = color
        onSelect?(color)
    }
}
