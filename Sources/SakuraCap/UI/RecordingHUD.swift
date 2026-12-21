// [INPUT]: 依赖RecordingController、设备目录与 LucideIcon。
// [OUTPUT]: 提供录制悬浮条、设备菜单与拖动控件。
// [POS]: UI 的录制就地控制层，承载准备、录制与保存状态。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI
import Combine

/// 录制中的悬浮控制条：计时 / 暂停继续 / 停止 / 保存中。
/// 窗口 sharingType = .none，因此永远不会出现在录像画面里；每次显示时按目标屏幕定位并记忆用户拖动位置。
@MainActor
final class RecordingHUDController {
    private let controller: RecordingController
    private var window: NSWindow?
    private var hosting: NSHostingView<RecordingHUDView>?
    private var cancellables = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private var userMoved = false
    /// 程序化动画（淡入位移、宽度变化）也会发 didMove；在这之前一律不当作“用户拖动”，
    /// 否则 HUD 会锚在动画中途的 midX 上，每次状态切换都向左/向右累积漂移。
    private var moveSuppressedUntil: Date = .distantPast

    init(controller: RecordingController) {
        self.controller = controller
        controller.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)
        controller.$sessionTarget
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.targetChanged() }
            .store(in: &cancellables)
        controller.$sessionFormat
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.targetChanged() }
            .store(in: &cancellables)
        controller.$preferredDisplayID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.targetChanged() }
            .store(in: &cancellables)
        RecordingFrameOverlayController.shared.attach(controller: controller)
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, window.isVisible else { return }
                self.userMoved = false
                self.positionBottomCenter(window, animate: false)
            }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let moveObserver { NotificationCenter.default.removeObserver(moveObserver) }
    }

    /// 待开始 / 准备 / 倒计时 / 录制 / 保存收尾期间都保持在场
    func sync() {
        switch controller.state {
        case .ready, .preparing, .countdown, .recording, .finalizing:
            show()
        default:
            hide()
        }
    }

    private func show() {
        let isNew = window == nil
        let window = window ?? makeWindow()
        self.window = window
        let wasVisible = window.isVisible && window.alphaValue > 0.05

        // 先在显示前按当前 SwiftUI 状态测算真实尺寸，避免首帧 226pt 跳变
        hosting?.layoutSubtreeIfNeeded()
        if let size = hosting?.fittingSize, size.width > 1, size.height > 1 {
            let targetFrame = anchoredFrame(for: size, in: window)
            if !wasVisible || isNew {
                setFrameProgrammatically(window, frame: targetFrame, animate: false)
                Motion.fadeInWindow(window,
                                    finalOrigin: targetFrame.origin,
                                    slideY: Motion.reduceMotion ? 0 : -8,
                                    duration: Motion.fast)
            } else {
                setFrameProgrammatically(window, frame: targetFrame, animate: true)
            }
        } else if !wasVisible {
            positionBottomCenter(window, animate: false)
            Motion.fadeInWindow(window,
                                finalOrigin: window.frame.origin,
                                slideY: Motion.reduceMotion ? 0 : -8,
                                duration: Motion.fast)
        }

        // 等下一轮 runloop 再复测一次，吸收动态文本切换（如 ready ↔ recording）
        DispatchQueue.main.async { [weak self] in self?.resizeToFit(animate: wasVisible) }
    }

    private func resizeToFit(animate: Bool = true) {
        guard let window, let hosting, controller.state != .idle else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 1, size.height > 1 else { return }
        let targetFrame = anchoredFrame(for: size, in: window)
        guard abs(window.frame.width - targetFrame.width) > 0.5
            || abs(window.frame.height - targetFrame.height) > 0.5
            || abs(window.frame.minX - targetFrame.minX) > 0.5
            || abs(window.frame.minY - targetFrame.minY) > 0.5 else { return }
        setFrameProgrammatically(window, frame: targetFrame, animate: animate)
    }

    private func targetChanged() {
        guard let window, window.isVisible, controller.state != .idle else { return }
        resizeToFit(animate: true)
    }

    private func hide() {
        userMoved = false
        guard let window, window.isVisible else { return }
        suppressMoveDetection()
        Motion.fadeOutWindow(window, slideY: Motion.reduceMotion ? 0 : -6, duration: Motion.fast)
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingView(rootView: RecordingHUDView(controller: controller))
        self.hosting = hosting
        hosting.layoutSubtreeIfNeeded()
        let initialSize = hosting.fittingSize.width > 1 ? hosting.fittingSize : NSSize(width: 280, height: 44)
        let window = HUDPanel(contentRect: NSRect(origin: .zero, size: initialSize),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = WindowPresentation.Levels.recordingHUD
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .none // 控制条绝不进入录制
        window.isMovableByWindowBackground = true
        window.contentView = hosting
        window.setContentSize(initialSize)

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Date() >= self.moveSuppressedUntil else { return }
                // 只有按住鼠标的移动才是用户拖动；动画帧没有按键，直接忽略。
                guard NSEvent.pressedMouseButtons != 0 else { return }
                self.userMoved = true
            }
        }
        return window
    }

    private func targetScreen(for window: NSWindow? = nil) -> NSScreen? {
        if userMoved, let window {
            let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return screen
            }
        }
        let settings = AppSettings.shared
        if controller.automationConfiguration != nil, let target = RecordingTarget.rect() {
            return NSScreen.screens.first { $0.frame.intersects(target) }
        }
        if let displayID = controller.hudDisplayID,
           let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) {
            return screen
        }
        let fallbackID = settings.captureMode == .region
            ? settings.lastRegion?.displayID : settings.selectedDisplayID
        if let fallbackID, let screen = NSScreen.screens.first(where: { $0.displayID == fallbackID }) {
            return screen
        }
        return NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func anchoredFrame(for size: NSSize, in window: NSWindow) -> NSRect {
        let visible = (targetScreen(for: window) ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let desiredMidX = userMoved ? window.frame.midX : visible.midX
        let desiredMinY = userMoved ? window.frame.minY : visible.minY + 24
        let clampedX = min(max(visible.minX + 8, desiredMidX - size.width / 2), visible.maxX - size.width - 8)
        let clampedY = min(max(visible.minY + 8, desiredMinY), visible.maxY - size.height - 8)
        return NSRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
    }

    private func positionBottomCenter(_ window: NSWindow, animate: Bool) {
        let frame = anchoredFrame(for: window.frame.size, in: window)
        setFrameProgrammatically(window, frame: frame, animate: animate)
    }

    private func setFrameProgrammatically(_ window: NSWindow, frame: NSRect, animate: Bool) {
        suppressMoveDetection()
        Motion.setFrame(window, to: frame, display: true, animate: animate, duration: Motion.fast)
    }

    /// 覆盖一次动画的时长，避免动画期间的 didMove 被当成用户拖动。
    private func suppressMoveDetection() {
        moveSuppressedUntil = Date().addingTimeInterval(Motion.fast + 0.12)
    }
}

private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum RecordingModeChoice {
    case fullScreen, region, window
}

private struct RecordingHUDView: View {
    @ObservedObject var controller: RecordingController
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var windowStore = WindowCaptureStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 紧凑间距：英文 ready 态控件较多，也要能放进 1024pt 宽屏幕并保持真正居中。
        HStack(spacing: 6) {
            WindowDragHandle()
                .frame(width: 14, height: 22)
                .help(L("拖动移动"))
            switch controller.state {
            case .ready:
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text(L("准备就绪")).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDChrome.primaryText)
                if controller.sessionFormat == .gif {
                    Text(L("选区录制 GIF")).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HUDChrome.secondaryText)
                } else {
                    if settings.allDisplaysParallel {
                        Text(L("所有显示器")).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(HUDChrome.secondaryText)
                    }
                    Spacer(minLength: 4)
                    recordingModeSelector
                    Rectangle().fill(HUDChrome.divider).frame(width: 1, height: 16)
                    inputToggles
                    fpsPicker
                    resolutionPicker
                }
                Spacer(minLength: 4)
                HUDPillButton(title: L("取消"), icon: .x, style: .secondary) { controller.cancelArmed() }
                HUDPillButton(title: L("开始录制"), icon: .play, style: .accentBlue, isDisabled: !controller.targetChosen) { controller.start() }
            case .preparing, .countdown:
                Circle().fill(Color.orange).frame(width: 7, height: 7)
                ProgressView().controlSize(.small)
                Text(controller.state == .countdown ? L("即将开始…") : L("准备中…"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDChrome.primaryText)
                Spacer(minLength: 4)
                HUDPillButton(title: L("取消"), icon: .x, style: .secondary) { controller.stop() }
            case .finalizing:
                Circle().fill(Color.orange).frame(width: 7, height: 7)
                ProgressView().controlSize(.small)
                Text(L("正在保存…")).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HUDChrome.primaryText)
            case .recording:
                recordingContent
            case .idle:
                EmptyView()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .fixedSize()
        .background(
            GlassSurfaceBackground(role: .floatingPanel, capsule: true, preferDarkChrome: true)
        )
        .clipShape(Capsule(style: .continuous))
        .environment(\.colorScheme, .dark)
        .animation(Motion.snappy(reduceMotion), value: controller.state)
    }

    private var selectedRecordingMode: RecordingModeChoice? {
        guard controller.targetChosen else { return nil }
        if windowStore.hasPending { return .window }
        return AppSettings.shared.captureMode == .region ? .region : .fullScreen
    }

    private var recordingModeSelector: some View {
        HStack(spacing: 4) {
            modeButton(.fullScreen, title: L("全屏"), icon: .maximize)
            modeButton(.region, title: L("区域"), icon: .scan)
            modeButton(.window, title: L("窗口"), icon: .square)
        }
    }

    private func modeButton(_ mode: RecordingModeChoice, title: String, icon: LucideIcon) -> some View {
        HUDPillButton(
            title: title,
            icon: icon,
            style: selectedRecordingMode == mode ? .accentBlue : .secondary
        ) {
            StatusItemController.sharedController?.chooseRecordingMode(mode)
        }
    }

    private var fpsPicker: some View {
        HStack(spacing: 4) {
            LucideImage(.circleDot, size: 11)
                .foregroundStyle(HUDChrome.secondaryText)
            Picker("", selection: $settings.fps) {
                ForEach(FPSOption.allCases) { fps in
                    Text(fps.label).tag(fps)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .help(L("帧率"))
    }

    private var resolutionPicker: some View {
        HStack(spacing: 4) {
            LucideImage(.panelTopClose, size: 11)
                .foregroundStyle(HUDChrome.secondaryText)
            Picker("", selection: $settings.outputResolution) {
                ForEach(OutputResolution.allCases) { resolution in
                    Text(resolution.label).tag(resolution)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .help(L("输出分辨率"))
    }

    /// 每次录屏需求不同：在 HUD 上直接开关麦克风 / 系统声音 / 摄像头
    private var inputToggles: some View {
        HStack(spacing: 4) {
            InputMenuButton(
                icon: .mic,
                isOn: settings.recordMicrophone,
                toggleTitle: settings.recordMicrophone ? L("关闭麦克风") : L("开启麦克风"),
                onToggle: micToggle,
                selectedDeviceID: settings.microphoneDeviceID,
                devices: CaptureDevices.microphones().map { ($0.uniqueID, $0.localizedName) },
                onSelect: selectMicrophone
            )
            .frame(width: 28, height: 28)
            .help(L("麦克风"))
            inputToggle(.volume2, on: settings.recordSystemAudio, help: L("系统声音")) {
                withAnimation(Motion.quick(reduceMotion)) {
                    settings.recordSystemAudio.toggle()
                }
            }
            InputMenuButton(
                icon: .video,
                isOn: settings.cameraPiPEnabled,
                toggleTitle: settings.cameraPiPEnabled ? L("关闭摄像头") : L("开启摄像头"),
                onToggle: cameraToggle,
                selectedDeviceID: settings.cameraPiPDeviceID,
                devices: CameraPiP.shared.devices.map { ($0.uniqueID, $0.localizedName) },
                onSelect: selectCamera
            )
            .frame(width: 28, height: 28)
            .help(L("摄像头画中画"))
            inputToggle(.mousePointerClick, on: settings.clickIndicatorEnabled, help: L("鼠标点击标记")) {
                withAnimation(Motion.quick(reduceMotion)) {
                    settings.clickIndicatorEnabled.toggle()
                }
            }
            inputToggle(.keyboard, on: settings.keyDisplayEnabled, help: L("键盘按键显示")) {
                withAnimation(Motion.quick(reduceMotion)) {
                    settings.keyDisplayEnabled.toggle()
                }
            }
        }
    }

    private func micToggle() {
        let next = !settings.recordMicrophone
        if next && PermissionCenter.microphoneDenied {
            settings.recordMicrophone = false
            Toast.show(title: L("麦克风权限被拒绝"),
                       detail: L("录制可以继续，但不会包含麦克风声音。"),
                       actionTitle: L("打开设置")) {
                PermissionCenter.openMicrophoneSettings()
            }
            return
        }
        withAnimation(Motion.quick(reduceMotion)) {
            settings.recordMicrophone = next
        }
        if settings.recordMicrophone { requestMicrophone() }
    }

    private func selectMicrophone(_ id: String) {
        if PermissionCenter.microphoneDenied {
            settings.recordMicrophone = false
            Toast.show(title: L("麦克风权限被拒绝"),
                       detail: L("录制可以继续，但不会包含麦克风声音。"),
                       actionTitle: L("打开设置")) {
                PermissionCenter.openMicrophoneSettings()
            }
            return
        }
        settings.microphoneDeviceID = id
        if !settings.recordMicrophone {
            settings.recordMicrophone = true
            requestMicrophone()
        }
    }

    private func cameraToggle() {
        let next = !settings.cameraPiPEnabled
        let cameraAccess = PermissionCenter.cameraAccess
        if next && (cameraAccess == .denied || cameraAccess == .restricted) {
            settings.cameraPiPEnabled = false
            CameraPiP.shared.setEnabled(false)
            Toast.show(title: L("需要摄像头权限"),
                       detail: L("请在系统设置中允许摄像头访问"),
                       actionTitle: L("打开设置")) {
                PermissionCenter.openCameraSettings()
            }
            return
        }
        withAnimation(Motion.quick(reduceMotion)) {
            settings.cameraPiPEnabled = next
        }
        CameraPiP.shared.setEnabled(settings.cameraPiPEnabled)
    }

    private func selectCamera(_ id: String) {
        let cameraAccess = PermissionCenter.cameraAccess
        if cameraAccess == .denied || cameraAccess == .restricted {
            settings.cameraPiPEnabled = false
            CameraPiP.shared.setEnabled(false)
            Toast.show(title: L("需要摄像头权限"),
                       detail: L("请在系统设置中允许摄像头访问"),
                       actionTitle: L("打开设置")) {
                PermissionCenter.openCameraSettings()
            }
            return
        }
        settings.cameraPiPDeviceID = id
        if !settings.cameraPiPEnabled {
            settings.cameraPiPEnabled = true
            CameraPiP.shared.setEnabled(true)
        }
        CameraPiP.shared.refreshConfiguration()
    }

    private func inputToggle(_ icon: LucideIcon, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LucideImage(icon, size: 15)
                .foregroundStyle(on ? Color.white : Color.white.opacity(0.75))
                .frame(width: 28, height: 28)
                .background(Circle().fill(on ? HUDChrome.accentBlue : Color.white.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(HUDIconButtonStyle(circular: true))
        .help(help)
        .accessibilityLabel(help)
    }

    private func requestMicrophone() {
        guard PermissionCenter.microphoneUndetermined else { return }
        PermissionCenter.requestMicrophone { granted in
            Task { @MainActor in
                if !granted { settings.recordMicrophone = false }
            }
        }
    }

    @ViewBuilder
    private var recordingContent: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(controller.isPaused ? Color.orange : Color.red)
                .frame(width: 7, height: 7)
                .hudPulse(active: !controller.isPaused)
                .opacity(controller.isPaused ? 0.65 : 1)
            Text(StatusItemController.mmss(controller.elapsed))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HUDChrome.primaryText)
                .monospacedDigit()
                .contentTransition(.numericText())
                .frame(minWidth: 46, alignment: .leading)
            if controller.sessionFormat == .gif {
                Text("GIF").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(HUDChrome.primaryText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.16)))
            } else if settings.allDisplaysParallel {
                Text(L("所有显示器")).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HUDChrome.secondaryText)
            }
        }

        Rectangle()
            .fill(HUDChrome.divider)
            .frame(width: 1, height: 16)

        HUDPillButton(title: controller.isPaused ? L("继续") : L("暂停"),
                      icon: controller.isPaused ? .play : .pause,
                      style: .secondary) { controller.togglePause() }
        HUDPillButton(title: L("停止"), icon: .square, style: .destructiveRed) { controller.stop() }
    }
}

/// HUD 的拖动把手：SwiftUI 内容会吃掉背景拖动事件，用原生视图调用 performDrag 才拖得动。
struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandleView { DragHandleView() }
    func updateNSView(_ nsView: DragHandleView, context: Context) {}
}

final class DragHandleView: NSView {
    private var dragging = false

    override func mouseDown(with event: NSEvent) {
        dragging = true
        NSCursor.closedHand.set()
        window?.performDrag(with: event)
        dragging = false
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: dragging ? .closedHand : .openHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = NSRect(x: bounds.midX - 7, y: bounds.midY - 7, width: 14, height: 14)
        LucideIcon.gripVertical.tintedImage(NSColor.white.withAlphaComponent(0.5), size: 14).draw(in: rect)
    }
}

/// HUD 里的输入设备按钮：带悬停底纹、开关圆底高亮 + 菜单选中标记
struct InputMenuButton: NSViewRepresentable {
    let icon: LucideIcon
    let isOn: Bool
    let toggleTitle: String
    let onToggle: () -> Void
    let selectedDeviceID: String
    let devices: [(id: String, name: String)]
    let onSelect: (String) -> Void

    func makeNSView(context: Context) -> HoverIconButton {
        let button = HoverIconButton(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        button.appearance = NSAppearance(named: .darkAqua)
        button.cornerRadius = 14
        button.showsActiveBorder = false
        button.hoverFillColor = NSColor.white.withAlphaComponent(0.16)
        button.pressFillColor = NSColor.white.withAlphaComponent(0.26)
        button.activeFillColor = NSColor.controlAccentColor
        button.activeTintColor = .white
        button.inactiveTintColor = NSColor.white.withAlphaComponent(0.75)
        button.imagePosition = .imageOnly
        button.target = context.coordinator
        button.action = #selector(Coordinator.tapped)
        context.coordinator.button = button
        return button
    }

    func updateNSView(_ button: HoverIconButton, context: Context) {
        context.coordinator.parent = self
        button.image = icon.image(size: 15, accessibilityDescription: toggleTitle)
        button.setAccessibilityLabel(toggleTitle)
        button.isActiveState = isOn
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject {
        var parent: InputMenuButton
        weak var button: HoverIconButton?
        init(_ parent: InputMenuButton) { self.parent = parent }

        @objc func tapped() {
            let menu = NSMenu()
            let toggle = NSMenuItem(title: parent.toggleTitle, action: #selector(toggleAction), keyEquivalent: "")
            toggle.target = self
            menu.addItem(toggle)
            menu.addItem(.separator())
            let defaultItem = NSMenuItem(title: L("系统默认设备"), action: #selector(selectDefault), keyEquivalent: "")
            defaultItem.target = self
            defaultItem.state = parent.selectedDeviceID.isEmpty ? .on : .off
            menu.addItem(defaultItem)
            for device in parent.devices {
                let item = NSMenuItem(title: device.name, action: #selector(selectDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device.id
                item.state = parent.selectedDeviceID == device.id ? .on : .off
                menu.addItem(item)
            }
            if let button {
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
            }
        }

        @objc func toggleAction() { parent.onToggle() }
        @objc func selectDefault() { parent.onSelect("") }
        @objc func selectDevice(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? String { parent.onSelect(id) }
        }
    }
}
