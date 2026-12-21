// [INPUT]: 依赖 AppKit、Combine、SelectionTextReader、AppSettings、TranslationWindow 与引导权限。
// [OUTPUT]: 提供划词手势监听、悬浮译标面板、右键菜单与快捷键取词入口。
// [POS]: UI 的划词翻译交互层，将选中文字交给现有 TranslationPresenter 与翻译服务。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import ApplicationServices
import Combine

/// 划词翻译总控：
/// - 全局监听鼠标拖选 / 双击 / 三击，在松开后读取选区并在光标旁浮出玻璃译标；
/// - 点击译标复用现有翻译窗口与服务，自动翻译并支持回填原应用；
/// - 全局快捷键直接抓取当前选区，无选区时打开空白翻译窗口；
/// - 不触碰剪贴板（AX 可读时），AX 兜底路径无损暂存并还原剪贴板。
@MainActor
final class SelectionTranslationController: NSObject {
    static let shared = SelectionTranslationController()

    var isSuppressed: (() -> Bool)?

    private struct MouseDown {
        let point: CGPoint          // Quartz 屏幕坐标（主屏左上为原点），与 AX 命中测试同系
        let timestamp: TimeInterval
        let pid: pid_t
        let bundleID: String?
        let clickCount: Int
        let pasteboardCount: Int
        let optionHeld: Bool
    }

    private var dragMonitor: Any?
    private var dismissGlobalMonitor: Any?
    private var dismissLocalMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?
    private var settingCancellable: AnyCancellable?
    private var started = false

    private var mouseDown: MouseDown?
    private var downProbe: Task<SelectionAXReader.Result, Never>?
    private var inspectTask: Task<Void, Never>?

    private var panel: NSPanel?
    private var autoHideWorkItem: DispatchWorkItem?
    private var pendingText: String?
    private var pendingApp: NSRunningApplication?
    private var pendingAnchor: NSPoint = .zero
    private var isContextMenuOpen = false

    nonisolated static let bubbleSize = NSSize(width: 24, height: 24)

    private override init() {
        super.init()
    }

    /// 应用启动时调用一次：订阅设置开关并开始/停止划词手势监听。
    func start() {
        guard !started else { return }
        started = true
        settingCancellable = AppSettings.shared.$selectionTranslateEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.syncEnabled(enabled) }
        syncEnabled(AppSettings.shared.selectionTranslateEnabled)
    }

    func syncEnabled(_ enabled: Bool) {
        if enabled {
            installDragMonitorIfNeeded()
        } else {
            teardownAll()
        }
    }

    func dismissImmediate() {
        cancelInspection()
        hideBubble()
    }

    private func installDragMonitorIfNeeded() {
        guard dragMonitor == nil else { return }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleGlobalMouseEvent(event)
            }
        }
    }

    private func teardownAll() {
        cancelInspection()
        hideBubble()
        if let monitor = dragMonitor {
            NSEvent.removeMonitor(monitor)
            dragMonitor = nil
        }
    }

    private func cancelInspection() {
        mouseDown = nil
        downProbe?.cancel()
        downProbe = nil
        inspectTask?.cancel()
        inspectTask = nil
    }

    // MARK: - 全局鼠标手势

    private func handleGlobalMouseEvent(_ event: NSEvent) {
        guard AppSettings.shared.selectionTranslateEnabled, AXIsProcessTrusted() else {
            dismissImmediate()
            return
        }
        if isSuppressed?() == true {
            dismissImmediate()
            return
        }
        let cgPoint = event.cgEvent?.location ?? Self.quartzPoint(fromCocoa: NSEvent.mouseLocation)
        let pressedMods = event.modifierFlags.intersection([.command, .control, .option])

        switch event.type {
        case .leftMouseDown:
            dismissImmediate()
            guard let app = SelectionTextGrabber.currentExternalFrontmostApp(),
                  !SelectionGesture.isSensitiveBundleID(app.bundleIdentifier) else { return }
            let allowOption = SelectionGesture.allowsOptionSelectionDrag(forBundleID: app.bundleIdentifier)
            let blockedMods: NSEvent.ModifierFlags = allowOption ? [.command, .control] : [.command, .control, .option]
            guard pressedMods.intersection(blockedMods).isEmpty else { return }
            let pid = app.processIdentifier
            let start = MouseDown(point: cgPoint,
                                  timestamp: event.timestamp,
                                  pid: pid,
                                  bundleID: app.bundleIdentifier,
                                  clickCount: event.clickCount,
                                  pasteboardCount: NSPasteboard.general.changeCount,
                                  optionHeld: pressedMods.contains(.option))
            mouseDown = start
            downProbe = Task {
                var result = await SelectionAXReader.read(pid: pid, at: cgPoint)
                // 已经拖开或松手时读到的可能是这次的新选区，不能当成旧选区参与过滤。
                if case .text = result {
                    let now = CGEvent(source: nil)?.location ?? cgPoint
                    if NSEvent.pressedMouseButtons & 1 == 0 || hypot(now.x - cgPoint.x, now.y - cgPoint.y) >= 6 {
                        result = .unavailable
                    }
                }
                return result
            }

        case .leftMouseUp:
            guard let start = mouseDown, let before = downProbe else { return }
            mouseDown = nil
            let clicks = max(start.clickCount, event.clickCount)
            let dragDistance = hypot(cgPoint.x - start.point.x, cgPoint.y - start.point.y)
            let allowOption = SelectionGesture.allowsOptionSelectionDrag(forBundleID: start.bundleID)
            let blockedMods: NSEvent.ModifierFlags = allowOption ? [.command, .control] : [.command, .control, .option]
            let hasDisqualifying = !pressedMods.intersection(blockedMods).isEmpty
            guard SelectionGesture.shouldInspect(
                dragDistance: dragDistance,
                durationSeconds: event.timestamp - start.timestamp,
                clickCount: clicks,
                hasDisqualifyingModifiers: hasDisqualifying
            ) else {
                cancelInspection()
                return
            }
            let upPoint = cgPoint
            let anchor = Self.cocoaPoint(fromQuartz: upPoint)
            installDismissMonitors()
            inspectTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if !Task.isCancelled {
                        self.downProbe = nil
                        self.inspectTask = nil
                        if self.panel == nil { self.hideBubble() }
                    }
                }
                let prior = await before.value
                guard prior != .blocked else { return }

                // 1) 优先 AX 选区；同时兼容 Copy-on-Select 终端自动写入剪贴板的情况。
                for delay in [85, 160] {
                    try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                    guard !Task.isCancelled,
                          let app = self.sourceApp(for: start.pid, allowOptionHeld: allowOption) else { return }
                    if NSPasteboard.general.changeCount != start.pasteboardCount,
                       let autoCopied = NSPasteboard.general.string(forType: .string),
                       SelectionGesture.isValidSelection(autoCopied) {
                        let trimmed = autoCopied.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.showBubble(text: trimmed, sourceApp: app, near: anchor)
                        return
                    }
                    let result = await SelectionAXReader.read(pid: start.pid, at: upPoint)
                    guard !Task.isCancelled,
                          let app = self.sourceApp(for: start.pid, allowOptionHeld: allowOption) else { return }
                    if result == .blocked { return }
                    if case .text(let text) = result, clicks >= 2 || result != prior {
                        guard SelectionGesture.isValidSelection(text) else { return }
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.showBubble(text: trimmed, sourceApp: app, near: anchor)
                        return
                    }
                }

                // 2) AX 不透明应用：暂存剪贴板，优先点菜单「拷贝」，必要时受控合成 ⌘C，然后无损还原。
                guard clicks >= 2 || dragDistance >= 10,
                      self.sourceApp(for: start.pid, allowOptionHeld: allowOption) != nil else { return }
                let command = await SelectionTextGrabber.planClipboardCommand(
                    pid: start.pid, bundleID: start.bundleID, commandKey: "C", pointer: upPoint
                )
                guard !Task.isCancelled, command.plan != .skip,
                      self.sourceApp(for: start.pid, allowOptionHeld: allowOption) != nil else { return }
                guard let grabbed = await SelectionTextGrabber.copySelectionForBubble(
                    command: command,
                    waitModifiers: start.optionHeld || allowOption
                ) else { return }
                guard !Task.isCancelled,
                      let source = self.sourceApp(for: start.pid, allowOptionHeld: true),
                      SelectionGesture.isValidSelection(grabbed) else { return }
                self.showBubble(text: grabbed, sourceApp: source, near: anchor)
            }

        default:
            break
        }
    }

    private func sourceApp(for pid: pid_t, allowOptionHeld: Bool = false) -> NSRunningApplication? {
        let blockedMods: NSEvent.ModifierFlags = allowOptionHeld ? [.command, .control] : [.command, .control, .option]
        guard !Task.isCancelled,
              AppSettings.shared.selectionTranslateEnabled,
              isSuppressed?() != true,
              !SelectionTextGrabber.isBusy,
              AXIsProcessTrusted(),
              NSEvent.modifierFlags.intersection(blockedMods).isEmpty,
              let app = SelectionTextGrabber.currentExternalFrontmostApp(),
              app.processIdentifier == pid,
              !SelectionGesture.isSensitiveBundleID(app.bundleIdentifier) else { return nil }
        return app
    }

    // MARK: - 悬浮译标

    static func bubbleFrame(near point: NSPoint, size: NSSize = bubbleSize) -> NSRect {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 8
        let margin: CGFloat = 4
        var x = point.x + gap
        var y = point.y - size.height - gap
        if x + size.width > visible.maxX - margin { x = point.x - size.width - gap }
        if y < visible.minY + margin { y = point.y + gap }
        x = min(max(x, visible.minX + margin), visible.maxX - size.width - margin)
        y = min(max(y, visible.minY + margin), visible.maxY - size.height - margin)
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    private func showBubble(text: String, sourceApp: NSRunningApplication, near cursor: NSPoint) {
        pendingText = text
        pendingApp = sourceApp
        pendingAnchor = cursor
        isContextMenuOpen = false

        panel?.orderOut(nil)
        panel = nil

        let frame = Self.bubbleFrame(near: cursor)
        let p = NSPanel(contentRect: frame,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.sharingType = .none

        let button = SelectionBubbleButtonView(frame: NSRect(origin: .zero, size: frame.size))
        button.toolTip = L("翻译选中文字")
        button.onTrigger = { [weak self] in self?.triggerPendingTranslation() }
        button.onContextMenu = { [weak self, weak button] event in
            guard let self, let button else { return }
            self.presentContextMenu(for: button, event: event)
        }
        button.onHoverChanged = { [weak self] hovering in
            guard let self else { return }
            if hovering {
                self.autoHideWorkItem?.cancel()
                self.autoHideWorkItem = nil
            } else if !self.isContextMenuOpen {
                self.scheduleAutoHide(after: 1.8)
            }
        }

        let host = SelectionBubbleHostView(frame: NSRect(origin: .zero, size: frame.size), button: button)
        p.contentView = host
        self.panel = p
        Motion.fadeInWindow(p,
                            finalOrigin: frame.origin,
                            slideY: Motion.reduceMotion ? 0 : 2.5,
                            duration: 0.11)
        scheduleAutoHide(after: 4.5)
    }

    private func triggerPendingTranslation() {
        let text = pendingText
        let source = pendingApp
        let anchor = pendingAnchor
        hideBubble()
        guard let text, !text.isEmpty else { return }
        TranslationPresenter.shared.present(original: text, autoTranslate: true,
                                            sourceApp: source, anchor: anchor)
    }

    private func presentContextMenu(for view: NSView, event: NSEvent) {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        isContextMenuOpen = true
        let menu = NSMenu()
        menu.autoenablesItems = false
        let translateItem = NSMenuItem(title: L("立即翻译"), action: #selector(menuTranslateClicked), keyEquivalent: "")
        translateItem.target = self
        menu.addItem(translateItem)
        let settingsItem = NSMenuItem(title: L("划词翻译设置…"), action: #selector(menuSettingsClicked), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        let disableItem = NSMenuItem(title: L("关闭悬浮译标"), action: #selector(menuDisableClicked), keyEquivalent: "")
        disableItem.target = self
        menu.addItem(disableItem)
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        isContextMenuOpen = false
        if panel != nil { scheduleAutoHide(after: 1.5) }
    }

    @objc private func menuTranslateClicked() { triggerPendingTranslation() }

    @objc private func menuSettingsClicked() {
        hideBubble()
        StatusItemController.showSettings(section: "assist")
    }

    @objc private func menuDisableClicked() {
        hideBubble()
        AppSettings.shared.selectionTranslateEnabled = false
    }

    private func installDismissMonitors() {
        guard dismissGlobalMonitor == nil else { return }
        dismissGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            // 忽略自身合成的瞬态 ⌘C / ⌘V，避免取词或回填时误关浮标。
            if event.type == .keyDown,
               event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SelectionTextGrabber.syntheticEventTag {
                return
            }
            MainActor.assumeIsolated { self?.dismissImmediate() }
        }
        dismissLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            if let self, self.panel == nil || event.window !== self.panel {
                self.dismissImmediate()
            }
            return event
        }
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissImmediate() }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = dismissGlobalMonitor { NSEvent.removeMonitor(monitor); dismissGlobalMonitor = nil }
        if let monitor = dismissLocalMonitor { NSEvent.removeMonitor(monitor); dismissLocalMonitor = nil }
        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }
    }

    private func scheduleAutoHide(after seconds: TimeInterval) {
        autoHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.hideBubble() }
        }
        autoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func hideBubble() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        removeDismissMonitors()
        if let panel {
            Motion.fadeOutWindow(panel, duration: 0.10)
        }
        panel = nil
        pendingText = nil
        pendingApp = nil
    }

    // MARK: - 全局快捷键

    /// 快捷键「划词翻译」：抓取当前选区并自动翻译；无选区时打开空白翻译窗口。
    func triggerTranslationFromHotKey() {
        dismissImmediate()
        guard AXIsProcessTrusted() else {
            _ = PermissionCenter.requestAXAccessibility()
            Toast.show(title: L("划词翻译需要「辅助功能」权限"),
                       detail: L("请在系统设置中允许 Sakura-Cap，然后重试。"),
                       actionTitle: L("打开设置")) {
                PermissionCenter.openAccessibilitySettings()
            }
            return
        }
        let frontApp = SelectionTextGrabber.currentExternalFrontmostApp()
        let anchor = NSEvent.mouseLocation
        Task { @MainActor in
            let result = await SelectionTextGrabber.grabSelection(preferredFrontApp: frontApp)
            if let text = result.text, SelectionGesture.isValidSelection(text) {
                TranslationPresenter.shared.present(
                    original: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    autoTranslate: true,
                    sourceApp: result.sourceApp,
                    anchor: anchor
                )
            } else if let app = result.sourceApp ?? frontApp,
                      !SelectionGesture.isSensitiveBundleID(app.bundleIdentifier) {
                TranslationPresenter.shared.present(original: "", autoTranslate: false,
                                                    sourceApp: nil, anchor: anchor)
            }
        }
    }

    // MARK: - 坐标换算

    private static func quartzPoint(fromCocoa point: NSPoint) -> CGPoint {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: point.x, y: primaryTop - point.y)
    }

    private static func cocoaPoint(fromQuartz point: CGPoint) -> NSPoint {
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return NSPoint(x: point.x, y: primaryTop - point.y)
    }
}

/// 悬浮译标宿主：玻璃背板在下、可点击按钮在上。
@MainActor
private final class SelectionBubbleHostView: NSView {
    let button: SelectionBubbleButtonView

    init(frame: NSRect, button: SelectionBubbleButtonView) {
        self.button = button
        super.init(frame: frame)
        let backdrop = GlassBackdropView(frame: bounds,
                                         role: .floatingPanel,
                                         cornerRadius: frame.height / 2,
                                         capsule: true,
                                         preferDarkChrome: true,
                                         interactive: true)
        backdrop.autoresizingMask = [.width, .height]
        button.frame = bounds
        button.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }
}

/// 24×24 圆形玻璃译标：左键翻译，右键弹出菜单。
@MainActor
private final class SelectionBubbleButtonView: NSView {
    var onTrigger: (() -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    private var hovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L("翻译选中文字"))
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onTrigger?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onContextMenu?(event)
    }

    override func accessibilityPerformPress() -> Bool {
        onTrigger?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let alpha: CGFloat = hovered ? 1.0 : 0.9
        let color = NSColor.white.withAlphaComponent(alpha)
        let image = LucideIcon.languages.tintedImage(color, size: 13)
        let size = image.size
        let rect = NSRect(x: (bounds.width - size.width) / 2,
                          y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha,
                   respectFlipped: true, hints: nil)
    }
}
