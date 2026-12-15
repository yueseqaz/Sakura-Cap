// [INPUT]: 依赖AppKit、HoverIconButton 与 LucideIcon。
// [OUTPUT]: 提供普通窗口注册、置顶、恢复与图钉控件。
// [POS]: Platform 的文档窗口呈现入口，供编辑与工具窗口调用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit

/// Ordinary windows stay in the normal desktop stack. Capture overlays and HUDs
/// deliberately do not use this policy.
@MainActor
enum WindowPresentation {
    private static let windows = NSHashTable<NSWindow>.weakObjects()
    private static let menuActions = WindowMenuActions()

    /// 统一的浮窗层级表：普通窗口 < 提示/工具 < 录制 HUD < 截屏/框选层。
    enum Levels {
        static let normal = NSWindow.Level.normal
        static let floating = NSWindow.Level.floating
        static let scrollingHUD = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        static let toast = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 5)
        static let countdown = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        static let recordingHUD = NSWindow.Level.screenSaver
        static let recordingOverlay = NSWindow.Level.screenSaver
        static let captureOverlay = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        static let captureChrome = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        static let captureToast = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 4)
        static let audioHUD = NSWindow.Level.statusBar
    }

    /// 统一的窗口呈现入口：夹回当前屏幕 → 激活应用 → 置前并成为 key window。
    static func present(_ window: NSWindow) {
        clampToVisibleScreen(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    static func configure(_ window: NSWindow, supportsFullScreen: Bool = false, allowsPinning: Bool = true) {
        guard !windows.contains(window) else { return }
        windows.add(window)
        window.level = .normal
        window.collectionBehavior = supportsFullScreen ? [.fullScreenPrimary] : []
        window.hidesOnDeactivate = false
        if window.styleMask.contains(.closable) { window.styleMask.insert(.miniaturizable) }
        if allowsPinning {
            window.addTitlebarAccessoryViewController(WindowPinControl(window: window))
        }
    }

    /// 显示器拔插/分辨率变化后把窗口拉回可见区域，避免再次打开时留在屏幕外。
    static func clampToVisibleScreen(_ window: NSWindow) {
        let screen = NSScreen.screens.first { $0.frame.intersects(window.frame) }
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        var frame = window.frame
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        if frame != window.frame {
            window.setFrame(frame, display: true)
        }
    }

    static func isPinned(_ window: NSWindow) -> Bool {
        pinControl(for: window)?.isPinned ?? false
    }

    static func setPinned(_ pinned: Bool, for window: NSWindow) {
        pinControl(for: window)?.setPinned(pinned)
    }

    static func setFullScreen(_ active: Bool, for window: NSWindow) {
        pinControl(for: window)?.setFullScreen(active)
    }

    static var openedWindows: [NSWindow] {
        windows.allObjects.filter { $0.isVisible || $0.isMiniaturized }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.windowNumber < $1.windowNumber : order == .orderedAscending
        }
    }

    static func windowsMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: L("已打开的窗口"), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for window in openedWindows {
            let baseTitle = window.title.isEmpty ? L("未命名窗口") : window.title
            let displayTitle = window.isMiniaturized ? "\(baseTitle) (\(L("已最小化")))" : baseTitle
            let entry = NSMenuItem(title: displayTitle, action: #selector(WindowMenuActions.reveal(_:)), keyEquivalent: "")
            entry.target = menuActions
            entry.representedObject = window
            entry.state = window.isKeyWindow ? .on : .off
            if isPinned(window) { entry.image = LucideIcon.pin.image(accessibilityDescription: L("置顶")) }
            menu.addItem(entry)
        }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: L("没有已打开的窗口"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        item.submenu = menu
        return item
    }

    private static func pinControl(for window: NSWindow) -> WindowPinControl? {
        window.titlebarAccessoryViewControllers.compactMap { $0 as? WindowPinControl }.first
    }
}

@MainActor
private final class WindowMenuActions: NSObject {
    @objc func reveal(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? NSWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class WindowPinControl: NSTitlebarAccessoryViewController {
    private weak var owner: NSWindow?
    private let button = HoverIconButton()
    private(set) var isPinned = false
    private var isFullScreen = false

    init(window: NSWindow) {
        owner = window
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 36, height: 28))
        button.frame = NSRect(x: 4, y: 2, width: 28, height: 24)
        button.identifier = .init("windowPinToggle")
        button.cornerRadius = 6
        button.showsActiveBorder = false
        button.inactiveTintColor = .secondaryLabelColor
        button.activeTintColor = SettingsAppearance.focus
        button.setButtonType(.toggle)
        button.target = self
        button.action = #selector(togglePin)
        container.addSubview(button)
        view = container
        refresh()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willEnterFullScreen), name: NSWindow.willEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(didEnterFullScreen), name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(didExitFullScreen), name: NSWindow.didExitFullScreenNotification, object: window)
    }

    required init?(coder: NSCoder) { nil }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        refresh()
    }

    func setFullScreen(_ active: Bool) {
        isFullScreen = active
        refresh()
    }

    @objc private func togglePin() { setPinned(!isPinned) }
    @objc private func willEnterFullScreen() { setFullScreen(true) }
    @objc private func didEnterFullScreen() { setFullScreen(true) }
    @objc private func didExitFullScreen() { setFullScreen(false) }

    private func refresh() {
        owner?.level = isPinned && !isFullScreen ? .floating : .normal
        button.state = isPinned ? .on : .off
        button.isActiveState = isPinned && !isFullScreen
        button.isEnabled = !isFullScreen
        let title = isFullScreen ? L("全屏模式下不可置顶") : (isPinned ? L("取消置顶") : L("置顶"))
        button.image = (isPinned ? LucideIcon.pin : .pinOff).image(accessibilityDescription: title)
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }
}
