// [INPUT]: 依赖 AppKit、SwiftUI 与应用设置中的界面材质选项。
// [OUTPUT]: 提供玻璃材质枚举、原生/磨砂背板、完成层、容器视图与 SwiftUI 背景。
// [POS]: UI 的统一玻璃质感基础层，供设置、翻译、悬浮条与新划词浮标复用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

/// 界面材质：经典纯色、磨砂亚克力与 macOS 26+ 原生液态玻璃。
/// 所有悬浮条、设置与翻译窗口都通过同一个背板读取该选项并即时刷新。
enum InterfaceMaterial: String, CaseIterable, Identifiable {
    case classic, frosted, liquidGlass

    var id: String { rawValue }

    var label: String {
        switch self {
        case .classic: return L("经典")
        case .frosted: return L("磨砂玻璃")
        case .liquidGlass: return L("液态玻璃")
        }
    }

    /// 旧系统没有原生液态玻璃时自动回退到磨砂，避免出现无效果的空层。
    var effective: InterfaceMaterial {
        switch self {
        case .classic, .frosted:
            return self
        case .liquidGlass:
            if #available(macOS 26.0, *) { return .liquidGlass }
            return .frosted
        }
    }

    /// 是否应展示透明/模糊表面；系统开启「降低透明度」时统一回退为经典实色。
    var usesGlass: Bool {
        effective != .classic && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
}

extension Notification.Name {
    static let interfaceMaterialDidChange = Notification.Name("SakuraCap.interfaceMaterialDidChange")
}

/// 玻璃背板承担的角色，决定模糊材质、深浅色调与交互反馈。
enum GlassSurfaceRole {
    /// 全尺寸窗口底衬（设置窗口、翻译窗口）
    case window
    /// 文字密集的悬浮卡片（划词浮标、轻量提示）
    case floatingReadable
    /// 独立悬浮胶囊与浮条（录制/长截图/录音 HUD）
    case floatingPanel
    /// 冻结画面内的悬浮工具栏
    case overlayBar
}

/// 自绘完成层：在模糊背板之上叠加柔和色调、喷砂颗粒、顶部折光与发丝描边。
/// 命中测试始终为 nil，不拦截内容视图的点击。
@MainActor
final class GlassFinishView: NSView {
    let role: GlassSurfaceRole
    let preferDarkChrome: Bool
    var cornerRadius: CGFloat = 12
    var capsule = false
    var frosted = true
    var useTint = true
    var drawBorder = true

    init(role: GlassSurfaceRole, preferDarkChrome: Bool) {
        self.role = role
        self.preferDarkChrome = preferDarkChrome
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let radius = capsule ? min(bounds.width, bounds.height) / 2
                             : min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        let dark = preferDarkChrome || effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        NSGraphicsContext.saveGraphicsState()
        path.addClip()

        if useTint {
            tintColor(dark: dark).setFill()
            bounds.fill()
        }
        if frosted {
            let noise = NSColor(patternImage: NSImage(cgImage: GlassBackdropView.noiseImage,
                                                      size: NSSize(width: 128, height: 128)))
            noise.setFill()
            bounds.fill()
        }
        // 顶部柔和内高光：模拟玻璃上缘的折光，不改变正文对比度。
        let highlight = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.46))
        let gradient = NSGradient(colors: [highlight, .clear])
        gradient?.draw(from: NSPoint(x: bounds.midX, y: bounds.maxY),
                       to: NSPoint(x: bounds.midX, y: bounds.maxY - min(bounds.height * 0.42, 28)),
                       options: [])

        NSGraphicsContext.restoreGraphicsState()

        if drawBorder {
            let border = dark ? NSColor.white.withAlphaComponent(0.17) : NSColor.black.withAlphaComponent(0.10)
            border.setStroke()
            let line = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.375, dy: 0.375),
                                    xRadius: max(1, radius - 0.375), yRadius: max(1, radius - 0.375))
            line.lineWidth = 0.75
            line.stroke()
        }
    }

    private func tintColor(dark: Bool) -> NSColor {
        switch role {
        case .window:
            return dark ? NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.70)
                        : NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: 0.74)
        case .floatingReadable:
            return dark ? NSColor(srgbRed: 0.095, green: 0.105, blue: 0.13, alpha: 0.72)
                        : NSColor(srgbRed: 0.99, green: 0.993, blue: 1.0, alpha: 0.72)
        case .floatingPanel, .overlayBar:
            if preferDarkChrome {
                return NSColor(srgbRed: 0.06, green: 0.065, blue: 0.08, alpha: 0.34)
            }
            return dark ? NSColor(srgbRed: 0.095, green: 0.105, blue: 0.13, alpha: 0.72)
                        : NSColor(srgbRed: 0.99, green: 0.993, blue: 1.0, alpha: 0.72)
        }
    }
}

/// 原生玻璃 / 磨砂亚克力 / 实色回退的统一背板。
@MainActor
final class GlassBackdropView: NSView {
    /// 128×128 单色喷砂颗粒，仅 64 KB，零外部素材。
    static let noiseImage: CGImage = {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        let alpha: UInt8 = 12
        for index in 0..<(size * size) {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            let v = UInt8(seed & 0xFF)
            let premultiplied = UInt8((UInt16(v) * UInt16(alpha)) / 255)
            let offset = index * 4
            pixels[offset] = premultiplied
            pixels[offset + 1] = premultiplied
            pixels[offset + 2] = premultiplied
            pixels[offset + 3] = alpha
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }()

    let role: GlassSurfaceRole
    var cornerRadius: CGFloat
    var capsule: Bool
    var preferDarkChrome: Bool
    var interactive: Bool
    var styleOverride: InterfaceMaterial?

    private var effectView: NSVisualEffectView?
    private var nativeGlass: NSView?
    private var finishView: GlassFinishView?
    private var renderedMaterial: InterfaceMaterial?
    private var renderedGlass: Bool?
    private var renderedDark: Bool?
    private var renderedPreferDark: Bool?
    private var renderedRadius: CGFloat = -1
    private var renderedCapsule: Bool?
    private var renderedWindowOpaque: Bool?

    init(frame: NSRect = .zero,
         role: GlassSurfaceRole,
         cornerRadius: CGFloat = 12,
         capsule: Bool = false,
         preferDarkChrome: Bool = false,
         interactive: Bool = false,
         styleOverride: InterfaceMaterial? = nil) {
        self.role = role
        self.cornerRadius = cornerRadius
        self.capsule = capsule
        self.preferDarkChrome = preferDarkChrome
        self.interactive = interactive
        self.styleOverride = styleOverride
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        NotificationCenter.default.addObserver(self, selector: #selector(surfaceSettingsChanged),
                                               name: .interfaceMaterialDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(surfaceSettingsChanged),
                                               name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                               object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(surfaceSettingsChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                          object: nil)
        syncStyle()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncStyle()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncStyle()
    }

    override func layout() {
        super.layout()
        effectView?.frame = bounds
        nativeGlass?.frame = bounds
        finishView?.frame = bounds
        syncStyleIfGeometryChanged()
    }

    @objc private func surfaceSettingsChanged(_ notification: Notification) {
        syncStyle()
    }

    /// 胶囊半径取决于当前高度；尺寸变化时重新同步圆角与裁剪。
    private func syncStyleIfGeometryChanged() {
        let effectiveRadius = resolvedRadius()
        if abs(effectiveRadius - renderedRadius) > 0.25 { syncStyle() }
    }

    private func resolvedRadius() -> CGFloat {
        if capsule { return bounds.height > 1 ? bounds.height / 2 : 12 }
        if role == .window && cornerRadius <= 0 { return 0 }
        return cornerRadius
    }

    func syncStyle() {
        let material = (styleOverride ?? AppSettings.shared.interfaceMaterial).effective
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let useGlass = material != .classic && !reduceTransparency
        let dark = preferDarkChrome || effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let radius = resolvedRadius()
        let windowOpaque = role == .overlayBar && window?.isOpaque == true

        let needsRebuild = renderedMaterial != material
            || renderedGlass != useGlass
            || renderedDark != dark
            || renderedPreferDark != preferDarkChrome
            || abs(renderedRadius - radius) > 0.25
            || renderedCapsule != capsule
            || renderedWindowOpaque != windowOpaque
        if !needsRebuild { return }

        renderedMaterial = material
        renderedGlass = useGlass
        renderedDark = dark
        renderedPreferDark = preferDarkChrome
        renderedRadius = radius
        renderedCapsule = capsule
        renderedWindowOpaque = windowOpaque

        teardown()
        let useNativeLiquid = useGlass && material == .liquidGlass
        // 原生玻璃自带曲面折射高光，不应被外层圆角裁切；其余层次自行裁剪。
        layer?.cornerRadius = useNativeLiquid ? 0 : radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = !useNativeLiquid && radius > 0

        if useNativeLiquid {
            installNativeGlass(radius: radius, dark: dark)
        } else if useGlass {
            installFrosted(dark: dark, windowOpaque: windowOpaque)
        }

        let finish = GlassFinishView(role: role, preferDarkChrome: preferDarkChrome)
        finish.cornerRadius = radius
        finish.capsule = capsule
        finish.frosted = useGlass && material == .frosted
        finish.useTint = useGlass
        finish.drawBorder = role != .window
        finish.autoresizingMask = [.width, .height]
        finish.frame = bounds
        addSubview(finish)
        finishView = finish

        needsDisplay = true
    }

    private func teardown() {
        effectView?.removeFromSuperview(); effectView = nil
        nativeGlass?.removeFromSuperview(); nativeGlass = nil
        finishView?.removeFromSuperview(); finishView = nil
    }

    private func installNativeGlass(radius: CGFloat, dark: Bool) {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.style = .regular
            glass.cornerRadius = radius
            if preferDarkChrome {
                glass.tintColor = NSColor(srgbRed: 0.06, green: 0.065, blue: 0.08, alpha: 0.42)
            } else if dark {
                glass.tintColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 0.22)
            } else {
                glass.tintColor = nil
            }
            if #available(macOS 27.0, *), glass.responds(to: Selector(("setEffectIsInteractive:"))) {
                glass.setValue(interactive, forKey: "effectIsInteractive")
            }
            addSubview(glass)
            nativeGlass = glass
        }
    }

    private func installFrosted(dark: Bool, windowOpaque: Bool) {
        let blur = NSVisualEffectView(frame: bounds)
        blur.autoresizingMask = [.width, .height]
        blur.state = .active
        switch role {
        case .window:
            blur.material = .underWindowBackground
            blur.blendingMode = .behindWindow
        case .floatingReadable:
            blur.material = .popover
            blur.blendingMode = .behindWindow
        case .floatingPanel:
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
        case .overlayBar:
            blur.material = .hudWindow
            blur.blendingMode = windowOpaque ? .withinWindow : .behindWindow
        }
        if preferDarkChrome { blur.appearance = NSAppearance(named: .darkAqua) }
        addSubview(blur)
        effectView = blur
    }

    override func draw(_ dirtyRect: NSRect) {
        // 经典材质或系统降低透明度时绘制实色底，保证可读性与原有观感。
        let material = (styleOverride ?? AppSettings.shared.interfaceMaterial).effective
        let useGlass = material != .classic && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        guard !useGlass else { return }
        let dark = preferDarkChrome || effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fill: NSColor
        if role == .window {
            fill = SettingsAppearance.canvas
        } else if preferDarkChrome {
            fill = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.94)
        } else {
            fill = dark ? NSColor(srgbRed: 0.095, green: 0.105, blue: 0.13, alpha: 0.96)
                        : NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: 0.96)
        }
        fill.setFill()
        let radius = resolvedRadius()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

/// AppKit 内容宿主：玻璃背板在下、内容在上，适用于 NSWindow.contentView 与自定义面板。
@MainActor
final class GlassContainerView: NSView {
    let backdrop: GlassBackdropView
    let contentView: NSView

    init(content: NSView,
         role: GlassSurfaceRole,
         cornerRadius: CGFloat = 0,
         capsule: Bool = false,
         preferDarkChrome: Bool = false,
         interactive: Bool = false) {
        backdrop = GlassBackdropView(frame: .zero,
                                     role: role,
                                     cornerRadius: cornerRadius,
                                     capsule: capsule,
                                     preferDarkChrome: preferDarkChrome,
                                     interactive: interactive)
        contentView = content
        super.init(frame: .zero)
        wantsLayer = true
        backdrop.autoresizingMask = [.width, .height]
        contentView.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        addSubview(contentView)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func layout() {
        super.layout()
        backdrop.frame = bounds
        contentView.frame = bounds
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        backdrop.frame = bounds
        contentView.frame = bounds
    }
}

/// SwiftUI 背景包装：可放在 `.background(...)` 中，等效 AppKit 玻璃背板。
struct GlassSurfaceBackground: NSViewRepresentable {
    var role: GlassSurfaceRole = .floatingPanel
    var cornerRadius: CGFloat = 12
    var capsule: Bool = false
    var preferDarkChrome: Bool = false
    var interactive: Bool = false
    var styleOverride: InterfaceMaterial? = nil

    func makeNSView(context: Context) -> GlassBackdropView {
        GlassBackdropView(role: role, cornerRadius: cornerRadius, capsule: capsule,
                          preferDarkChrome: preferDarkChrome, interactive: interactive,
                          styleOverride: styleOverride)
    }

    func updateNSView(_ view: GlassBackdropView, context: Context) {
        view.cornerRadius = cornerRadius
        view.capsule = capsule
        view.preferDarkChrome = preferDarkChrome
        view.interactive = interactive
        view.styleOverride = styleOverride
        view.syncStyle()
    }
}
