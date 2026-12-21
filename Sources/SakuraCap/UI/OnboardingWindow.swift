// [INPUT]: 依赖权限中心、应用设置、LucideImage 与 SettingsAppearance。
// [OUTPUT]: 提供开屏窗口、三拍入场动画、权限步骤与完成页。
// [POS]: 首次启动的完整引导流程：开屏 → 权限（自动前进）→ 开始使用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

/// 开屏 + 引导窗口：约 85% 屏幕（最大 1080×720），带红绿灯的普通窗口。
/// 全程保持菜单栏 accessory 模式：不占 Dock，也不进入 Cmd+Tab。
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var window: OnboardingWindow?
    private var model: OnboardingFlowModel?
    private var isAppTerminating = false
    private var isCompletingFlow = false
    private var isClosingAfterConfirmation = false
    private var terminateObserver: NSObjectProtocol?

    override init() {
        super.init()
        // 退出应用（含系统设置的「退出并重新打开」与 ⌘Q）触发的关窗不算完成引导
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isAppTerminating = true }
        }
    }

    private func preferredScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func center(_ window: NSWindow, on screen: NSScreen?) {
        guard let screen else { window.center(); return }
        let visible = screen.visibleFrame
        let size = NSSize(width: min(window.frame.width, visible.width),
                          height: min(window.frame.height, visible.height))
        let origin = NSPoint(x: round(visible.midX - size.width / 2),
                             y: round(visible.midY - size.height / 2))
        window.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    func show() {
        if window == nil {
            let model = OnboardingFlowModel()
            model.onFinish = { [weak self] in self?.dismiss() }
            let window = OnboardingWindow()
            window.delegate = self
            window.onUserInteraction = { [weak window] in window?.level = .normal }
            window.sharingType = .readOnly
            window.contentView = NSHostingView(rootView: OnboardingRootView(model: model))
            self.model = model
            self.window = window
        }
        model?.prepareForShow()
        guard let window else { return }
        center(window, on: preferredScreen())
        window.alphaValue = 0
        window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    private func dismiss() {
        guard let window else { return }
        isCompletingFlow = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                window.orderOut(nil)
                window.close()
            }
        })
    }

    /// 点红叉关窗先确认；未点「开始使用」就关掉不标记完成、也不清掉进度。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isAppTerminating || isCompletingFlow || isClosingAfterConfirmation { return true }
        let alert = NSAlert()
        alert.messageText = L("先不完成引导吗？")
        alert.informativeText = L("关闭后下次启动仍会打开引导；已完成的权限授权不会受影响。")
        alert.addButton(withTitle: L("继续引导"))
        let close = alert.addButton(withTitle: L("关闭"))
        close.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            isClosingAfterConfirmation = true
            return true
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        defer {
            isCompletingFlow = false
            isClosingAfterConfirmation = false
            model?.permissions.stop()
            model = nil
            window = nil
        }
        if isAppTerminating { return }
        if isCompletingFlow {
            AppSettings.shared.hasCompletedOnboarding = true
            AppSettings.shared.onboardingScreen = ""
            AppSettings.shared.onboardingSkippedPermissions = []
        }
        // 手动红叉关闭：保留 hasCompletedOnboarding = false 和上次停留页面/跳过集合
    }

    /// 退出并重新打开当前应用（用于需要重启才生效的授权）。
    func relaunch() {
        let bundlePath = Bundle.main.bundleURL.path
        isAppTerminating = true
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; open -n \(bundlePath.quotedForShell)"]
        try? process.run()
        NSApp.terminate(nil)
    }

}

final class OnboardingWindow: NSWindow {
    /// 引导首次出现时保持浮动，确保从后台/终端拉起也能被看到；
    /// 用户真正点击窗口或按键后再恢复普通层级，避免一直挡住系统设置。
    var onUserInteraction: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .keyDown:
            if level != .normal { onUserInteraction?() }
        default:
            break
        }
        super.sendEvent(event)
    }

    init() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let visible = screen?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: min(visible.width * 0.85, 1080), height: min(visible.height * 0.85, 720))
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        super.init(contentRect: NSRect(origin: origin, size: size),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        backgroundColor = .windowBackgroundColor
        isOpaque = true
        isReleasedWhenClosed = false
        minSize = NSSize(width: 760, height: 540)
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - 流程模型

@MainActor
final class OnboardingFlowModel: ObservableObject {
    enum Screen: Equatable { case splash, permissions, tips }
    static let steps: [Screen] = [.permissions, .tips]

    @Published var screen: Screen = .splash
    @Published var direction: Int = 1
    @Published var doNotShowAgain = false
    let permissions = OnboardingPermissionCenter()
    var onFinish: (() -> Void)?

    init() {
        let skipped = AppSettings.shared.onboardingSkippedPermissions
            .compactMap(OnboardingPermissionCenter.Kind.init(rawValue:))
        permissions.restoreSkipped(Set(skipped))
        permissions.onSkippedChanged = { kinds in
            AppSettings.shared.onboardingSkippedPermissions = kinds.map(\.rawValue).sorted()
        }
        permissions.onRelaunchRequested = { [weak self] in
            self?.relaunch()
        }
    }

    private var order: Int {
        switch screen {
        case .splash: return 0
        case .permissions: return 1
        case .tips: return 2
        }
    }

    /// 展示时恢复上次进度：未完成引导时，重启后直接回到权限页/完成页。
    func prepareForShow() {
        direction = 1
        doNotShowAgain = false
        guard !AppSettings.shared.hasCompletedOnboarding else {
            screen = .splash
            return
        }
        switch AppSettings.shared.onboardingScreen {
        case "permissions": screen = .permissions
        case "tips": screen = .tips
        default: screen = .splash
        }
    }

    func continueFromSplash() {
        if doNotShowAgain {
            finish()
        } else {
            go(.permissions)
        }
    }

    func go(_ target: Screen) {
        guard target != screen else { return }
        let targetOrder: Int
        switch target {
        case .splash: targetOrder = 0
        case .permissions: targetOrder = 1
        case .tips: targetOrder = 2
        }
        direction = targetOrder > order ? 1 : -1
        screen = target
        switch target {
        case .splash: AppSettings.shared.onboardingScreen = ""
        case .permissions: AppSettings.shared.onboardingScreen = "permissions"
        case .tips: AppSettings.shared.onboardingScreen = "tips"
        }
    }

    func finish() {
        AppSettings.shared.hasCompletedOnboarding = true
        AppSettings.shared.onboardingScreen = ""
        AppSettings.shared.onboardingSkippedPermissions = []
        onFinish?()
    }

    /// 需要重启生效的授权：保存进度、拉起新实例后退出当前实例。
    func relaunch() {
        AppSettings.shared.onboardingScreen = "permissions"
        OnboardingWindowController.shared.relaunch()
    }
}

private extension String {
    var quotedForShell: String { "\"\(replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" }
}

// MARK: - 根视图

struct OnboardingRootView: View {
    @ObservedObject var model: OnboardingFlowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            OnboardingBackdrop()
            Group {
                switch model.screen {
                case .splash:
                    OnboardingSplashView(model: model)
                case .permissions:
                    OnboardingPermissionsView(center: model.permissions)
                case .tips:
                    OnboardingTipsView()
                }
            }
            .id(model.screen)
            .transition(pageTransition)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            if model.screen != .splash {
                OnboardingFooter(model: model, permissions: model.permissions)
            }
        }
        .animation(Motion.snappy(reduceMotion), value: model.screen)
    }

    private var pageTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let insertion: Edge = model.direction >= 0 ? .trailing : .leading
        let removal: Edge = model.direction >= 0 ? .leading : .trailing
        return .asymmetric(insertion: .move(edge: insertion).combined(with: .opacity),
                           removal: .move(edge: removal).combined(with: .opacity))
    }
}

struct OnboardingBackdrop: View {
    var body: some View {
        ZStack {
            SettingsAppearance.color(SettingsAppearance.sidebar)
            LinearGradient(colors: [Color.pink.opacity(0.10), Color.clear, Color.orange.opacity(0.06)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .ignoresSafeArea()
    }
}

// MARK: - 开屏

struct OnboardingSplashView: View {
    enum Phase { case idle, logo, content, button }

    @ObservedObject var model: OnboardingFlowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var phase = OnboardingSplashPhase()

    private var shifted: Bool { phase.value == .content || phase.value == .button }

    var body: some View {
        ZStack {
            VStack(spacing: 14) {
                Spacer()
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 104, height: 104)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .shadow(color: .black.opacity(0.25), radius: 16, x: 0, y: 4)
                    .opacity(phase.value == .idle ? 0 : 1)
                    .scaleEffect(phase.value == .idle ? 0.5 : 1)
                    .offset(y: shifted ? -16 : 0)

                VStack(spacing: 6) {
                    Text(verbatim: "Sakura-Cap")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                    Text(L("菜单栏常驻的极简 Mac 录屏 / 截图 / 标注工具。"))
                        .font(.system(size: 13.5))
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .opacity(shifted ? 1 : 0)

                VStack(spacing: 6) {
                    Button {
                        model.continueFromSplash()
                    } label: {
                        Text(L("继续"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 30)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(SettingsAppearance.color(SettingsAppearance.focus)))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: [])

                    Text(L("按回车继续"))
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary).opacity(0.7))

                    Toggle(L("不再显示"), isOn: $model.doNotShowAgain)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                        .padding(.top, 4)
                }
                .opacity(phase.value == .button ? 1 : 0)
                .padding(.top, 6)

                Spacer()
            }

            VStack {
                Spacer()
                HStack(spacing: 5) {
                    LucideImage(.languages, size: 11)
                    Text(verbatim: "简体中文 · English · 日本語")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary).opacity(0.8))
                .opacity(shifted ? 1 : 0)
                .padding(.bottom, 22)
            }
        }
        .task { await animateIn() }
    }

    private func animateIn() async {
        if reduceMotion {
            phase.value = .button
            return
        }
        try? await Task.sleep(for: .milliseconds(400))
        withAnimation(.spring(response: 0.6, dampingFraction: 0.7)) { phase.value = .logo }
        try? await Task.sleep(for: .milliseconds(600))
        withAnimation(.easeOut(duration: 0.5)) { phase.value = .content }
        try? await Task.sleep(for: .milliseconds(400))
        withAnimation(.easeInOut(duration: 0.4)) { phase.value = .button }
    }
}

final class OnboardingSplashPhase: ObservableObject {
    @Published var value: OnboardingSplashView.Phase = .idle
}

// MARK: - 完成页

struct OnboardingTipsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var entrance = OnboardingEntranceState()

    private struct Feature {
        let icon: LucideIcon
        let title: String
        let detail: String
    }

    private var features: [Feature] {
        [
            Feature(icon: .circleDot, title: L("录制"), detail: L("菜单栏 →「开始录制」，可选全屏 / 区域 / 窗口。")),
            Feature(icon: .camera, title: L("截图"), detail: L("全屏 / 区域截图、OCR 取字、滚动截屏都在「截图」子菜单。")),
            Feature(icon: .penTool, title: L("标注与裁剪"), detail: L("截图后进标注编辑器，录屏后进裁剪页，都能直接保存、拷贝或定住。")),
            Feature(icon: .keyboard, title: L("快捷键"), detail: L("全局快捷键默认为空，去「设置 → 快捷键」绑定你习惯的组合键。")),
        ]
    }

    private let columns = [GridItem(.fixed(310), spacing: 14), GridItem(.fixed(310), spacing: 14)]

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(Color.green.opacity(0.14)).frame(width: 72, height: 72)
                LucideImage(.check, size: 30).foregroundStyle(.green)
            }
            .entrance(0, appeared: entrance.appeared, reduceMotion: reduceMotion)

            VStack(spacing: 6) {
                Text(L("开始使用"))
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                Text(L("权限已经设置完成，这些是日常会用到的主要入口。"))
                    .font(.system(size: 13))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .multilineTextAlignment(.center)
            }
            .entrance(1, appeared: entrance.appeared, reduceMotion: reduceMotion)

            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(features.indices, id: \.self) { index in
                    featureCard(features[index])
                        .entrance(index + 2, appeared: entrance.appeared, reduceMotion: reduceMotion)
                }
            }
            .padding(.top, 4)

            Text(L("随时可点菜单栏图标开始；也可以从「设置」窗口底部重新打开本引导或检查更新。"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .entrance(6, appeared: entrance.appeared, reduceMotion: reduceMotion)
        }
        .frame(width: 660)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 56)
        .onAppear {
            withAnimation(.easeOut(duration: 0.35)) { entrance.appeared = true }
        }
    }

    private func featureCard(_ feature: Feature) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.pink.opacity(0.14))
                    .frame(width: 34, height: 34)
                LucideImage(feature.icon, size: 16)
                    .foregroundStyle(.pink)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(feature.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                Text(feature.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 310, height: 96, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SettingsAppearance.color(SettingsAppearance.border), lineWidth: 0.5)
                )
        )
    }
}

// MARK: - 页脚

struct OnboardingFooter: View {
    @ObservedObject var model: OnboardingFlowModel
    @ObservedObject var permissions: OnboardingPermissionCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                ForEach(Array(OnboardingFlowModel.steps.enumerated()), id: \.offset) { _, step in
                    Circle()
                        .fill(step == model.screen
                              ? SettingsAppearance.color(SettingsAppearance.focus)
                              : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                        .animation(Motion.snappy(reduceMotion), value: model.screen)
                }
            }
            Spacer()
            switch model.screen {
            case .permissions:
                Button(L("上一步")) {
                    withAnimation(Motion.snappy(reduceMotion)) { model.go(.splash) }
                }
                Button(L("下一步")) {
                    withAnimation(Motion.snappy(reduceMotion)) { model.go(.tips) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!permissions.requiredGranted)
                .keyboardShortcut(.defaultAction)
            case .tips:
                Button(L("上一步")) {
                    withAnimation(Motion.snappy(reduceMotion)) { model.go(.permissions) }
                }
                Button(L("开始使用")) { model.finish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .splash:
                EmptyView()
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
    }
}
