// [INPUT]: 依赖 CoreGraphics 窗口列表、ApplicationServices 控件查询与 ScreenCoordinate 坐标换算。
// [OUTPUT]: 提供窗口/无障碍控件边界吸附候选、层级筛选与上次截屏选区存取。
// [POS]: 区域截图的窗口识别层，供原地截图与独立选区覆盖层共用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import ApplicationServices
import CoreGraphics

enum OwnProcess {
    static let pid = ProcessInfo.processInfo.processIdentifier
}

struct WindowSnapCandidate: Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let title: String
    /// CG 全局坐标（左上原点，单位 pt）
    let cgBounds: CGRect
    /// 窗口候选与同一窗口内的 AX 控件候选需要不同的稳定标识，供悬停保层使用。
    let identity: String

    var displayName: String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return ownerName }
        if ownerName.isEmpty { return name }
        return "\(ownerName) · \(name)"
    }
}

/// 临界阻尼二阶弹簧：让吸附框平滑追随目标，中途换目标时保持速度连续。
struct SnapSpring {
    private(set) var rect: CGRect = .zero
    private var vx: CGFloat = 0
    private var vy: CGFloat = 0
    private var vw: CGFloat = 0
    private var vh: CGFloat = 0

    mutating func reset(to rect: CGRect) {
        self.rect = rect
        vx = 0; vy = 0; vw = 0; vh = 0
    }

    /// 向目标推进一步；返回是否仍在运动。
    mutating func step(toward target: CGRect, dt: CGFloat, omega: CGFloat = 52) -> Bool {
        let t = min(max(dt, 0.001), 0.05)
        var x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height
        var ax = vx, ay = vy, aw = vw, ah = vh
        Self.advance(&x, &ax, to: target.origin.x, omega: omega, dt: t)
        Self.advance(&y, &ay, to: target.origin.y, omega: omega, dt: t)
        Self.advance(&w, &aw, to: target.size.width, omega: omega, dt: t)
        Self.advance(&h, &ah, to: target.size.height, omega: omega, dt: t)
        rect = CGRect(x: x, y: y, width: max(0, w), height: max(0, h))
        vx = ax; vy = ay; vw = aw; vh = ah
        let moving = abs(x - target.origin.x) > 0.12 || abs(y - target.origin.y) > 0.12 ||
            abs(w - target.size.width) > 0.12 || abs(h - target.size.height) > 0.12 ||
            abs(ax) > 0.5 || abs(ay) > 0.5 || abs(aw) > 0.5 || abs(ah) > 0.5
        return moving
    }

    private static func advance(_ position: inout CGFloat, _ velocity: inout CGFloat,
                                to target: CGFloat, omega: CGFloat, dt: CGFloat) {
        let x0 = position - target
        let v0 = velocity
        let e = exp(-omega * dt)
        let combined = v0 + omega * x0
        position = target + (x0 + combined * dt) * e
        velocity = (v0 - omega * combined * dt) * e
    }
}

/// 滚轮切层防抖：触控板累计足够行程且带冷却，惯性滚动不切层；鼠标滚轮按事件节流。
struct SnapScrollGate {
    private var accumulator: CGFloat = 0
    private var lastEventTime: TimeInterval = 0
    private var lastStepTime: TimeInterval = 0

    mutating func reset() {
        accumulator = 0
    }

    mutating func step(for event: NSEvent) -> Int? {
        let dy = event.scrollingDeltaY
        guard abs(dy) > 0.0001 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastEventTime > 0.35 {
            accumulator = 0
        }
        lastEventTime = now
        // 触控板惯性阶段不再继续切层，避免一次轻扫连跳好几个层级。
        if !event.momentumPhase.isEmpty { return nil }
        if event.hasPreciseScrollingDeltas {
            if event.phase.contains(.began) { accumulator = 0 }
            if accumulator * dy < 0 { accumulator = 0 }
            accumulator += dy
            guard abs(accumulator) >= 28,
                  now - lastStepTime >= 0.14 else { return nil }
            let direction = accumulator > 0 ? 1 : -1
            accumulator = 0
            lastStepTime = now
            return direction
        } else {
            guard now - lastStepTime >= 0.16 else { return nil }
            lastStepTime = now
            return dy > 0 ? 1 : -1
        }
    }
}

@MainActor
enum WindowSnap {
    private static let ignoredShellBundles: Set<String> = [
        "com.apple.dock", "com.apple.WindowManager", "com.apple.wallpaper.agent"
    ]
    /// 对齐 MSnip：纯文本/链接/滚动条等不是可吸附的交互控件，避免滚轮切进琐碎文本节点。
    private static let ignoredAXRoles: Set<String> = [
        "AXStaticText", "AXInlineText", "AXLink", "AXHeading", "AXParagraph",
        "AXScrollBar", "AXValueIndicator", "AXSplitter", "AXMenuItemMarkChar",
        "AXMenuBar", "AXListMarker", "AXTextMarkerRange", "AXRuler", "AXRulerMarker",
        "AXGrowArea", "AXBusyIndicator", "AXProgressIndicator", "AXWindow", "AXApplication"
    ]
    private static var bundleCache: [pid_t: String] = [:]

    /// 正常层级、可见、非本进程的窗口，按前到后顺序返回；只保留与目标屏相交的窗口。
    static func candidates(on screen: NSScreen) -> [WindowSnapCandidate] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        let screenCG = ScreenCoordinate.cgFrame(of: screen)
        var result: [WindowSnapCandidate] = []
        for info in list {
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != OwnProcess.pid,
                  let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0.01,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any] else { continue }
            func number(_ key: String) -> CGFloat {
                CGFloat((boundsDict[key] as? NSNumber)?.doubleValue ?? 0)
            }
            let bounds = CGRect(x: number("X"), y: number("Y"), width: number("Width"), height: number("Height"))
            guard bounds.width >= 20, bounds.height >= 20 else { continue }
            let clipped = bounds.intersection(screenCG)
            guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { continue }
            let bundleID = bundleCache[pid] ?? {
                let value = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
                bundleCache[pid] = value
                return value
            }()
            if ignoredShellBundles.contains(bundleID), bounds.width > 400, bounds.height > 400 { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""
            let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            result.append(WindowSnapCandidate(windowID: id, ownerPID: pid, ownerName: owner, title: title,
                                              cgBounds: bounds, identity: "win-\(id)"))
        }
        return result
    }

    static let axCandidatesDidChangeNotification = Notification.Name("SakuraCap.WindowSnap.axCandidatesDidChange")

    private struct AXSnapCache {
        let windowID: CGWindowID
        let timestamp: TimeInterval
        let candidates: [WindowSnapCandidate]
    }

    private struct PendingAXRefresh {
        let point: CGPoint
        let screen: NSScreen
        let top: WindowSnapCandidate
    }

    private static var axCache: AXSnapCache?
    private static var pendingAXRefresh: PendingAXRefresh?
    private static var axRefreshScheduled = false

    /// 在鼠标点所在的最前窗口内，用 Accessibility 补充控件/分组的嵌套层级（对齐 MSnip）。
    /// 未授予辅助功能权限或应用不暴露 AX 树时静默回退为仅窗口吸附。
    static func candidates(on screen: NSScreen, atLocalTopLeft point: CGPoint) -> [WindowSnapCandidate] {
        let windows = candidates(on: screen)
        guard let topIndex = windows.firstIndex(where: { localTopLeftRect(for: $0, screen: screen).contains(point) }) else {
            return windows
        }
        let top = windows[topIndex]
        let controls = axControlCandidates(atLocalTopLeft: point, on: screen, within: top)
            .sorted { ($0.cgBounds.width * $0.cgBounds.height) > ($1.cgBounds.width * $1.cgBounds.height) }
        // 对齐预期：默认优先吸附整块窗口，滚轮再逐层进入窗口内的控件/分组；
        // 不再一上来就跳到最小的 AX 控件导致区域来回闪。
        var result: [WindowSnapCandidate] = [top]
        for candidate in controls where !result.contains(where: { $0.identity == candidate.identity }) {
            result.append(candidate)
        }
        for candidate in windows[(topIndex + 1)...] {
            if !result.contains(where: { $0.identity == candidate.identity }) {
                result.append(candidate)
            }
        }
        return result
    }

    private static func scheduleAXRefresh(after delay: TimeInterval, point: CGPoint,
                                          on screen: NSScreen, within top: WindowSnapCandidate) {
        pendingAXRefresh = PendingAXRefresh(point: point, screen: screen, top: top)
        guard !axRefreshScheduled else { return }
        axRefreshScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0.001, delay) * 1_000_000_000))
            axRefreshScheduled = false
            guard let request = pendingAXRefresh else { return }
            pendingAXRefresh = nil
            _ = axControlCandidates(atLocalTopLeft: request.point, on: request.screen,
                                    within: request.top, force: true)
        }
    }

    private static func axControlCandidates(atLocalTopLeft point: CGPoint, on screen: NSScreen,
                                            within top: WindowSnapCandidate,
                                            force: Bool = false) -> [WindowSnapCandidate] {
        guard AXIsProcessTrusted() else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        if !force, let cache = axCache, cache.windowID == top.windowID {
            if let deepest = cache.candidates.first,
               localTopLeftRect(for: deepest, screen: screen).contains(point) {
                return cache.candidates
            }
            // 空结果（应用未暴露 AX 控件）降低重试频率；有控件时按帧率节流并在稍后异步刷新，
            // 避免鼠标快速滑过后停在控件边界时仍显示旧的窗口层。
            let ttl: TimeInterval = cache.candidates.isEmpty ? 0.25 : 0.05
            if now - cache.timestamp < ttl {
                scheduleAXRefresh(after: ttl - (now - cache.timestamp), point: point, on: screen, within: top)
                return cache.candidates.filter { localTopLeftRect(for: $0, screen: screen).contains(point) }
            }
        }
        let screenCG = ScreenCoordinate.cgFrame(of: screen)
        let global = CGPoint(x: screenCG.minX + point.x, y: screenCG.minY + point.y)
        let app = AXUIElementCreateApplication(top.ownerPID)
        AXUIElementSetMessagingTimeout(app, 0.04)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(global.x), Float(global.y), &hitRef) == .success,
              let hit = hitRef else {
            axCache = AXSnapCache(windowID: top.windowID, timestamp: now, candidates: [])
            return []
        }
        var result: [WindowSnapCandidate] = []
        var current: AXUIElement? = hit
        // 深层父链覆盖 Chrome / Electron / 飞书等嵌套 DOM（对齐 MSnip 的 32 层上限）。
        for _ in 0..<32 {
            guard let node = current else { break }
            AXUIElementSetMessagingTimeout(node, 0.04)
            let role = axString(kAXRoleAttribute, node) ?? ""
            if role == kAXWindowRole || role == "AXApplication" { break }
            if ignoredAXRoles.contains(role) {
                current = axElement(kAXParentAttribute, node)
                continue
            }
            if let rect = axRect(node) {
                let clipped = rect.intersection(top.cgBounds)
                let isSameAsWindow = abs(clipped.minX - top.cgBounds.minX) <= 1 &&
                    abs(clipped.minY - top.cgBounds.minY) <= 1 &&
                    abs(clipped.width - top.cgBounds.width) <= 1 &&
                    abs(clipped.height - top.cgBounds.height) <= 1
                if clipped.width >= 6, clipped.height >= 6, clipped.contains(global), !isSameAsWindow,
                   !result.contains(where: { abs($0.cgBounds.minX - clipped.minX) < 1 &&
                                              abs($0.cgBounds.minY - clipped.minY) < 1 &&
                                              abs($0.cgBounds.width - clipped.width) < 1 &&
                                              abs($0.cgBounds.height - clipped.height) < 1 }) {
                    let rawTitle = axString(kAXTitleAttribute, node) ?? axString(kAXDescriptionAttribute, node) ?? ""
                    let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let identity = "ax-\(top.ownerPID)-\(Int(clipped.minX.rounded()))-\(Int(clipped.minY.rounded()))-\(Int(clipped.width.rounded()))-\(Int(clipped.height.rounded()))"
                    result.append(WindowSnapCandidate(windowID: top.windowID, ownerPID: top.ownerPID,
                                                      ownerName: top.ownerName,
                                                      title: title.isEmpty ? top.title : title,
                                                      cgBounds: clipped, identity: identity))
                }
            }
            current = axElement(kAXParentAttribute, node)
        }
        let previous = axCache?.windowID == top.windowID ? (axCache?.candidates ?? []) : []
        axCache = AXSnapCache(windowID: top.windowID, timestamp: now, candidates: result)
        if force, previous != result {
            NotificationCenter.default.post(name: axCandidatesDidChangeNotification, object: nil)
        }
        return result
    }

    private static func axString(_ attribute: String, _ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func axElement(_ attribute: String, _ element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func axRect(_ element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// 候选窗口在目标屏的本地左上原点矩形（pt），已裁到该屏范围。
    static func localTopLeftRect(for candidate: WindowSnapCandidate, screen: NSScreen) -> CGRect {
        let screenCG = ScreenCoordinate.cgFrame(of: screen)
        let clipped = candidate.cgBounds.intersection(screenCG)
        return CGRect(x: clipped.minX - screenCG.minX,
                      y: clipped.minY - screenCG.minY,
                      width: clipped.width,
                      height: clipped.height)
    }

    /// 候选窗口在目标屏的本地 AppKit（左下原点）矩形。
    static func localAppKitRect(for candidate: WindowSnapCandidate, screen: NSScreen) -> CGRect {
        let top = localTopLeftRect(for: candidate, screen: screen)
        return CGRect(x: top.minX,
                      y: screen.frame.height - top.maxY,
                      width: top.width,
                      height: top.height)
    }

    /// 本地左上原点矩形 → AppKit 本地（左下原点）矩形
    static func localAppKitRect(fromLocalTopLeft rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// AppKit 本地矩形 → 本地左上原点矩形
    static func localTopLeftRect(fromAppKit rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(x: rect.minX, y: screen.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 本地左上原点点 → AppKit 本地（左下原点）点
    static func localAppKitPoint(fromTopLeft point: CGPoint, screen: NSScreen) -> CGPoint {
        CGPoint(x: point.x, y: screen.frame.height - point.y)
    }

    /// 本地 AppKit 点 → 本地左上原点点
    static func localTopLeftPoint(fromAppKit point: CGPoint, screen: NSScreen) -> CGPoint {
        CGPoint(x: point.x, y: screen.frame.height - point.y)
    }

    /// 找到包含该本地左上原点点的最前层窗口/控件候选。
    static func candidate(atLocalTopLeft point: CGPoint, on screen: NSScreen) -> WindowSnapCandidate? {
        candidates(on: screen, atLocalTopLeft: point).first {
            localTopLeftRect(for: $0, screen: screen).contains(point)
        }
    }

    // MARK: - 上次截图选区（按显示器分别记忆，左上原点本地坐标）

    private static func lastRegionKey(_ displayID: CGDirectDisplayID) -> String {
        "screenshot.lastRegion.\(displayID)"
    }

    static func lastRegion(for displayID: CGDirectDisplayID, viewSize: CGSize) -> CGRect? {
        guard let values = UserDefaults.standard.array(forKey: lastRegionKey(displayID)) as? [Double],
              values.count == 4 else { return nil }
        let rect = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        guard rect.width >= 2, rect.height >= 2, rect.width.isFinite, rect.height.isFinite else { return nil }
        let clipped = rect.intersection(CGRect(origin: .zero, size: viewSize))
        guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { return nil }
        return clipped
    }

    static func saveLastRegion(_ rect: CGRect, for displayID: CGDirectDisplayID) {
        guard rect.width >= 2, rect.height >= 2 else { return }
        UserDefaults.standard.set([Double(rect.minX), Double(rect.minY),
                                   Double(rect.width), Double(rect.height)],
                                  forKey: lastRegionKey(displayID))
    }
}
