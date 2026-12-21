// [INPUT]: 依赖 ApplicationServices、AppKit、CoreGraphics 与领域权限状态。
// [OUTPUT]: 提供选区 AX 读取、安全护栏、剪贴板无损取词与译文回填。
// [POS]: 划词翻译的领域取词层，优先不触碰剪贴板的 AX 读取，必要时以受控复制兜底。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import ApplicationServices
import CoreGraphics

/// 通过辅助功能树读取其他应用当前选中的文字。
/// 打印日志时绝不输出选区文本内容，只记录方式与状态。
enum SelectionAXReader {
    enum Result: Equatable {
        case text(String)
        case unavailable
        case blocked
    }

    enum MenuItemProbe {
        case enabled(AXUIElement)
        case disabled
        case unavailable

        var item: AXUIElement? {
            if case .enabled(let item) = self { return item }
            return nil
        }
    }

    private static let timeout: Float = 0.06
    private static let ancestryAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute,
                                             "AXContainsProtectedContent" as CFString] as CFArray
    private static let menuItemShortcutAttributes = [kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute,
                                                     kAXEnabledAttribute] as CFArray
    private static let ignoredHitRoles: Set<String> = [
        "AXButton", "AXScrollBar", "AXValueIndicator", "AXSlider", "AXSplitter", "AXMenuBar",
        "AXMenuBarItem", "AXMenuItem", "AXMenu", "AXPopUpButton", "AXToolbar", "AXTabGroup",
        "AXRadioButton", "AXCheckBox", "AXDisclosureTriangle", "AXCloseButton", "AXMinimizeButton",
        "AXZoomButton", "AXFullScreenButton", "AXIncrementor", "AXColorWell", "AXDockItem"
    ]

    static func read(pid: pid_t, at point: CGPoint? = nil) async -> Result {
        guard pid > 0, AXIsProcessTrusted(), !Task.isCancelled else { return .blocked }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        // 让 Chromium 按需建立网页 AX 树；只读角色，不开启屏幕阅读器模式。
        _ = attribute(kAXRoleAttribute, of: app)

        let hit = point.flatMap { location -> AXUIElement? in
            var element: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(location.x), Float(location.y), &element) == .success else {
                return nil
            }
            return element
        }
        var focused = asElement(attribute(kAXFocusedUIElementAttribute, of: app))
        if focused == nil,
           let systemFocus = asElement(attribute(kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide())) {
            var owner: pid_t = 0
            if AXUIElementGetPid(systemFocus, &owner) == .success, owner == pid { focused = systemFocus }
        }

        // 命中节点、文档节点与焦点输入框可能不是同一个元素：
        // 先检查命中/焦点两条父链的密码保护，再逐级读取选区文字。
        var candidates: [(element: AXUIElement, role: String)] = []
        for leaf in [hit, focused] {
            var current = leaf
            for _ in 0..<12 {
                guard !Task.isCancelled else { return .blocked }
                guard let node = current, !candidates.contains(where: { CFEqual($0.element, node) }) else { break }
                AXUIElementSetMessagingTimeout(node, timeout)
                var values: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(node, ancestryAttributes, [], &values) == .success,
                      let attrs = values as? [AnyObject], attrs.count == 4 else { break }
                let role = attrs[0] as? String ?? ""
                let subrole = attrs[1] as? String
                let containsProtected = (attrs[3] as? NSNumber)?.boolValue == true
                if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole || containsProtected {
                    return .blocked
                }
                if let hit, CFEqual(node, hit), ignoredHitRoles.contains(role) { return .blocked }
                if role == kAXWindowRole || role == "AXApplication" { break }
                candidates.append((node, role))
                if role == "AXWebArea" { break }
                current = asElement(attrs[2])
            }
        }
        for candidate in candidates {
            guard !Task.isCancelled else { return .blocked }
            if let text = selectedText(of: candidate.element, role: candidate.role) {
                return .text(text)
            }
        }
        return .unavailable
    }

    /// 鼠标位置下的元素角色；用于判断能不能安全地发送合成 ⌘C / ⌘V。
    static func elementRole(pid: pid_t, at point: CGPoint) -> String? {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        AXUIElementSetMessagingTimeout(element, timeout)
        return attribute(kAXRoleAttribute, of: element) as? String
    }

    /// 键盘焦点元素的角色；快捷键取词按焦点而不是鼠标位置判断。
    static func focusedElementRole(pid: pid_t) -> String? {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var focused = asElement(attribute(kAXFocusedUIElementAttribute, of: app))
        if focused == nil,
           let systemFocus = asElement(attribute(kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide())) {
            var owner: pid_t = 0
            if AXUIElementGetPid(systemFocus, &owner) == .success, owner == pid { focused = systemFocus }
        }
        guard let focused else { return nil }
        AXUIElementSetMessagingTimeout(focused, timeout)
        return attribute(kAXRoleAttribute, of: focused) as? String
    }

    /// 扫描应用菜单栏前几项，查找快捷键为 ⌘<key> 的标准菜单项（如拷贝 C、粘贴 V）。
    static func probeMenuItem(pid: pid_t, commandKey: String) -> MenuItemProbe {
        guard pid > 0, AXIsProcessTrusted() else { return .unavailable }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let menuBar = asElement(attribute(kAXMenuBarAttribute, of: app)) else { return .unavailable }
        AXUIElementSetMessagingTimeout(menuBar, timeout)
        guard let topItems = attribute(kAXChildrenAttribute, of: menuBar) as? [AXUIElement], topItems.count > 1 else {
            return .unavailable
        }
        // 标准菜单栏顺序：Apple、应用、文件、编辑、显示…；优先检查编辑/文件，跳过书签和历史大菜单。
        let probeOrder = [3, 2, 4, 1].filter { $0 < topItems.count }
        for index in probeOrder {
            let barItem = topItems[index]
            AXUIElementSetMessagingTimeout(barItem, timeout)
            guard let menus = attribute(kAXChildrenAttribute, of: barItem) as? [AXUIElement],
                  let menu = menus.first else { continue }
            AXUIElementSetMessagingTimeout(menu, timeout)
            guard let items = attribute(kAXChildrenAttribute, of: menu) as? [AXUIElement] else { continue }
            for item in items.prefix(40) {
                AXUIElementSetMessagingTimeout(item, timeout)
                var values: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(item, menuItemShortcutAttributes, [], &values) == .success,
                      let attrs = values as? [AnyObject], attrs.count == 3 else { continue }
                guard let cmdChar = attrs[0] as? String, cmdChar.uppercased() == commandKey.uppercased() else { continue }
                let modifiers = (attrs[1] as? NSNumber)?.uint32Value ?? 0
                guard modifiers == 0 else { continue }
                let enabled = (attrs[2] as? NSNumber)?.boolValue ?? true
                return enabled ? .enabled(item) : .disabled
            }
        }
        return .unavailable
    }

    @discardableResult
    static func pressMenuItem(_ item: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(item, timeout)
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private static func selectedText(of node: AXUIElement, role: String) -> String? {
        // 网页选区可能跨多个文字节点：优先读取文档的 text marker 范围。
        if let markers = attribute("AXSelectedTextMarkerRange", of: node),
           let text = parameterizedString(of: node, attribute: "AXStringForTextMarkerRange", parameter: markers) {
            return text
        }
        if let text = nonblank(attribute(kAXSelectedTextAttribute, of: node) as? String) {
            return text
        }
        guard let rangeValue = attribute(kAXSelectedTextRangeAttribute, of: node),
              CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range),
              range.location >= 0, range.length > 0 else { return nil }
        if let text = parameterizedString(of: node, attribute: kAXStringForRangeParameterizedAttribute as String,
                                          parameter: rangeValue) {
            return text
        }
        // 某些原生文本框只提供范围与完整文本，此时按 UTF-16 范围截取选中部分。
        guard role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXStaticTextRole,
              let fullText = attribute(kAXValueAttribute, of: node) as? String else { return nil }
        let nsText = fullText as NSString
        let nsRange = NSRange(location: range.location, length: range.length)
        guard nsRange.location + nsRange.length <= nsText.length else { return nil }
        return nonblank(nsText.substring(with: nsRange))
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func asElement(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private static func parameterizedString(of node: AXUIElement, attribute: String, parameter: CFTypeRef) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(node, attribute as CFString, parameter, &value) == .success else {
            return nil
        }
        return nonblank(value as? String)
    }

    private static func nonblank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

/// 划词翻译的通用护栏：敏感应用、选区有效性、能否安全发送合成按键。
enum SelectionGesture {
    /// 与 MSnip 对齐的密码管理器 / 凭据库 bundle 前缀；划词取词与回填兜底都跳过。
    private static let sensitiveBundlePrefixes: [String] = [
        "com.1password.", "com.agilebits.onepassword", "com.apple.passwords", "com.apple.keychainaccess",
        "com.bitwarden.", "com.dashlane.", "org.keepassxc.", "com.lastpass.", "in.sinew.enpass", "com.enpass."
    ]

    /// 允许按住 ⌥ 拖选划词的终端与编辑器（同时允许合成 ⌘C / ⌘V）。
    static let terminalOrEditorBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp",
        "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty", "co.zeit.hyper",
        "com.github.wez.wezterm", "com.raphaelamorim.rio", "com.termius-dmg.mac", "com.termius.mac",
        "org.tabby", "com.eugeny.tabby",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf", "com.codeium.windsurf", "dev.zed.Zed",
        "com.sublimetext.4", "com.sublimetext.3", "com.panic.Nova",
        "com.apple.TextEdit", "com.apple.Pages", "com.apple.iWork.Pages", "com.apple.Notes",
        "md.obsidian", "notion.id", "com.linear", "com.apple.dt.Xcode",
        "com.barebones.bbedit", "com.coteditor.CotEditor", "com.electron.lapce", "dev.zed.Zed-Preview"
    ]

    /// 常见会暴露可选中文字的应用：仅用于允许合成按键，不放开 ⌥ 拖选。
    private static let otherKnownTextBundleIDs: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.brave.Browser", "app.zen-browser.zen",
        "com.apple.Preview", "com.apple.Mail", "com.apple.MobileSMS"
    ]

    static func isSensitiveBundleID(_ bundleID: String?) -> Bool {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return false }
        return sensitiveBundlePrefixes.contains { raw.hasPrefix($0) }
    }

    static func isValidSelection(_ text: String?) -> Bool {
        guard let text else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.utf16.count <= 6000
    }

    static func isTextRole(_ role: String?) -> Bool {
        guard let role else { return false }
        switch role {
        case kAXTextFieldRole, kAXTextAreaRole, kAXStaticTextRole, kAXComboBoxRole, "AXWebArea", "AXLink":
            return true
        default:
            return false
        }
    }

    static func isTerminalOrEditorApp(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if terminalOrEditorBundleIDs.contains(bundleID) { return true }
        return bundleID.hasPrefix("com.jetbrains.")
    }

    static func isKnownTextApp(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return isTerminalOrEditorApp(bundleID) || otherKnownTextBundleIDs.contains(bundleID)
    }

    /// 终端 / 代码编辑器的 TUI 场景常用 ⌥ 拖选；这些应用允许按住 ⌥ 触发划词。
    static func allowsOptionSelectionDrag(forBundleID bundleID: String?) -> Bool {
        isTerminalOrEditorApp(bundleID)
    }

    /// 判定一次左键抬起手势是否值得读取选区（与 MSnip 的手势过滤一致）。
    static func shouldInspect(dragDistance: CGFloat,
                              durationSeconds: TimeInterval,
                              clickCount: Int,
                              hasDisqualifyingModifiers: Bool) -> Bool {
        guard !hasDisqualifyingModifiers else { return false }
        if clickCount == 2 || clickCount == 3 {
            return durationSeconds >= 0 && durationSeconds <= 1.2
        }
        return dragDistance >= 6.0 && durationSeconds >= 0.03 && durationSeconds <= 8.0
    }

    /// 只有文本元素或已知终端 / 编辑器才允许发送合成按键，避免远程桌面把 ⌘C 变成本地字符 `c`。
    static func allowsSyntheticCommandKey(bundleID: String?, role: String?) -> Bool {
        isTextRole(role) || isKnownTextApp(bundleID)
    }
}

/// 划词取词与译文回填：
/// 1. 零剪贴板污染的 AX 读取；
/// 2. AX 不透明应用先暂存剪贴板，再点应用菜单「拷贝」或受控合成 ⌘C，随后无损还原；
/// 3. 回填时写入译文，激活原应用并优先点「粘贴」菜单。
@MainActor
enum SelectionTextGrabber {
    struct GrabResult {
        let text: String?
        let sourceApp: NSRunningApplication?
        let needsAccessibilityHint: Bool
        var copyBlocked = false
    }

    struct ClipboardCommand {
        enum Plan {
            case menuPress, menuPressThenKey, keyOnly, skip
        }
        let plan: Plan
        let menuItem: AXUIElement?
    }

    private struct PasteboardItemSnapshot {
        let entries: [(NSPasteboard.PasteboardType, Data)]
    }

    nonisolated static let syntheticEventTag: Int64 = 0x534B_4350
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    private static let maxSnapshotBytes = 16 * 1024 * 1024
    private static let keyA: CGKeyCode = 0x00
    private static let keyC: CGKeyCode = 0x08
    private static let keyV: CGKeyCode = 0x09

    private(set) static var isBusy = false

    static func reserve() -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        return true
    }

    static func currentExternalFrontmostApp() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        return app
    }

    /// 快捷键划词：AX 读取优先，读不到时按焦点角色决定是否受控复制。
    static func grabSelection(preferredFrontApp: NSRunningApplication? = nil) async -> GrabResult {
        guard reserve() else {
            return GrabResult(text: nil, sourceApp: nil, needsAccessibilityHint: false)
        }
        var releaseOnReturn = true
        defer { if releaseOnReturn { isBusy = false } }

        let frontApp = preferredFrontApp ?? currentExternalFrontmostApp()
        guard AXIsProcessTrusted() else {
            return GrabResult(text: nil, sourceApp: frontApp, needsAccessibilityHint: frontApp != nil)
        }
        if SelectionGesture.isSensitiveBundleID(frontApp?.bundleIdentifier) {
            return GrabResult(text: nil, sourceApp: frontApp, needsAccessibilityHint: false)
        }
        guard let frontApp else {
            return GrabResult(text: nil, sourceApp: nil, needsAccessibilityHint: false)
        }
        switch await SelectionAXReader.read(pid: frontApp.processIdentifier) {
        case .blocked:
            return GrabResult(text: nil, sourceApp: frontApp, needsAccessibilityHint: false)
        case .text(let text):
            return GrabResult(text: text, sourceApp: frontApp, needsAccessibilityHint: false)
        case .unavailable:
            break
        }

        let pid = frontApp.processIdentifier
        let command = await planClipboardCommand(pid: pid, bundleID: frontApp.bundleIdentifier,
                                                 commandKey: "C", pointer: nil)
        guard currentExternalFrontmostApp()?.processIdentifier == pid else {
            return GrabResult(text: nil, sourceApp: nil, needsAccessibilityHint: false)
        }
        guard command.plan != .skip else {
            return GrabResult(text: nil, sourceApp: frontApp, needsAccessibilityHint: false, copyBlocked: true)
        }
        let copied = await copyViaControlledCommand(
            selectAllFirst: false,
            waitModifiers: false,
            waitSeconds: 0.35,
            lateWatchSeconds: 0.8,
            menuItem: command.menuItem,
            allowKeystroke: command.plan != .menuPress
        )
        releaseOnReturn = !copied.watchingLateCopy
        return GrabResult(text: copied.text, sourceApp: frontApp, needsAccessibilityHint: false)
    }

    /// 划词浮标兜底：超时更短，避免浮标等待过久。
    static func copySelectionForBubble(command: ClipboardCommand, waitModifiers: Bool) async -> String? {
        guard command.plan != .skip, reserve() else { return nil }
        let copied = await copyViaControlledCommand(
            selectAllFirst: false,
            waitModifiers: waitModifiers,
            waitSeconds: 0.16,
            lateWatchSeconds: 0.35,
            menuItem: command.menuItem,
            allowKeystroke: command.plan != .menuPress
        )
        if !copied.watchingLateCopy { isBusy = false }
        return copied.text
    }

    /// 在后台执行 AX 菜单探测与角色读取，决定菜单点击、合成按键或放弃。
    static func planClipboardCommand(pid: pid_t, bundleID: String?, commandKey: String,
                                     pointer: CGPoint?) async -> ClipboardCommand {
        let probeAndRole: (SelectionAXReader.MenuItemProbe, String?) = await Task.detached(priority: .userInitiated) {
            let probe = SelectionAXReader.probeMenuItem(pid: pid, commandKey: commandKey)
            let role = pointer.map { SelectionAXReader.elementRole(pid: pid, at: $0) }
                ?? SelectionAXReader.focusedElementRole(pid: pid)
            return (probe, role)
        }.value
        let (probe, role) = probeAndRole
        let allowsKeystroke = SelectionGesture.allowsSyntheticCommandKey(bundleID: bundleID, role: role)
        // 与 MSnip 一致：应用菜单里有可用的「拷贝 / 粘贴」时，即便不能安全合成按键也直接点菜单项；
        // 只有找不到菜单项时才退到合成按键，而合成按键仍受文字元素 / 已知终端编辑器护栏限制。
        switch probe {
        case .enabled(let item):
            return ClipboardCommand(plan: allowsKeystroke ? .menuPressThenKey : .menuPress, menuItem: item)
        case .disabled:
            return ClipboardCommand(plan: .skip, menuItem: nil)
        case .unavailable:
            return ClipboardCommand(plan: allowsKeystroke ? .keyOnly : .skip, menuItem: nil)
        }
    }

    /// 译文回填：写入剪贴板，激活原应用，优先点「粘贴」菜单，必要时受控 ⌘V。
    @discardableResult
    static func pasteBack(text: String, to targetApp: NSRunningApplication?,
                          onCompleted: (() -> Void)? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let app = targetApp, !app.isTerminated, AXIsProcessTrusted() else {
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(trimmed, forType: .string)
        app.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
            Task { @MainActor in
                let command = await planClipboardCommand(
                    pid: app.processIdentifier, bundleID: app.bundleIdentifier, commandKey: "V", pointer: nil
                )
                switch command.plan {
                case .menuPress, .menuPressThenKey:
                    if let item = command.menuItem, SelectionAXReader.pressMenuItem(item) { break }
                    showManualPasteHint()
                case .keyOnly:
                    postSyntheticCommandKey(keyV)
                case .skip:
                    showManualPasteHint()
                }
                onCompleted?()
            }
        }
        return true
    }

    private static func showManualPasteHint() {
        Toast.show(title: L("译文已复制"), detail: L("这里不能自动贴回，请手动粘贴"))
    }

    private static func copyViaControlledCommand(
        selectAllFirst: Bool,
        waitModifiers: Bool,
        waitSeconds: Double,
        lateWatchSeconds: Double,
        menuItem: AXUIElement? = nil,
        allowKeystroke: Bool = true
    ) async -> (text: String?, watchingLateCopy: Bool) {
        let pasteboard = NSPasteboard.general
        guard let snapshot = snapshotPasteboard(pasteboard) else {
            return (nil, false)
        }
        let beforeCount = pasteboard.changeCount

        if let menuItem, !selectAllFirst {
            _ = SelectionAXReader.pressMenuItem(menuItem)
            let menuWait = allowKeystroke ? min(0.12, waitSeconds) : waitSeconds
            if await waitForChange(of: pasteboard, from: beforeCount, seconds: menuWait) {
                return (finishCopy(pasteboard, snapshot: snapshot), false)
            }
        }
        guard allowKeystroke else {
            Task { @MainActor in
                let lateChanged = await waitForChange(of: pasteboard, from: beforeCount, seconds: lateWatchSeconds)
                if lateChanged { restorePasteboard(pasteboard, from: snapshot) }
                isBusy = false
            }
            return (nil, true)
        }
        if waitModifiers { await waitForPhysicalModifiersRelease() }
        if selectAllFirst {
            postSyntheticCommandKey(keyA)
            try? await Task.sleep(nanoseconds: 55_000_000)
        }
        postSyntheticCommandKey(keyC)
        if await waitForChange(of: pasteboard, from: beforeCount, seconds: waitSeconds) {
            return (finishCopy(pasteboard, snapshot: snapshot), false)
        }
        // 慢应用可能延迟写入：继续观察一段时间，写入后立刻还原用户原剪贴板。
        Task { @MainActor in
            let lateChanged = await waitForChange(of: pasteboard, from: beforeCount, seconds: lateWatchSeconds)
            if lateChanged { restorePasteboard(pasteboard, from: snapshot) }
            isBusy = false
        }
        return (nil, true)
    }

    private static func finishCopy(_ pasteboard: NSPasteboard,
                                   snapshot: [PasteboardItemSnapshot]) -> String? {
        let copied = pasteboard.string(forType: .string)
        restorePasteboard(pasteboard, from: snapshot)
        guard let copied else { return nil }
        let trimmed = copied.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SelectionGesture.isValidSelection(trimmed) else { return nil }
        return trimmed
    }

    private static func waitForChange(of pasteboard: NSPasteboard, from count: Int, seconds: Double) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 15_000_000)
            if pasteboard.changeCount != count { return true }
        }
        return false
    }

    private static func waitForPhysicalModifiersRelease(maxSeconds: Double = 0.25) async {
        let watched: CGEventFlags = [.maskShift, .maskAlternate, .maskControl, .maskCommand]
        let deadline = ProcessInfo.processInfo.systemUptime + maxSeconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            if CGEventSource.flagsState(.hidSystemState).intersection(watched).isEmpty { return }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
    }

    static func postSyntheticCommandKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    private static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [PasteboardItemSnapshot]? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return [] }
        var totalBytes = 0
        var result: [PasteboardItemSnapshot] = []
        for item in items {
            let types = item.types
            let hasPNG = types.contains(.png)
            var entries: [(NSPasteboard.PasteboardType, Data)] = []
            for type in types {
                if type == transientType || type == autoGeneratedType { continue }
                if hasPNG && type == .tiff { continue }
                guard let data = item.data(forType: type) else { continue }
                if totalBytes + data.count > maxSnapshotBytes { return nil }
                totalBytes += data.count
                entries.append((type, data))
            }
            if !entries.isEmpty {
                result.append(PasteboardItemSnapshot(entries: entries))
            }
        }
        return result
    }

    private static func restorePasteboard(_ pasteboard: NSPasteboard, from snapshot: [PasteboardItemSnapshot]) {
        pasteboard.clearContents()
        guard !snapshot.isEmpty else { return }
        let items: [NSPasteboardItem] = snapshot.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry.entries {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }
}
