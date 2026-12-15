// [INPUT]: 依赖 AppKit、SwiftUI、Combine、LucideImage 与 SettingsAppearance。
// [OUTPUT]: 提供深色胶囊风格的长截图悬浮控制条（状态徽章 + 药丸按钮 + 手动校准条）与实时预览窗。
// [POS]: 长截图流程的 HUD 与预览，覆盖选择方式 / 自动滚动 / 精准手动三种状态。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import Combine
import SwiftUI

@MainActor
final class ScrollingHUDModel: ObservableObject {
    enum Phase { case choose, running }
    @Published var phase: Phase = .choose
    @Published var stateText = L("选择滚动方式")
    @Published var heightText = ""
    @Published var isAutoScrolling = false
    @Published var manualMode = false
    @Published var showMeter = false
    @Published var shift = 0
    @Published var target = 0
    @Published var minShift = 0
    @Published var maxShift = 1
}

/// 长截图时的悬浮控制条：深色高对比胶囊（压在白网页和暗色编辑器上都清晰），
/// 状态圆点 + 实时高度，操作全部是带图标的药丸按钮。
final class ScrollingHUDWindow: NSPanel {
    private let model = ScrollingHUDModel()
    private let hosting: NSHostingView<ScrollingHUDView>
    private var cancellables = Set<AnyCancellable>()
    private var layoutScheduled = false

    init(onFinish: @escaping () -> Void, onCancel: @escaping () -> Void,
         onToggleScroll: @escaping () -> Void,
         onChooseAuto: @escaping () -> Void, onChooseManual: @escaping () -> Void,
         onUndo: @escaping () -> Void) {
        let view = ScrollingHUDView(model: model, onFinish: onFinish, onCancel: onCancel,
                                    onToggleScroll: onToggleScroll, onChooseAuto: onChooseAuto,
                                    onChooseManual: onChooseManual, onUndo: onUndo)
        hosting = NSHostingView(rootView: view)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        isMovableByWindowBackground = true
        contentView = hosting

        // 状态/文字变化导致尺寸变化时重新贴合内容（合并到下一次主线程循环，避免抖动）
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.layoutScheduled else { return }
                self.layoutScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.layoutScheduled = false
                    self?.refit(animate: self?.isVisible ?? false)
                }
            }
            .store(in: &cancellables)
        refit(animate: false)
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.midX - frame.width / 2, y: visible.minY + 24))
        }
    }

    // MARK: - 状态

    /// 框选后的第一步：只展示「自动滚动 / 精准手动 / 取消」
    func setChooseMode() {
        model.phase = .choose
        model.stateText = L("选择滚动方式")
        model.heightText = ""
        model.isAutoScrolling = false
        model.manualMode = false
        model.showMeter = false
    }

    /// 选定滚动方式后：展示运行态控件
    func setRunningMode() {
        model.phase = .running
        model.stateText = L("正在准备采集…")
        model.isAutoScrolling = true
        model.manualMode = false
        model.showMeter = false
    }

    func setManualMode() {
        model.phase = .running
        model.manualMode = true
        model.showMeter = true
        model.isAutoScrolling = false
        model.stateText = L("向下滚动开始拼接")
    }

    func setHeight(_ height: Int) {
        model.heightText = String(format: L("已拼接 %d px"), height)
    }

    func setScrollState(_ message: String, running: Bool) {
        model.stateText = message
        model.isAutoScrolling = running
    }

    func setManualProgress(shift: Int, target: Int, min: Int, max: Int, state: String) {
        model.phase = .running
        model.manualMode = true
        model.showMeter = true
        model.stateText = state
        model.shift = shift
        model.target = target
        model.minShift = min
        model.maxShift = max
        model.heightText = target > 0
            ? String(format: L("本段 %d / %d px"), shift, target)
            : L("等待首帧")
    }

    // MARK: - 布局

    private func refit(animate: Bool) {
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 1, size.height > 1 else { return }
        let target = NSSize(width: max(180, size.width.rounded(.up)), height: max(34, size.height.rounded(.up)))
        resizeCentered(to: target, animate: animate)
    }

    private func resizeCentered(to size: NSSize, animate: Bool) {
        let visible = (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let midX = frame.width > 1 ? frame.midX : visible.midX
        let x = min(max(visible.minX + 12, midX - size.width / 2), visible.maxX - size.width - 12)
        let y = frame.height > 1 ? min(max(visible.minY + 12, frame.minY), visible.maxY - size.height - 12) : visible.minY + 24
        Motion.setFrame(self, to: NSRect(x: x, y: y, width: size.width, height: size.height),
                        display: true, animate: animate, duration: Motion.fast)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - SwiftUI 内容

struct ScrollingHUDView: View {
    @ObservedObject var model: ScrollingHUDModel
    let onFinish: () -> Void
    let onCancel: () -> Void
    let onToggleScroll: () -> Void
    let onChooseAuto: () -> Void
    let onChooseManual: () -> Void
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            statusBadge
            if model.manualMode, model.showMeter {
                manualMeter
            }
            divider
            if model.phase == .choose {
                ScrollingHUDPill(title: L("取消"), icon: .x, style: .secondary, action: onCancel)
                ScrollingHUDPill(title: L("精准手动"), icon: .mousePointerClick, style: .secondary, action: onChooseManual)
                ScrollingHUDPill(title: L("自动滚动"), icon: .play, style: .accentBlue, action: onChooseAuto)
            } else {
                ScrollingHUDPill(title: model.isAutoScrolling ? L("暂停") : L("自动滚动"),
                                 icon: model.isAutoScrolling ? .pause : .play,
                                 style: model.isAutoScrolling ? .activeOrange : .accentBlue,
                                 action: onToggleScroll)
                ScrollingHUDPill(title: L("撤销"), icon: .undo2, style: .secondary, action: onUndo)
                ScrollingHUDPill(title: L("取消"), icon: .x, style: .secondary, action: onCancel)
                ScrollingHUDPill(title: L("完成"), icon: .check, style: .primaryWhite, action: onFinish)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule(style: .continuous)
                .fill(Color(red: 0.10, green: 0.11, blue: 0.13).opacity(0.92))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .clipShape(Capsule(style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.isAutoScrolling ? Color.orange : Color.green)
                .frame(width: 7, height: 7)
            Text(model.stateText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if !model.heightText.isEmpty {
                Text(verbatim: "·")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.35))
                Text(model.heightText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 2)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.18))
            .frame(width: 1, height: 16)
    }

    /// 手动长截图的位移校准条：绿色区域是本次允许提交的滚动范围。
    private var manualMeter: some View {
        let width: CGFloat = 110, height: CGFloat = 10
        let maxValue = CGFloat(max(model.maxShift, model.minShift + 1))
        let scale = width / maxValue
        let inZone = model.shift >= model.minShift && model.shift <= model.maxShift
        let dotSize: CGFloat = inZone ? 8 : 6
        let dotX = min(width, max(0, CGFloat(model.shift) * scale))
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.16))
            Capsule().fill(Color.green.opacity(0.82))
                .frame(width: max(2, CGFloat(model.maxShift - model.minShift) * scale))
                .offset(x: CGFloat(model.minShift) * scale)
            Rectangle().fill(Color.white.opacity(0.9))
                .frame(width: 2, height: height)
                .offset(x: min(width - 2, max(0, CGFloat(model.target) * scale - 1)))
            Circle().fill(inZone ? Color.green : Color.white)
                .frame(width: dotSize, height: dotSize)
                .offset(x: dotX - dotSize / 2)
        }
        .frame(width: width, height: height)
        .clipShape(Capsule())
        .padding(.leading, 2)
    }
}

private struct ScrollingHUDPill: View {
    enum Style {
        case secondary
        case accentBlue
        case activeOrange
        case primaryWhite
    }

    let title: String
    let icon: LucideIcon
    let style: Style
    let action: () -> Void
    @StateObject private var hover = HoverState()

    private var fillColor: Color {
        switch style {
        case .secondary: return Color.white.opacity(hover.isHovered ? 0.20 : 0.12)
        case .accentBlue: return Color(red: 0.16, green: 0.49, blue: 0.98).opacity(hover.isHovered ? 1.0 : 0.92)
        case .activeOrange: return Color.orange.opacity(hover.isHovered ? 1.0 : 0.92)
        case .primaryWhite: return Color.white.opacity(hover.isHovered ? 1.0 : 0.94)
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .primaryWhite: return Color(red: 0.08, green: 0.09, blue: 0.11)
        case .secondary, .accentBlue, .activeOrange: return .white
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                LucideImage(icon, size: 11)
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
            .opacity(hover.isHovered ? 0.94 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.isHovered)
    }
}

/// 长截图实时预览：把当前拼接结果缩略显示在旁边
final class ScrollingPreviewWindow: NSWindow {
    private let imageView = NSImageView()

    init(region: RegionSelection) {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxHeight = min(440, visible.height * 0.55)
        let aspect = region.sckRect.height > 0 ? region.sckRect.width / region.sckRect.height : 0.6
        let width = max(120, min(maxHeight * aspect, 320))
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: maxHeight),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = NSColor.black.withAlphaComponent(0.35)
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
        ignoresMouseEvents = true
        imageView.frame = NSRect(origin: .zero, size: NSSize(width: width, height: maxHeight))
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleProportionallyUpOrDown
        contentView = imageView
        alphaValue = 0
        setFrameOrigin(NSPoint(x: visible.maxX - width - 16, y: visible.midY - maxHeight / 2))
    }

    func update(image: CGImage) {
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        if alphaValue < 0.05 {
            Motion.fadeInWindow(self, finalOrigin: frame.origin, duration: Motion.fast)
        }
    }
}
