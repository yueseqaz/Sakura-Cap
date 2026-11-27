import AppKit
import SwiftUI

/// 快捷键录制控件：点击进入录制，支持实时修饰键回显、Esc 退出、Delete 或点右侧「×」清除。
struct HotKeyRecorderView: NSViewRepresentable {
    let action: HotKeyAction

    func makeNSView(context: Context) -> HotKeyCaptureView {
        let view = HotKeyCaptureView()
        view.action = action
        view.onCombo = { combo in
            AppSettings.shared.updateHotKey(action, combo: combo)
            view.needsDisplay = true
        }
        return view
    }

    func updateNSView(_ nsView: HotKeyCaptureView, context: Context) {
        nsView.needsDisplay = true
    }
}

final class HotKeyCaptureView: NSView {
    var action: HotKeyAction = .recordFull
    var onCombo: ((HotKeyCombo?) -> Void)?

    private var isHovered = false
    private var liveModifiers: UInt32 = 0
    private var hoverTrackingArea: NSTrackingArea?
    private var clearButtonRect: NSRect {
        NSRect(x: bounds.maxX - 24, y: (bounds.height - 18) / 2, width: 18, height: 18)
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let focused = window?.firstResponder === self
        if !focused, AppSettings.shared.hotKeys[action] != nil, clearButtonRect.contains(p) {
            onCombo?(nil)
            needsDisplay = true
            return
        }
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override func flagsChanged(with event: NSEvent) {
        guard window?.firstResponder === self else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        liveModifiers = HotKeyManager.carbonModifiers(from: flags)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc 放弃本次录制
            liveModifiers = 0
            window?.makeFirstResponder(nil)
            return
        }
        // Delete / Backspace：清除该快捷键并退出录制态
        if event.keyCode == 51 || event.keyCode == 117 {
            liveModifiers = 0
            onCombo?(nil)
            window?.makeFirstResponder(nil)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let modifiers = HotKeyManager.carbonModifiers(from: flags)
        guard modifiers != 0 else { return } // 必须含修饰键，避免吞掉普通输入
        let glyph = (event.charactersIgnoringModifiers ?? "").uppercased()
        let display = HotKeyManager.modifiersDisplay(modifiers) + glyph
        liveModifiers = 0
        onCombo?(HotKeyCombo(keyCode: UInt32(event.keyCode), modifiers: modifiers, display: display))
        window?.makeFirstResponder(nil)
    }

    override func becomeFirstResponder() -> Bool {
        liveModifiers = 0
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        liveModifiers = 0
        needsDisplay = true
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let focused = window?.firstResponder === self
        let hasCombo = AppSettings.shared.hotKeys[action] != nil
        let radius = SettingsAppearance.controlRadius
        let shape = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        let bg = focused ? SettingsAppearance.selection : (isHovered ? SettingsAppearance.control : SettingsAppearance.canvas)
        bg.setFill()
        shape.fill()

        let stroke = focused ? SettingsAppearance.focus : (isHovered ? SettingsAppearance.focus.withAlphaComponent(0.45) : SettingsAppearance.border)
        stroke.setStroke()
        let strokeW: CGFloat = focused ? 1 : SettingsAppearance.borderWidth
        let inset = strokeW / 2
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                                  xRadius: radius - inset, yRadius: radius - inset)
        border.lineWidth = strokeW
        border.stroke()

        let text: String
        if focused {
            if liveModifiers != 0 {
                text = HotKeyManager.modifiersDisplay(liveModifiers) + "…"
            } else {
                text = L("按下新的快捷键组合…")
            }
        } else {
            text = AppSettings.shared.hotKeys[action]?.display ?? L("未设置")
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: focused || hasCombo ? .medium : .regular),
            .foregroundColor: focused ? SettingsAppearance.accentText : (hasCombo ? SettingsAppearance.text : SettingsAppearance.secondary),
            .paragraphStyle: {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                return style
            }(),
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let size = attributed.size()
        let rightReserve: CGFloat = (!focused && isHovered && hasCombo) ? 28 : 8
        attributed.draw(in: NSRect(x: 8, y: (bounds.height - size.height) / 2,
                                   width: max(0, bounds.width - 8 - rightReserve), height: size.height))

        if !focused && isHovered && hasCombo,
           let icon = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: L("清除")) {
            let clearColor = SettingsAppearance.secondary
            icon.isTemplate = true
            let rect = clearButtonRect.insetBy(dx: 2, dy: 2)
            NSGraphicsContext.saveGraphicsState()
            let tinted = NSImage(size: rect.size, flipped: false) { dst in
                icon.draw(in: dst)
                clearColor.set()
                dst.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
