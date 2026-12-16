// [INPUT]: 依赖 RecordingController、RecordingSessionTarget、RecordingTarget 与 WindowPresentation。
// [OUTPUT]: 提供 RecordingFrameOverlayController：录制时给被录屏幕/窗口画不可见采集的边缘边框。
// [POS]: UI 的录制目标提示层，只做视觉标识；ignoresMouseEvents 且 sharingType = .none。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import Combine

@MainActor
final class RecordingFrameOverlayController {
    static let shared = RecordingFrameOverlayController()

    private weak var controller: RecordingController?
    private var windows: [NSWindow] = []
    private var currentRects: [NSRect] = []
    private var currentColor: NSColor?
    private var cancellables = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?

    func attach(controller: RecordingController) {
        self.controller = controller
        cancellables.removeAll()
        Publishers.CombineLatest4(
            controller.$state,
            controller.$sessionTarget,
            controller.$preferredDisplayID,
            controller.$isPaused
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] state, target, preferred, paused in
            self?.update(state: state, target: target, preferred: preferred, paused: paused)
        }
        .store(in: &cancellables)

        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    private func refresh() {
        guard let controller else { return }
        update(state: controller.state, target: controller.sessionTarget,
               preferred: controller.preferredDisplayID, paused: controller.isPaused)
    }

    private func update(
        state: RecordingController.State,
        target: RecordingSessionTarget?,
        preferred: CGDirectDisplayID?,
        paused: Bool
    ) {
        switch state {
        case .ready, .preparing, .countdown, .recording, .finalizing:
            break
        default:
            hide()
            return
        }

        var rects: [NSRect] = []
        if let controller, controller.automationConfiguration != nil {
            if let rect = RecordingTarget.rect() {
                rects = [rect]
            }
        } else if let target {
            switch target {
            case .display(let id):
                if let screen = NSScreen.screens.first(where: { $0.displayID == id }) {
                    rects = [screen.frame]
                }
            case .allDisplays:
                rects = NSScreen.screens.map(\.frame)
            case .region:
                // 区域录制继续使用既有的选区蓝框
                rects = []
            case .window(let bounds, let displayID):
                if let bounds, bounds.width > 1, bounds.height > 1 {
                    rects = [bounds]
                } else if let displayID, let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) {
                    rects = [screen.frame]
                }
            }
        }

        guard !rects.isEmpty else {
            hide()
            return
        }
        let color = Self.borderColor(state: state, paused: paused)
        if rects == currentRects, currentColor?.isEqual(color) == true, !windows.isEmpty {
            return
        }
        hide()
        currentRects = rects
        currentColor = color
        windows = rects.map { rect in
            let window = RecordingBorderWindow(contentRect: rect, styleMask: [.borderless],
                                               backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = WindowPresentation.Levels.recordingOverlay
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.sharingType = .none
            window.contentView = RecordingBorderView(frame: NSRect(origin: .zero, size: rect.size), color: color)
            window.orderFrontRegardless()
            return window
        }
    }

    private func hide() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        currentRects = []
        currentColor = nil
    }

    private static func borderColor(state: RecordingController.State, paused: Bool) -> NSColor {
        switch state {
        case .recording:
            return (paused ? NSColor.systemOrange : NSColor.systemRed).withAlphaComponent(0.92)
        case .finalizing:
            return NSColor.systemOrange.withAlphaComponent(0.92)
        default:
            return NSColor.systemBlue.withAlphaComponent(0.92)
        }
    }
}

private final class RecordingBorderWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class RecordingBorderView: NSView {
    private let color: NSColor

    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 3, dy: 3)
        guard rect.width > 12, rect.height > 12 else { return }
        let radius: CGFloat = 10
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        // 深色描边垫底，白网页/亮壁纸上也有清晰边界
        NSColor.black.withAlphaComponent(0.5).setStroke()
        let halo = NSBezierPath(roundedRect: rect.insetBy(dx: -1.5, dy: -1.5),
                                xRadius: radius + 1.5, yRadius: radius + 1.5)
        halo.lineWidth = 6.5
        halo.stroke()

        color.setStroke()
        path.lineWidth = 4
        path.stroke()
    }
}
