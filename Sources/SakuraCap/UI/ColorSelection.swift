// [INPUT]: 依赖 AppKit sRGB 颜色与 UserDefaults 本地偏好。
// [OUTPUT]: 提供 HSV 选色状态与最近六色存储。
// [POS]: 共享选色器的数据层，供 AppKit 和 SwiftUI 入口共用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

struct ColorSelection {
    private(set) var hue: CGFloat = 0
    private(set) var saturation: CGFloat = 1
    private(set) var brightness: CGFloat = 1

    init(_ color: NSColor) { synchronize(color) }

    var color: NSColor {
        let sector = hue * 6
        let chroma = brightness * saturation
        let secondary = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let offset = brightness - chroma
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch sector {
        case ..<1: rgb = (chroma, secondary, 0)
        case ..<2: rgb = (secondary, chroma, 0)
        case ..<3: rgb = (0, chroma, secondary)
        case ..<4: rgb = (0, secondary, chroma)
        case ..<5: rgb = (secondary, 0, chroma)
        default: rgb = (chroma, 0, secondary)
        }
        return NSColor(srgbRed: rgb.0 + offset, green: rgb.1 + offset, blue: rgb.2 + offset, alpha: 1)
    }

    mutating func synchronize(_ color: NSColor) {
        guard let rgb = color.usingColorSpace(.sRGB) else { return }
        // Preserve hue through black and gray selections for the next gesture.
        if rgb.brightnessComponent > 0 && rgb.saturationComponent > 0 { hue = rgb.hueComponent }
        saturation = rgb.saturationComponent
        brightness = rgb.brightnessComponent
    }

    mutating func setHue(_ value: CGFloat) { hue = min(1, max(0, value)) }
    mutating func setPlane(saturation: CGFloat, brightness: CGFloat) {
        self.saturation = min(1, max(0, saturation))
        self.brightness = min(1, max(0, brightness))
    }
}

final class RecentColors {
    static let shared = RecentColors()
    static let limit = 6
    private let defaults: UserDefaults
    private static let key = "annotationRecentColors"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var colors: [NSColor] {
        Array((defaults.stringArray(forKey: Self.key) ?? []).compactMap(NSColor.init(hex:)).prefix(Self.limit))
    }

    func record(_ color: NSColor) {
        let hex = color.hexString
        let previous = colors.map(\.hexString).filter { $0 != hex }
        defaults.set(Array(([hex] + previous).prefix(Self.limit)), forKey: Self.key)
    }
}
