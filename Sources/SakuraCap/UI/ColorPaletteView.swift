// [INPUT]: 依赖 ColorSelection、RecentColors 与 SettingsAppearance 颜色令牌。
// [OUTPUT]: 提供常用色、连续色板、色相条和最近色浮层内容。
// [POS]: 共享选色器的原生界面，发出实时颜色与手势边界。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

final class ColorPaletteView: NSView {
    static let size = NSSize(width: 272, height: 322)
    var onSelect: ((NSColor) -> Void)?
    var onEditingChange: ((Bool) -> Void)?
    private(set) var selection: ColorSelection
    private let recentColors: RecentColors
    private let plane = ColorGradientControl(kind: .plane)
    private let hue = ColorGradientControl(kind: .hue)
    private let recentRow = NSStackView()
    private var swatches: [PaletteSwatch] = []
    private var editing = false

    static var commonColors: [(String, NSColor)] {
        [(L("红色"), "#FF3B30"), (L("橙色"), "#FF9500"), (L("黄色"), "#FFCC00"),
         (L("绿色"), "#34C759"), (L("蓝色"), "#007AFF"), (L("紫色"), "#AF52DE"),
         (L("黑色"), "#1C1C1E"), (L("白色"), "#FFFFFF")].map { ($0.0, NSColor(hex: $0.1)!) }
    }

    init(color: NSColor, recentColors: RecentColors = .shared) {
        selection = ColorSelection(color)
        self.recentColors = recentColors
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        identifier = NSUserInterfaceItemIdentifier("color.palette")
        addLabel(L("常用颜色"), y: 12)
        let commonRow = NSStackView()
        commonRow.frame = NSRect(x: 14, y: 36, width: 244, height: 24)
        commonRow.spacing = 7
        for (label, color) in Self.commonColors {
            let button = makeSwatch(color: color, label: label)
            commonRow.addArrangedSubview(button)
        }
        addSubview(commonRow)
        plane.frame = NSRect(x: 14, y: 74, width: 244, height: 144)
        hue.frame = NSRect(x: 14, y: 232, width: 244, height: 18)
        plane.identifier = NSUserInterfaceItemIdentifier("color.plane")
        hue.identifier = NSUserInterfaceItemIdentifier("color.hue")
        for control in [plane, hue] {
            control.onEditingChange = { [weak self] active in
                if active { self?.beginEditing() } else { self?.finishEditing() }
            }
            addSubview(control)
        }
        plane.onSelect = { [weak self] x, y in
            guard let self else { return }
            self.selection.setPlane(saturation: x, brightness: 1 - y)
            self.publish()
        }
        hue.onSelect = { [weak self] x, _ in
            guard let self else { return }
            self.selection.setHue(x)
            self.publish()
        }
        addLabel(L("最近使用"), y: 266)
        recentRow.frame = NSRect(x: 14, y: 290, width: 244, height: 24)
        recentRow.spacing = 8
        addSubview(recentRow)
        refreshRecentColors()
        refreshControls()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func addLabel(_ text: String, y: CGFloat) {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = SettingsAppearance.secondary
        label.frame = NSRect(x: 14, y: y, width: 244, height: 18)
        addSubview(label)
    }

    private func makeSwatch(color: NSColor, label: String) -> PaletteSwatch {
        let button = PaletteSwatch(color: color, label: label)
        button.onSelect = { [weak self] in
            guard let self else { return }
            self.beginEditing()
            self.selection.synchronize(color)
            self.publish()
            self.finishEditing()
        }
        swatches.append(button)
        return button
    }

    private func refreshRecentColors() {
        let old = recentRow.arrangedSubviews
        swatches.removeAll { old.contains($0) }
        old.forEach { recentRow.removeArrangedSubview($0); $0.removeFromSuperview() }
        let colors = recentColors.colors
        for (index, color) in colors.enumerated() {
            let label = String(format: L("最近颜色 %d"), index + 1)
            recentRow.addArrangedSubview(makeSwatch(color: color, label: label))
        }
        if colors.isEmpty {
            let label = NSTextField(labelWithString: L("选择后会保留最近用色"))
            label.font = NSFont.systemFont(ofSize: 12)
            label.textColor = SettingsAppearance.secondary
            recentRow.addArrangedSubview(label)
        }
    }

    func synchronize(_ color: NSColor) {
        guard selection.color.hexString != color.hexString else { return }
        selection.synchronize(color)
        refreshControls()
    }

    private func publish() {
        refreshControls()
        onSelect?(selection.color)
    }

    private func refreshControls() {
        plane.selection = selection
        hue.selection = selection
        for swatch in swatches {
            swatch.isChosen = swatch.color.hexString == selection.color.hexString
        }
    }

    private func beginEditing() {
        guard !editing else { return }
        editing = true
        onEditingChange?(true)
    }

    func finishEditing() {
        guard editing else { return }
        editing = false
        recentColors.record(selection.color)
        refreshRecentColors()
        refreshControls()
        onEditingChange?(false)
    }
}

private final class PaletteSwatch: NSButton {
    let color: NSColor
    var isChosen = false { didSet { needsDisplay = true; setAccessibilityValue(isChosen ? 1 : 0) } }
    var onSelect: (() -> Void)?

    init(color: NSColor, label: String) {
        self.color = color
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setAccessibilityLabel(label)
        toolTip = label
        target = self
        action = #selector(choose)
        widthAnchor.constraint(equalToConstant: 24).isActive = true
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func choose() { onSelect?() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
        color.setFill()
        path.fill()
        SettingsAppearance.border.setStroke()
        path.lineWidth = 1
        path.stroke()
        if isChosen {
            SettingsAppearance.focus.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 7, yRadius: 7)
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }
}

final class ColorGradientControl: NSControl {
    enum Kind { case plane, hue }
    let kind: Kind
    var selection = ColorSelection(.red) { didSet { needsDisplay = true } }
    var onSelect: ((CGFloat, CGFloat) -> Void)?
    var onEditingChange: ((Bool) -> Void)?
    private var dragging = false

    init(kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(kind == .plane ? L("深浅与鲜艳程度") : L("色相"))
        focusRingType = .exterior
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).addClip()
        if kind == .plane {
            var pure = selection
            pure.setPlane(saturation: 1, brightness: 1)
            NSGradient(colors: [NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), pure.color],
                       atLocations: nil, colorSpace: .sRGB)!.draw(in: bounds, angle: 0)
            NSGradient(colors: [NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0),
                                NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)], atLocations: nil, colorSpace: .sRGB)!
                .draw(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: bounds.height), options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
        } else {
            let colors = (0...6).map { index -> NSColor in
                var pure = ColorSelection(.red)
                pure.setHue(CGFloat(index) / 6)
                return pure.color
            }
            NSGradient(colors: colors, atLocations: nil, colorSpace: .sRGB)!.draw(in: bounds, angle: 0)
        }
        NSGraphicsContext.restoreGraphicsState()
        let point = kind == .plane
            ? CGPoint(x: selection.saturation * bounds.width, y: (1 - selection.brightness) * bounds.height)
            : CGPoint(x: selection.hue * bounds.width, y: bounds.midY)
        let radius: CGFloat = kind == .plane ? 5 : 7
        let x = min(bounds.maxX - radius, max(radius, point.x))
        let y = min(bounds.maxY - radius, max(radius, point.y))
        let ring = NSBezierPath(ovalIn: NSRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
        NSColor.black.withAlphaComponent(0.6).setStroke()
        ring.lineWidth = 3.5
        ring.stroke()
        NSColor.white.setStroke()
        ring.lineWidth = 2
        ring.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragging = true
        onEditingChange?(true)
        select(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        select(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        select(at: convert(event.locationInWindow, from: nil))
        dragging = false
        onEditingChange?(false)
    }

    private func select(at point: CGPoint) {
        onSelect?(min(1, max(0, point.x / max(1, bounds.width))),
                  min(1, max(0, point.y / max(1, bounds.height))))
    }

    override func keyDown(with event: NSEvent) {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 0.1 : 0.01
        switch event.keyCode {
        case 123: adjust(x: -step, y: 0)
        case 124: adjust(x: step, y: 0)
        case 125: adjust(x: 0, y: step)
        case 126: adjust(x: 0, y: -step)
        default: super.keyDown(with: event)
        }
    }

    private func adjust(x: CGFloat, y: CGFloat) {
        onEditingChange?(true)
        if kind == .hue {
            onSelect?(min(1, max(0, selection.hue + (x == 0 ? -y : x))), 0)
        } else {
            onSelect?(min(1, max(0, selection.saturation + x)), min(1, max(0, 1 - selection.brightness + y)))
        }
        onEditingChange?(false)
    }

    override func accessibilityValue() -> Any? {
        kind == .hue ? Int(selection.hue * 360)
            : String(format: L("鲜艳程度 %d%%，亮度 %d%%"), Int(selection.saturation * 100), Int(selection.brightness * 100))
    }
    override func accessibilityPerformIncrement() -> Bool { adjust(x: 0.01, y: 0); return true }
    override func accessibilityPerformDecrement() -> Bool { adjust(x: -0.01, y: 0); return true }
}
