// [INPUT]: 依赖 CGWindowListCopyWindowInfo（定位系统设置窗口，无需屏幕权限）与 NSDraggingSource。
// [OUTPUT]: 提供 PermissionDragGuide：屏幕录制 / 输入监控 / 辅助功能授权时的可拖拽浮窗。
// [POS]: 引导权限步骤的辅助浮窗，贴在系统设置窗口下方，整块浮窗就是可拖出的 App 包。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

@MainActor
final class PermissionDragGuide {
    static let shared = PermissionDragGuide()

    private(set) var kind: OnboardingPermissionCenter.Kind?

    private static let settingsBundleID = "com.apple.systempreferences"
    private static let panelSize = NSSize(width: 420, height: 88)
    private static let tick: TimeInterval = 0.15
    private static let giveUpUnseen: TimeInterval = 20
    private static let giveUpAfterClose: TimeInterval = 8
    private static let lifetime: TimeInterval = 5 * 60

    private var panel: NSPanel?
    private var timer: Timer?
    private var startedAt = Date()
    private var lastSeenAt: Date?
    private var placedFrame: NSRect?

    func start(for kind: OnboardingPermissionCenter.Kind) {
        guard kind.supportsDragGuide, Bundle.main.bundleURL.pathExtension == "app" else { return }
        if self.kind == kind, timer != nil { return }
        stop()
        self.kind = kind
        startedAt = Date()
        lastSeenAt = nil
        panel = makePanel(for: kind)
        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.track() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        placedFrame = nil
        kind = nil
    }

    private func track() {
        guard let panel else { return stop() }
        if Date().timeIntervalSince(startedAt) > Self.lifetime { return stop() }
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.settingsBundleID
        guard let settingsFrame = Self.settingsWindowFrame(), frontmost else {
            if placedFrame != nil {
                panel.orderOut(nil)
                placedFrame = nil
            }
            let gone: Bool
            if let lastSeenAt {
                gone = Self.settingsWindowFrame() == nil && Date().timeIntervalSince(lastSeenAt) > Self.giveUpAfterClose
            } else {
                gone = Date().timeIntervalSince(startedAt) > Self.giveUpUnseen
            }
            if gone { stop() }
            return
        }

        lastSeenAt = Date()
        let visible = NSScreen.screens.first(where: { $0.frame.intersects(settingsFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = Self.panelSize
        let belowY = settingsFrame.minY - size.height - 12
        let y = belowY >= visible.minY + 8 ? belowY : max(visible.minY + 12, settingsFrame.minY + 16)
        let x = min(max(visible.minX + 12, settingsFrame.midX - size.width / 2), visible.maxX - size.width - 12)
        let target = NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        if placedFrame != target {
            panel.setFrame(target, display: true)
            placedFrame = target
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// 系统设置的主窗口（最大的 layer 0 窗口），换算成 AppKit 全局坐标。
    private static func settingsWindowFrame() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first else { return nil }
        let pid = app.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var best: (area: CGFloat, rect: NSRect)?
        for window in list {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any] else { continue }
            func number(_ key: String) -> CGFloat {
                CGFloat((bounds[key] as? NSNumber)?.doubleValue ?? 0)
            }
            let cg = CGRect(x: number("X"), y: number("Y"), width: number("Width"), height: number("Height"))
            guard cg.width >= 400, cg.height >= 300 else { continue }
            let rect = NSRect(x: cg.minX, y: primaryHeight - cg.maxY, width: cg.width, height: cg.height)
            let area = cg.width * cg.height
            if best == nil || area > best!.area { best = (area, rect) }
        }
        return best?.rect
    }

    private func makePanel(for kind: OnboardingPermissionCenter.Kind) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.panelSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = WindowPresentation.Levels.floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.sharingType = .readOnly

        let message: String
        switch kind {
        case .accessibility:
            message = L("系统设置已打开。把左侧的 Sakura-Cap 图标直接拖进「辅助功能」列表即可授权。")
        case .inputMonitoring:
            message = L("系统设置已打开。把左侧的 Sakura-Cap 图标直接拖进「输入监控」列表即可授权。")
        default:
            message = L("系统设置已打开。把左侧的 Sakura-Cap 图标直接拖进「屏幕录制」列表即可授权。")
        }
        let content = NSHostingView(rootView: PermissionDragGuideContent(message: message))
        let dragView = AppBundleDragView(frame: NSRect(origin: .zero, size: Self.panelSize))
        content.frame = dragView.bounds
        content.autoresizingMask = [.width, .height]
        dragView.addSubview(content)
        panel.contentView = dragView
        return panel
    }
}

private struct PermissionDragGuideContent: View {
    let message: String

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(L("拖拽即可授权"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
        )
        .padding(4)
    }
}

/// 整块浮窗都是拖拽把手：按下即拖出 Sakura-Cap.app。
private final class AppBundleDragView: NSView, NSDraggingSource {
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        let url = Bundle.main.bundleURL as NSURL
        let item = NSDraggingItem(pasteboardWriter: url)
        let local = convert(event.locationInWindow, from: nil)
        let rect = NSRect(x: local.x - 21, y: local.y - 21, width: 42, height: 42)
        item.setDraggingFrame(rect, contents: NSApp.applicationIconImage)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}
