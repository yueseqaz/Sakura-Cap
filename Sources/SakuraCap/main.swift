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
        let edit = NSMenu()
        edit.addItem(withTitle: L("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("全选"), action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.title = L("编辑")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(editItem)
        return main
    }()
    app.run()
}
