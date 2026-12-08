// [INPUT]: 依赖 LucideIconData 的矢量 PDF、AppKit 与 SwiftUI。
// [OUTPUT]: 提供 LucideIcon 原生图像、LucideImage 与 Label 图标入口。
// [POS]: UI 的共用图标适配层，供原生控件与 SwiftUI 界面调用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

@MainActor
extension LucideIcon {
    private static let templates: [LucideIcon: NSImage] = Dictionary(uniqueKeysWithValues: allCases.map { icon in
        guard let data = Data(base64Encoded: icon.pdfBase64), let image = NSImage(data: data) else {
            preconditionFailure("Invalid bundled Lucide PDF: \(icon.rawValue)")
        }
        image.isTemplate = true
        return (icon, image)
    })

    /// Each control owns its size and description; the cached vector stays immutable.
    func image(size: CGFloat = 16, accessibilityDescription: String? = nil) -> NSImage {
        guard let image = Self.templates[self]?.copy() as? NSImage else {
            preconditionFailure("Missing bundled Lucide icon: \(rawValue)")
        }
        image.size = NSSize(width: size, height: size)
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    /// Drawing handlers retain vector scaling for menu-bar and canvas tinting.
    func tintedImage(_ color: NSColor, size: CGFloat = 16, accessibilityDescription: String? = nil) -> NSImage {
        let template = image(size: size)
        let image = NSImage(size: template.size, flipped: false) { rect in
            template.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}

struct LucideImage: View {
    let icon: LucideIcon
    let size: CGFloat

    nonisolated init(_ icon: LucideIcon, size: CGFloat = 16) {
        self.icon = icon
        self.size = size
    }

    var body: some View {
        Image(nsImage: icon.image(size: size))
            .renderingMode(.template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Label where Title == Text, Icon == LucideImage {
    init(_ title: String, lucideIcon: LucideIcon, iconSize: CGFloat = 14) {
        self.init { Text(title) } icon: { LucideImage(lucideIcon, size: iconSize) }
    }
}
