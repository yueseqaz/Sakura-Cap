import AppKit

/// 当前录制目标在 AppKit 全局坐标里的区域：
/// 全屏模式取所选屏幕整块；区域模式取选区矩形。按键显示、画中画等覆盖层据此定位。
@MainActor
enum RecordingTarget {
    static func rect() -> NSRect? {
        if let target = RecordingController.active?.automationConfiguration?.target {
            switch target {
            case .window(_, _, let frame):
                guard let primary = NSScreen.screens.first else { return nil }
                return NSRect(x: frame.minX, y: primary.frame.maxY - frame.maxY,
                              width: frame.width, height: frame.height)
            case .display(let id):
                return NSScreen.screens.first { $0.displayID == id }?.frame
            case .allDisplays:
                return (NSScreen.screens.first { $0.displayID == CGMainDisplayID() } ?? NSScreen.screens.first)?.frame
            case .region(let id, let rect):
                guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return nil }
                return regionRect(rect, on: screen)
            }
        }
        if let target = RecordingController.active?.sessionTarget {
            switch target {
            case .display(let id):
                return NSScreen.screens.first { $0.displayID == id }?.frame
            case .allDisplays:
                return (NSScreen.screens.first { $0.displayID == CGMainDisplayID() } ?? NSScreen.screens.first)?.frame
            case .region(let region):
                guard let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }) else { return nil }
                return regionRect(region.sckRect, on: screen)
            case .window(let bounds, _):
                if let bounds { return bounds }
            }
        }
        let settings = AppSettings.shared
        if settings.captureMode == .region, let region = settings.lastRegion,
           let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }) {
            return regionRect(region.sckRect, on: screen)
        }
        let screen = NSScreen.screens.first { $0.displayID == settings.selectedDisplayID }
            ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.frame
    }

    private static func regionRect(_ rect: CGRect, on screen: NSScreen) -> NSRect {
        let local = ScreenCoordinate.appKitLocalRect(fromSCKRect: rect, in: screen)
        return local.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
    }
}
