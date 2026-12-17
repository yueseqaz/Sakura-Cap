import AppKit
import Combine
import ScreenCaptureKit

/// 待录制的窗口过滤器：由系统共享选择器（SCContentSharingPicker）选中后暂存，
/// 下一次开始录制时由 StreamPlanner 消费。
@MainActor
final class WindowCaptureStore: ObservableObject {
    static let shared = WindowCaptureStore()
    private var pending: SCContentFilter?
    private var pendingName: String = ""
    private var pendingBounds: NSRect?
    private var pendingDisplayID: CGDirectDisplayID?

    func set(_ filter: SCContentFilter, name: String) {
        pending = filter
        pendingName = name
        let bounds = Self.appKitBounds(for: filter)
        pendingBounds = bounds
        pendingDisplayID = bounds.flatMap { Self.displayID(intersecting: $0) }
        objectWillChange.send()
    }

    func consume() -> (filter: SCContentFilter, name: String)? {
        defer {
            pending = nil
            pendingName = ""
            pendingBounds = nil
            pendingDisplayID = nil
            objectWillChange.send()
        }
        guard let pending else { return nil }
        return (pending, pendingName)
    }

    func clear() {
        let hadPending = pending != nil || pendingBounds != nil || pendingDisplayID != nil
        pending = nil
        pendingName = ""
        pendingBounds = nil
        pendingDisplayID = nil
        if hadPending { objectWillChange.send() }
    }

    var hasPending: Bool { pending != nil }

    /// 选中窗口在 AppKit 全局坐标中的位置与所在屏幕，供 HUD 定位与边框提示使用。
    var pendingTarget: (displayID: CGDirectDisplayID?, bounds: NSRect?) {
        (pendingDisplayID, pendingBounds)
    }

    /// SCContentFilter.contentRect 使用全局左上原点；转成 AppKit 左下原点。
    private static func appKitBounds(for filter: SCContentFilter) -> NSRect? {
        guard #available(macOS 14.0, *) else { return nil }
        let rect = filter.contentRect
        guard rect.width > 1, rect.height > 1, rect.width.isFinite, rect.height.isFinite else { return nil }
        let primaryHeight = ScreenCoordinate.primaryScreenHeight > 0
            ? ScreenCoordinate.primaryScreenHeight
            : (NSScreen.screens.first?.frame.height ?? 0)
        guard primaryHeight > 0 else { return nil }
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func displayID(intersecting bounds: NSRect) -> CGDirectDisplayID? {
        var best: (id: CGDirectDisplayID, area: CGFloat)?
        for screen in NSScreen.screens {
            let hit = screen.frame.intersection(bounds)
            guard !hit.isNull, hit.width > 0, hit.height > 0 else { continue }
            let area = hit.width * hit.height
            if best == nil || area > best!.area {
                best = (screen.displayID, area)
            }
        }
        if let best { return best.id }
        return (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main ?? NSScreen.screens.first)?.displayID
    }
}

/// 系统共享选择器：让用户选一个窗口来录制（macOS 14+）。
@available(macOS 14.0, *)
@MainActor
final class WindowPicker: NSObject, ObservableObject, @preconcurrency SCContentSharingPickerObserver {
    static let shared = WindowPicker()
    var onPicked: (() -> Void)?
    var onCancelled: (() -> Void)?
    /// 系统窗口选择器是否正在展示；供录制模式提示等外围层订阅。
    @Published private(set) var isPresenting = false

    private func finishPicking() {
        let callback = onPicked
        onPicked = nil
        onCancelled = nil
        isPresenting = false
        callback?()
    }

    private func finishCancelling() {
        let callback = onCancelled
        onPicked = nil
        onCancelled = nil
        isPresenting = false
        callback?()
    }

    func present() {
        isPresenting = true
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        picker.configuration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        picker.isActive = false
        picker.remove(self)
        WindowCaptureStore.shared.set(filter, name: L("窗口"))
        finishPicking()
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        picker.isActive = false
        picker.remove(self)
        WindowCaptureStore.shared.clear()
        finishCancelling()
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        SCContentSharingPicker.shared.isActive = false
        onPicked = nil
        onCancelled = nil
        isPresenting = false
        Log.app.error("共享选择器启动失败: \(error.localizedDescription, privacy: .public)")
    }
}
