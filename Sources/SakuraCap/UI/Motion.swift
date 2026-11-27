import AppKit
import SwiftUI

/// Unified motion language and micro-interaction helpers across AppKit and SwiftUI.
/// Every animation honors system "Reduce Motion" settings and resolves dynamically
/// on interruptible user interactions.
@MainActor
enum Motion {
    nonisolated static let fast: TimeInterval = 0.12
    nonisolated static let standard: TimeInterval = 0.18
    nonisolated static let slow: TimeInterval = 0.24

    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static func quick(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: fast)
    }

    static func standard(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: standard)
    }

    static func snappy(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)
    }

    static func gentle(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)
    }

    static func opacityOrSlideTransition(edge: Edge, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: edge))
    }

    // MARK: - Interruptible AppKit Window Transitions

    private static var transitionTokens: [ObjectIdentifier: UInt64] = [:]
    private static var nextToken: UInt64 = 1

    private static func bumpToken(for window: NSWindow) -> UInt64 {
        let token = nextToken
        nextToken &+= 1
        transitionTokens[ObjectIdentifier(window)] = token
        return token
    }

    static func isCurrentToken(_ token: UInt64, for window: NSWindow) -> Bool {
        transitionTokens[ObjectIdentifier(window)] == token
    }

    /// Shows a window with an optional gentle vertical settle and fade, safely cancelling
    /// any in-flight fade-out completion handler on the same window.
    static func fadeInWindow(_ window: NSWindow,
                             finalOrigin: NSPoint? = nil,
                             slideY: CGFloat = 0,
                             duration: TimeInterval = fast,
                             makeKey: Bool = false) {
        _ = bumpToken(for: window)
        let targetOrigin = finalOrigin ?? window.frame.origin
        if reduceMotion {
            window.setFrameOrigin(targetOrigin)
            window.alphaValue = 1
            if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
            return
        }

        let startOrigin = NSPoint(x: targetOrigin.x, y: targetOrigin.y + slideY)
        window.setFrameOrigin(startOrigin)
        window.alphaValue = 0
        if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            window.animator().alphaValue = 1
            if slideY != 0 {
                window.animator().setFrameOrigin(targetOrigin)
            }
        }
    }

    /// Fades a window out and hides/closes it only if no newer presentation occurred
    /// before the animation finishes.
    static func fadeOutWindow(_ window: NSWindow,
                              slideY: CGFloat = 0,
                              duration: TimeInterval = fast,
                              close: Bool = false,
                              completion: (() -> Void)? = nil) {
        let token = bumpToken(for: window)
        guard window.isVisible, !reduceMotion else {
            if close { window.close() } else { window.orderOut(nil) }
            window.alphaValue = 1
            completion?()
            return
        }

        let targetOrigin = NSPoint(x: window.frame.origin.x, y: window.frame.origin.y + slideY)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            context.allowsImplicitAnimation = true
            window.animator().alphaValue = 0
            if slideY != 0 {
                window.animator().setFrameOrigin(targetOrigin)
            }
        }, completionHandler: {
            Task { @MainActor in
                guard isCurrentToken(token, for: window) else { return }
                if close { window.close() } else { window.orderOut(nil) }
                window.alphaValue = 1
                completion?()
            }
        })
    }

    /// Animates a window frame change smoothly when Reduce Motion is off.
    static func setFrame(_ window: NSWindow,
                         to frame: NSRect,
                         display: Bool = true,
                         animate: Bool = true,
                         duration: TimeInterval = standard) {
        guard animate, !reduceMotion else {
            window.setFrame(frame, display: display)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: display)
        }
    }
}

// MARK: - AppKit Hover & Press Icon Button

/// Shared borderless icon button with subtle hover pill, press scale/fill,
/// active tool highlight, and effective-appearance color updates.
@MainActor
final class HoverIconButton: NSButton {
    var cornerRadius: CGFloat = SettingsAppearance.controlRadius {
        didSet { layer?.cornerRadius = cornerRadius }
    }
    var inactiveTintColor: NSColor = SettingsAppearance.text {
        didSet { updateVisualState(animated: false) }
    }
    var activeTintColor: NSColor = SettingsAppearance.focus {
        didSet { updateVisualState(animated: false) }
    }
    var showsActiveBorder: Bool = true {
        didSet { updateVisualState(animated: false) }
    }
    var isActiveState: Bool = false {
        didSet {
            guard isActiveState != oldValue else { return }
            updateVisualState(animated: true)
        }
    }
    var hoverFillColor: NSColor = SettingsAppearance.control
    var pressFillColor: NSColor = SettingsAppearance.pressed
    var activeFillColor: NSColor = SettingsAppearance.selection

    private var isHovered = false
    private var isPressedDown = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        isBordered = false
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = false
        focusRingType = .exterior
        updateVisualState(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
        isHovered = true
        updateVisualState(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressedDown = false
        updateVisualState(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else {
            super.mouseDown(with: event)
            return
        }
        isPressedDown = true
        updateVisualState(animated: true)
        super.mouseDown(with: event)
        isPressedDown = false
        updateVisualState(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualState(animated: false)
    }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
            if !isEnabled {
                isHovered = false
                isPressedDown = false
            }
            updateVisualState(animated: false)
        }
    }

    func updateVisualState(animated: Bool) {
        let appearance = effectiveAppearance
        var bg: CGColor = NSColor.clear.cgColor
        var borderW: CGFloat = 0
        var borderCol: CGColor?
        var tint: NSColor = inactiveTintColor

        appearance.performAsCurrentDrawingAppearance {
            if isPressedDown {
                bg = pressFillColor.cgColor
            } else if isActiveState {
                bg = activeFillColor.cgColor
                if showsActiveBorder {
                    borderW = SettingsAppearance.borderWidth
                    borderCol = activeTintColor.withAlphaComponent(0.32).cgColor
                }
            } else if isHovered {
                bg = hoverFillColor.cgColor
            }
            tint = isActiveState ? activeTintColor : inactiveTintColor
        }

        let apply = {
            self.layer?.cornerRadius = self.cornerRadius
            self.layer?.backgroundColor = bg
            self.layer?.borderWidth = borderW
            self.layer?.borderColor = borderCol
            self.contentTintColor = tint
            let targetScale: CGFloat = (!Motion.reduceMotion && self.isPressedDown) ? 0.94 : 1.0
            self.setCenterScale(targetScale)
        }

        if animated && !Motion.reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                apply()
            }
        } else {
            apply()
        }
    }

    private func setCenterScale(_ scale: CGFloat) {
        guard let layer else { return }
        guard abs(scale - 1.0) > 0.001 else {
            layer.transform = CATransform3DIdentity
            return
        }
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        layer.transform = t
    }
}

// MARK: - SwiftUI Transient State

/// `@State` 是宏，纯 Command Line Tools 工具链缺少 `SwiftUIMacros` 插件无法使用；
/// SwiftUI 只给 View / ViewModifier 安装动态属性，`ButtonStyle` 不在此列。
/// 因此瞬时 UI 状态一律放进由 `@StateObject` 持有的 ObservableObject，
/// 并且样式实现放在真正的 View 里，hover 才能真正触发重绘。
@MainActor
final class HoverState: ObservableObject {
    @Published var isHovered = false
}

@MainActor
final class PulseState: ObservableObject {
    @Published var dimmed = false
}

// MARK: - SwiftUI HUD Micro-Interactions

struct HUDIconButtonStyle: ButtonStyle {
    var circular: Bool = true
    var cornerRadius: CGFloat = 6
    var hoverColor: Color = .white.opacity(0.14)
    var pressColor: Color = .white.opacity(0.24)

    func makeBody(configuration: Configuration) -> some View {
        HUDIconButtonBody(configuration: configuration,
                          circular: circular,
                          cornerRadius: cornerRadius,
                          hoverColor: hoverColor,
                          pressColor: pressColor)
    }
}

private struct HUDIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let circular: Bool
    let cornerRadius: CGFloat
    let hoverColor: Color
    let pressColor: Color
    @StateObject private var hover = HoverState()
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .background {
                if circular {
                    Circle().fill(fillColor(pressed: configuration.isPressed))
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius).fill(fillColor(pressed: configuration.isPressed))
                }
            }
            .scaleEffect(!reduceMotion && configuration.isPressed && isEnabled ? 0.94 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(Motion.quick(reduceMotion), value: configuration.isPressed)
            .animation(Motion.quick(reduceMotion), value: hover.isHovered)
            .onHover { hovering in
                hover.isHovered = hovering
            }
    }

    private func fillColor(pressed: Bool) -> Color {
        guard isEnabled else { return .clear }
        if pressed { return pressColor }
        if hover.isHovered { return hoverColor }
        return .clear
    }
}

private struct HUDPulseModifier: ViewModifier {
    let active: Bool
    @StateObject private var pulse = PulseState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(active && !reduceMotion && pulse.dimmed ? 0.35 : 1.0)
            .onAppear { syncAnimation() }
            .onChange(of: active) { _ in syncAnimation() }
            .onChange(of: reduceMotion) { _ in syncAnimation() }
    }

    private func syncAnimation() {
        guard active, !reduceMotion else {
            withAnimation(.easeOut(duration: 0.12)) { pulse.dimmed = false }
            return
        }
        pulse.dimmed = false
        withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
            pulse.dimmed = true
        }
    }
}

extension View {
    func hudPulse(active: Bool) -> some View {
        modifier(HUDPulseModifier(active: active))
    }

    @MainActor
    @ViewBuilder
    func symbolReplaceTransition(reduceMotion: Bool? = nil) -> some View {
        let reduce = reduceMotion ?? Motion.reduceMotion
        if #available(macOS 14.0, *), !reduce {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }
}
