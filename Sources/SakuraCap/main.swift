import AppKit

// 权限探针子进程：只回答「磁盘上的 TCC 授权是否已开」，用于判断是否需要重启应用生效。
if CommandLine.arguments.contains("--check-screen-capture-granted") {
    exit(CGPreflightScreenCaptureAccess() ? 0 : 1)
}
if CommandLine.arguments.contains("--check-input-monitoring-granted") {
    exit(CGPreflightListenEventAccess() ? 0 : 1)
}
if CommandLine.arguments.contains("--check-accessibility-granted") {
    exit(CGPreflightPostEventAccess() ? 0 : 1)
}

// 图床上传探针：用于本地 mock 服务回归，不启动 AppKit。
if ImageHostProbe.runIfRequested() { exit(0) }

// MCP stdio 模式：由主程序直接提供本地 MCP 协议（工具清单在 app 内，调用转发给运行中的实例）。
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--mcp" {
    exit(MCPServer.run())
}

// Worker mode must exit before creating AppDelegate or scheduling OCR prewarm.
if OCRWorker.runIfRequested() { exit(0) }
// 录制探针：同样在 AppDelegate 之前接管，用于首帧亮度回归。
if RecordingProbe.runIfRequested() { exit(0) }
if RecordingProbe.runWriterIfRequested() { exit(0) }
if RecordingProbe.runRegionIfRequested() { exit(0) }
if RecordingProbe.runHUDIfRequested() { exit(0) }
if RecordingProbe.runScrollingHUDShotIfRequested() { exit(0) }
if RecordingProbe.runRecordingHUDShotIfRequested() { exit(0) }
if RecordingProbe.runOnboardingShotIfRequested() { exit(0) }

// Sakura-Cap 入口：无 Dock 图标（LSUIElement + accessory policy），全部 UI 挂在状态栏。
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    // accessory 应用没有主菜单时，文本框收不到 ⌘C/⌘V/⌘X/⌘A（按键等价经主菜单派发到
    // 第一响应者）。装一个仅含标准编辑命令的极简主菜单；nil target 自动路由。
    // 刻意不含撤销/重做：⌘Z 被工作台窗口用于剪辑撤销，不能在这里被菜单截走。
    app.mainMenu = {
        // 应用菜单：提供标准的关于 / 隐藏 / 退出（⌘Q）快捷键
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("关于 Sakura-Cap"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("隐藏 Sakura-Cap"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: L("隐藏其他"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: L("全部显示"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("退出 Sakura-Cap"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.title = "Sakura-Cap"
        appItem.submenu = appMenu

        // 编辑菜单：accessory 应用的文本框必须靠主菜单派发 ⌘C/⌘V 等
        let edit = NSMenu()
        edit.addItem(withTitle: L("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("全选"), action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.title = L("编辑")
        editItem.submenu = edit

        // 窗口菜单：⌘W 关闭、⌘M 最小化、缩放与前置全部窗口
        let windowMenu = NSMenu(title: L("窗口"))
        windowMenu.addItem(withTitle: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: L("缩放"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: L("前置全部窗口"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        let windowItem = NSMenuItem()
        windowItem.title = L("窗口")
        windowItem.submenu = windowMenu
        app.windowsMenu = windowMenu

        let main = NSMenu()
        main.addItem(appItem)
        main.addItem(editItem)
        main.addItem(windowItem)
        return main
    }()
    app.run()
}
