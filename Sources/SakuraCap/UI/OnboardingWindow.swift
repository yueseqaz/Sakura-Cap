// [INPUT]: 依赖权限中心、应用设置、LucideImage 与 SettingsAppearance。
// [OUTPUT]: 提供开屏窗口、三拍入场动画、权限步骤与完成页。
// [POS]: 首次启动的完整引导流程：开屏 → 权限（自动前进）→ 开始使用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

/// 开屏 + 引导窗口：约 85% 屏幕（最大 1080×720），带红绿灯的普通窗口。
/// 展示期间显示在 Cmd+Tab 中，关闭后退回菜单栏模式。
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var window: OnboardingWindow?
    private var model: OnboardingFlowModel?

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if window == nil {
            let model = OnboardingFlowModel()
            model.onFinish = { [weak self] in self?.dismiss() }
            let window = OnboardingWindow()
            window.delegate = self
            window.sharingType = .readOnly
            window.contentView = NSHostingView(rootView: OnboardingRootView(model: model))
            self.model = model
            self.window = window
        }
        model?.restart()
        guard let window else { return }
        window.center()
        window.alphaValue = 0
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
        AppSettings.shared.hasCompletedOnboarding = true
        model?.permissions.stop()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                window.orderOut(nil)
                window.close()
                self?.window = nil
                self?.model = nil
                self?.restoreActivationPolicy()
            }
        })
    }

    /// 关掉即视为已看过，避免每次启动都弹（菜单里仍可重新打开）。
    func windowWillClose(_ notification: Notification) {
        AppSettings.shared.hasCompletedOnboarding = true
        model?.permissions.stop()
        model = nil
        window = nil
        restoreActivationPolicy(excluding: notification.object as? NSWindow)
    }

    private func restoreActivationPolicy(excluding closing: NSWindow? = nil) {
        let hasOtherNormalWindow = NSApp.windows.contains {
            $0 !== closing && $0.isVisible && $0.level == .normal
        }
        if !hasOtherNormalWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

final class OnboardingWindow: NSWindow {
    init() {
        let visible = NSScreen.main?.visibleFrame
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

    private var order: Int {
        switch screen {
        case .splash: return 0
        case .permissions: return 1
        case .tips: return 2
        }
    }

    func restart() {
        direction = 1
        doNotShowAgain = false
        screen = .splash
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
    }

    func finish() {
        onFinish?()
    }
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
                OnboardingFooter(model: model)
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
                .offset(y: shifted ? -16 : 0)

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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("开始使用"))
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                .entrance(0, appeared: entrance.appeared, reduceMotion: reduceMotion)
            tipRow(.circleDot, L("录制"), L("菜单栏 →「开始录制」，可选全屏 / 区域 / 窗口。"))
                .entrance(1, appeared: entrance.appeared, reduceMotion: reduceMotion)
            tipRow(.camera, L("截图"), L("全屏 / 区域截图、OCR 取字、滚动截屏都在「截图」子菜单。"))
                .entrance(2, appeared: entrance.appeared, reduceMotion: reduceMotion)
            tipRow(.penTool, L("标注与裁剪"), L("截图后进标注编辑器，录屏后进裁剪页，都能直接保存、拷贝或定住。"))
                .entrance(3, appeared: entrance.appeared, reduceMotion: reduceMotion)
            tipRow(.keyboard, L("快捷键"), L("全局快捷键默认为空，去「设置 → 快捷键」绑定你习惯的组合键。"))
                .entrance(4, appeared: entrance.appeared, reduceMotion: reduceMotion)
            Text(L("随时可点菜单栏图标开始；也可以从「设置」窗口底部重新打开本引导或检查更新。"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                .fixedSize(horizontal: false, vertical: true)
                .entrance(5, appeared: entrance.appeared, reduceMotion: reduceMotion)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 44)
        .padding(.top, 40)
        .padding(.bottom, 70)
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear {
            withAnimation(.easeOut(duration: 0.35)) { entrance.appeared = true }
        }
    }

    private func tipRow(_ icon: LucideIcon, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            LucideImage(icon, size: 16)
                .foregroundStyle(.pink)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 页脚

struct OnboardingFooter: View {
    @ObservedObject var model: OnboardingFlowModel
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
                .disabled(!model.permissions.requiredGranted)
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
