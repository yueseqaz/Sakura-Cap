// [INPUT]: 依赖 AppKit、ScreenshotController、AnnotationCanvas、Motion 与 Toast。
// [OUTPUT]: 提供独立的屏幕测量浮层入口，不经过截图选区与标注工具栏。
// [POS]: 菜单栏「工具 → 测量」的专用会话，冻结屏幕后直接进入像素卡尺测量。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

/// 独立测量浮层：只负责把当前屏幕作为测量底图并开启卡尺/两点测距，
/// 不创建截图选区、标注工具栏、保存或复制流程。
@MainActor
final class MeasurementController: NSObject {
    static let shared = MeasurementController()

    private var windows: [NSWindow] = []
    private var canvases: [AnnotationCanvas] = []
    private var previousApp: NSRunningApplication?
    private var keyMonitor: Any?
    private var rightClickMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var preparing = false

    var isActive: Bool { preparing || !windows.isEmpty }

    func begin() async {
        guard !isActive,
              !InlineScreenshotController.shared.isActive,
              !SelectionController.shared.isActive else { return }
        guard #available(macOS 14.0, *) else {
            let alert = NSAlert()
            alert.messageText = L("测量需要 macOS 14 或更高版本")
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert)
            return
        }
        ScreenAnnotationController.shared.close()
        preparing = true
        previousApp = NSWorkspace.shared.frontmostApplication
        let screens = NSScreen.screens
        let frozen = await ScreenshotController.shared.captureFrozenScreens()
        preparing = false
        guard !screens.isEmpty else { return }
        let snapshots = screens.compactMap { screen -> (NSScreen, CGImage)? in
            guard let image = frozen[screen.displayID] else { return nil }
            return (screen, image)
        }
        guard snapshots.count == screens.count else {
            previousApp = nil
            let alert = NSAlert()
            alert.messageText = L("测量失败")
            alert.informativeText = L("无法采集当前屏幕画面，请检查屏幕录制权限后重试。")
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert)
            return
        }
        present(snapshots: snapshots)
    }

    private func present(snapshots: [(NSScreen, CGImage)]) {
        NSApp.activate(ignoringOtherApps: true)
        let pointer = NSEvent.mouseLocation
        var targetCanvas: AnnotationCanvas?
        var targetWindow: NSWindow?

        for (screen, image) in snapshots {
            let canvas = AnnotationCanvas(frame: NSRect(origin: .zero, size: screen.frame.size))
            canvas.baseImage = image
            canvas.pointScale = CGFloat(image.width) / max(screen.frame.width, 1)
            canvas.tool = .select
            canvas.allowsImageNavigation = false
            let window = NSWindow(contentRect: screen.frame,
                                  styleMask: .borderless,
                                  backing: .buffered,
                                  defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.level = WindowPresentation.Levels.captureOverlay
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.acceptsMouseMovedEvents = true
            window.contentView = canvas
            windows.append(window)
            canvases.append(canvas)
            if screen.frame.contains(pointer) {
                targetWindow = window
                targetCanvas = canvas
            }
        }
        if targetWindow == nil {
            targetWindow = windows.first
            targetCanvas = canvases.first
        }
        for window in windows {
            Motion.fadeInWindow(window, finalOrigin: window.frame.origin,
                                duration: Motion.fast, makeKey: window === targetWindow)
        }
        for canvas in canvases { canvas.beginMeasure() }
        targetWindow?.makeKey()
        if let targetCanvas { targetWindow?.makeFirstResponder(targetCanvas) }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.close()
                return nil
            }
            return event
        }
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self, self.windows.contains(where: { $0 === event.window }) else { return event }
            // 右键清空当前测量并重新开始悬停卡尺。
            self.canvases.forEach { $0.beginMeasure() }
            return nil
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.close() } }

        Toast.show(title: L("测量"),
                   detail: L("移动鼠标测元素宽高 · 点击两点测间距 · 右键重新测量 · Esc 退出"),
                   level: WindowPresentation.Levels.captureToast)
    }

    func close() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let rightClickMonitor { NSEvent.removeMonitor(rightClickMonitor) }
        rightClickMonitor = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        let closingWindows = windows
        windows.removeAll()
        canvases.removeAll()
        closingWindows.forEach {
            $0.orderOut(nil)
            $0.close()
        }
        let previous = previousApp
        previousApp = nil
        if let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           !previous.isTerminated {
            previous.activate()
        }
    }
}
