// [INPUT]: 依赖 ColorPaletteView、AppKit 浮层与 SwiftUI 绑定。
// [OUTPUT]: 提供共享色点按钮和 SwiftUI 适配器。
// [POS]: 图片、桌面、视频标注与水印的唯一选色入口。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

final class ColorPickerButton: NSButton, NSPopoverDelegate {
    var selectedColor: NSColor = .systemRed {
        didSet { updateAppearance(); palette?.synchronize(selectedColor) }
    }
    var onSelect: ((NSColor) -> Void)?
    var onEditingChange: ((Bool) -> Void)?
    private(set) var popover: NSPopover?
    private var palette: ColorPaletteView?

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        title = ""
        target = self
        action = #selector(showColors)
        toolTip = L("选择颜色")
        setAccessibilityLabel(L("选择颜色"))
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
        if popover?.isShown == true { closePalette(); return }
        guard window != nil else { return }
        let palette = ColorPaletteView(color: selectedColor)
        palette.onSelect = { [weak self] color in
            guard let self else { return }
            self.selectedColor = color
            self.onSelect?(color)
        }
        palette.onEditingChange = { [weak self] active in self?.onEditingChange?(active) }
        let controller = NSViewController()
        controller.view = palette
        let popover = NSPopover()
        popover.behavior = .transient
        // AppKit ignores close requests during its opening animation.
        // Color editing needs immediate Escape and session teardown.
        popover.animates = false
        popover.contentViewController = controller
        popover.contentSize = palette.frame.size
        popover.delegate = self
        self.palette = palette
        self.popover = popover
        popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        // Frozen screenshots and live annotations live above normal windows.
        // Keep the app-owned palette with its source without hiding the canvas.
        if let owner = window, let panel = palette.window {
            panel.level = NSWindow.Level(rawValue: owner.level.rawValue + 1)
        }
    }

    func closePalette() { popover?.close() }

    func popoverShouldClose(_ popover: NSPopover) -> Bool { true }

    func popoverWillClose(_ notification: Notification) { palette?.finishEditing() }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        popover = nil
        palette = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { closePalette() }
        super.viewWillMove(toWindow: newWindow)
    }
}

struct ColorPickerControl: NSViewRepresentable {
    @Binding var color: NSColor
    var onEditingChange: (Bool) -> Void = { _ in }

    func makeNSView(context: Context) -> ColorPickerButton { ColorPickerButton() }

    func updateNSView(_ view: ColorPickerButton, context: Context) {
        view.selectedColor = color
        view.onSelect = { color = $0 }
        view.onEditingChange = onEditingChange
    }

    static func dismantleNSView(_ view: ColorPickerButton, coordinator: ()) { view.closePalette() }
}
