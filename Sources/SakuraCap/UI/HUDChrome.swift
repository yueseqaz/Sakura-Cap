// [INPUT]: 依赖 SwiftUI、LucideImage 与 HoverState。
// [OUTPUT]: 提供深色胶囊 HUD 的配色常量与带图标的药丸按钮。
// [POS]: 长截图与录屏悬浮控制条共用的视觉组件，保证两处 HUD 风格一致。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import SwiftUI

enum HUDChrome {
    /// 深色半透明胶囊：压在白网页和暗色编辑器上都清晰
    static let background = Color(red: 0.10, green: 0.11, blue: 0.13).opacity(0.92)
    static let border = Color.white.opacity(0.16)
    static let divider = Color.white.opacity(0.18)
    static let primaryText = Color.white.opacity(0.92)
    static let secondaryText = Color.white.opacity(0.72)
    static let accentBlue = Color(red: 0.16, green: 0.49, blue: 0.98)
}

struct HUDPillButton: View {
    enum Style {
        case secondary
        case accentBlue
        case activeOrange
        case destructiveRed
        case primaryWhite
    }

    let title: String
    var icon: LucideIcon? = nil
    let style: Style
    var isDisabled = false
    let action: () -> Void
    @StateObject private var hover = HoverState()

    private var fillColor: Color {
        switch style {
        case .secondary:
            return Color.white.opacity(hover.isHovered ? 0.20 : 0.12)
        case .accentBlue:
            return HUDChrome.accentBlue.opacity(hover.isHovered ? 1.0 : 0.92)
        case .activeOrange:
            return Color.orange.opacity(hover.isHovered ? 1.0 : 0.92)
        case .destructiveRed:
            return Color(red: 0.92, green: 0.27, blue: 0.29).opacity(hover.isHovered ? 1.0 : 0.94)
        case .primaryWhite:
            return Color.white.opacity(hover.isHovered ? 1.0 : 0.94)
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .primaryWhite:
            return Color(red: 0.08, green: 0.09, blue: 0.11)
        case .secondary, .accentBlue, .activeOrange, .destructiveRed:
            return .white
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    LucideImage(icon, size: 11)
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule(style: .continuous).fill(fillColor))
            .contentShape(Capsule(style: .continuous))
            .opacity(isDisabled ? 0.42 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hover.isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.isHovered)
    }
}
