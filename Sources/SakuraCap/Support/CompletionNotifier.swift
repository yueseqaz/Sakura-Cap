import AppKit
import UserNotifications

/// 录制完成通知 + 「在 Finder 中显示」动作。
final class CompletionNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = CompletionNotifier()

    private static let categoryID = "SAKURACAP_SAVED"
    private let center = UNUserNotificationCenter.current()

    func setup() {
        center.delegate = self
        let reveal = UNNotificationAction(identifier: "REVEAL", title: L("在 Finder 中显示"), options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.categoryID, actions: [reveal], intentIdentifiers: []),
        ])
        // 授权改为首次真正要发通知时再申请：启动时不打扰，也避免每次启动都弹框。
    }

    /// 按需申请通知权限后再投递：未决定时弹一次系统授权，已拒绝则静默跳过。
    private func deliver(_ content: UNMutableNotificationContent) {
        Task {
            let settings = await center.notificationSettings()
            var allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            if settings.authorizationStatus == .notDetermined {
                allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
            guard allowed else { return }
            try? await deliver(content)
        }
    }

    func postSaved(url: URL, duration: TimeInterval) {
        let content = UNMutableNotificationContent()
        content.title = L("录制完成")
        content.body = duration > 0.5
            ? "\(url.lastPathComponent)（\(Self.format(duration))）"
            : url.lastPathComponent
        content.categoryIdentifier = Self.categoryID
        content.userInfo = ["path": url.path]
        content.sound = .default
        deliver(content)
    }

    func postSavedImage(url: URL) {
        let content = UNMutableNotificationContent()
        content.title = L("截图完成")
        content.body = url.lastPathComponent
        content.categoryIdentifier = Self.categoryID
        content.userInfo = ["path": url.path]
        content.sound = .default
        deliver(content)
    }

    func postCopiedText(count: Int) {
        let content = UNMutableNotificationContent()
        content.title = L("文字已复制")
        content.body = String(format: L("识别到 %d 个字符，已复制到剪贴板。"), count)
        content.sound = .default
        deliver(content)
    }

    static func format(_ interval: TimeInterval) -> String {
        let seconds = Int(interval)
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["path"] as? String {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
