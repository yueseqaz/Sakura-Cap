// [INPUT]: 依赖 SwiftUI、HUDChrome、LucideImage 与 WindowPresentation 层级。
// [OUTPUT]: 提供底部截屏选择 HUD（区域/全屏/窗口/滚动/OCR/二维码）。
// [POS]: 点击菜单栏「截屏」后弹出的底部 HUD，替代原截屏文字子菜单。
import AppKit
import SwiftUI

enum ScreenshotHUDAction {
    case region, fullScreen, window, scrolling, ocr, qr
}

@MainActor
final class ScreenshotHUDController {
    static let shared = ScreenshotHUDController()

    private var panel: NSPanel?
    private var hosting: NSHostingView<ScreenshotHUDView>?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var keyMonitor: Any?
    private var holdsSelectionSession = false

    /// 点击菜单栏「截屏」：底部 HUD 默认选中区域截图，并直接进入框选
    func openDefaultScreenshot() {
        if panel?.isVisible == true, holdsSelectionSession { return }
        holdsSelectionSession = true
        show()
        DispatchQueue.main.async {
            StatusItemController.sharedController?.performScreenshotHUDAction(.region)
        }
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        let target = screenUnderMouse()
        let visible = target?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        hosting?.layoutSubtreeIfNeeded()
        let fitting = hosting?.fittingSize ?? .zero
        let size = fitting.width > 1 ? fitting : NSSize(width: 560, height: 44)
        let width = min(max(200, size.width.rounded(.up)), visible.width - 16)
        let height = max(36, size.height.rounded(.up))
        let frame = NSRect(x: (visible.midX - width / 2).rounded(),
                           y: (visible.minY + 24).rounded(),
                           width: width, height: height)
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        installMonitors()
    }

    func dismiss() {
        holdsSelectionSession = false
        removeMonitors()
        panel?.orderOut(nil)
    }

    private func cancelFlow() {
        let activeSelection = SelectionController.shared.isActive
            && SelectionController.shared.currentPurpose == .screenshot
        holdsSelectionSession = false
        removeMonitors()
        panel?.orderOut(nil)
        if activeSelection {
            SelectionController.shared.cancelCurrentOverlay()
        }
    }

    private func makePanel() -> NSPanel {
        let hosting = NSHostingView(rootView: ScreenshotHUDView(
            onAction: { [weak self] action in self?.select(action) },
            onCancel: { [weak self] in self?.cancelFlow() }
        ))
        self.hosting = hosting
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize.width > 1 ? hosting.fittingSize : NSSize(width: 560, height: 44)
        let panel = ScreenshotHUDPanel(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = WindowPresentation.Levels.captureChrome
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        panel.contentView = hosting
        return panel
    }

    private func screenUnderMouse() -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func select(_ action: ScreenshotHUDAction) {
        // 默认已处于区域框选时再点区域截图：保持当前框选
        if action == .region,
           SelectionController.shared.isActive,
           SelectionController.shared.currentPurpose == .screenshot {
            return
        }
        let activeSelection = SelectionController.shared.isActive
            && SelectionController.shared.currentPurpose == .screenshot
        holdsSelectionSession = false
        removeMonitors()
        panel?.orderOut(nil)
        if activeSelection {
            SelectionController.shared.cancelCurrentOverlayForModeSwitch()
        }
        // 等菜单/ HUD 完全收起后再进入框选或冻结抓屏，避免 HUD 被截进去
        DispatchQueue.main.async {
            StatusItemController.sharedController?.performScreenshotHUDAction(action)
        }
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.holdsSelectionSession else { return }
                self.dismiss()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, event.window !== panel else { return event }
            if !self.holdsSelectionSession { self.dismiss() }
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, self.panel?.isVisible == true else { return event }
            // 框选层在场时把 Esc 交给它，取消后由 onCancelled 收起 HUD
            if SelectionController.shared.isActive { return event }
            self.cancelFlow()
            return nil
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil
        keyMonitor = nil
    }
}

private final class ScreenshotHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct ScreenshotHUDView: View {
    let onAction: (ScreenshotHUDAction) -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text(L("截屏"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDChrome.primaryText)
            }
            .padding(.leading, 4)

            divider

            HUDPillButton(title: L("区域截图"), icon: .scan, style: .accentBlue) { onAction(.region) }
            HUDPillButton(title: L("全屏截图"), icon: .maximize, style: .secondary) { onAction(.fullScreen) }
            HUDPillButton(title: L("窗口截图"), icon: .square, style: .secondary) { onAction(.window) }
            HUDPillButton(title: L("滚动截屏"), icon: .arrowUp, style: .secondary) { onAction(.scrolling) }
            HUDPillButton(title: L("识别文字"), icon: .scanText, style: .secondary) { onAction(.ocr) }
            HUDPillButton(title: L("识别二维码"), icon: .scanQrCode, style: .secondary) { onAction(.qr) }

            divider

            HUDPillButton(title: L("取消"), icon: .x, style: .secondary, action: onCancel)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .fixedSize()
        .background(
            Capsule(style: .continuous)
                .fill(HUDChrome.background)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(HUDChrome.border, lineWidth: 0.75)
        )
        .clipShape(Capsule(style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var divider: some View {
        Rectangle()
            .fill(HUDChrome.divider)
            .frame(width: 1, height: 16)
    }
}
