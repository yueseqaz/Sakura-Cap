import AppKit
import Combine

/// Shows the measured incoming video frame rate in a subtle pill without cluttering the recording UI.
@MainActor
final class FPSOverlay {
    private let controller: RecordingController
    private var window: NSWindow?
    private let label = NSTextField(labelWithString: "-- fps")
    private var subscriptions = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?

    init(controller: RecordingController) {
        self.controller = controller
        Publishers.CombineLatest4(controller.$state,
                                  controller.$measuredFPS,
                                  controller.$isPaused,
                                  AppSettings.shared.$showFPSOverlay)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &subscriptions)
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    private func sync() {
        guard controller.automationConfiguration?.showFPSOverlay ?? AppSettings.shared.showFPSOverlay,
              controller.state == .recording,
              let target = RecordingTarget.rect() else {
            if let window, window.isVisible {
                Motion.fadeOutWindow(window, duration: Motion.fast)
            }
            return
        }
        let isNew = window == nil
        let window = window ?? makeWindow()
        self.window = window
        let wasVisible = window.isVisible

        if controller.isPaused {
            label.stringValue = L("暂停")
            label.textColor = NSColor.systemOrange.withAlphaComponent(0.9)
        } else {
            label.stringValue = controller.measuredFPS > 0 ? "\(controller.measuredFPS) fps" : "-- fps"
            label.textColor = NSColor.systemGreen.withAlphaComponent(0.92)
        }
        label.sizeToFit()

        let pillWidth = max(68, label.frame.width + 20)
        let pillHeight: CGFloat = 28
        label.frame = NSRect(x: 10, y: (pillHeight - label.frame.height) / 2, width: pillWidth - 20, height: label.frame.height)
        window.setContentSize(NSSize(width: pillWidth, height: pillHeight))

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(target) }) ?? NSScreen.main ?? NSScreen.screens.first
        let maxY = min(target.maxY, screen?.visibleFrame.maxY ?? target.maxY)
        let origin = NSPoint(x: target.maxX - pillWidth - 16, y: maxY - pillHeight - 16)
        if !wasVisible || isNew {
            Motion.fadeInWindow(window, finalOrigin: origin, duration: Motion.fast)
        } else {
            window.setFrameOrigin(origin)
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 76, height: 28),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = WindowPresentation.Levels.recordingHUD
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.ignoresMouseEvents = true
        // This is intentionally a capture-visible overlay when enabled.
        window.sharingType = .readOnly

        let container = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 76, height: 28))
        container.material = .hudWindow
        container.blendingMode = .withinWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 14
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]

        label.alignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        label.textColor = NSColor.systemGreen.withAlphaComponent(0.92)
        container.addSubview(label)
        window.contentView = container
        return window
    }
}
