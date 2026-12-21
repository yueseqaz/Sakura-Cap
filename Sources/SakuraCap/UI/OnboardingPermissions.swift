// [INPUT]: 依赖 PermissionCenter、AVFoundation、ScreenCaptureKit、LucideImage 与 PermissionDragGuide。
// [OUTPUT]: 提供引导中的权限状态机（OnboardingPermissionCenter）与左右两栏权限视图。
// [POS]: 开屏引导的授权交互：一次聚焦一项、授权后自动前进、1.5s 轮询 + 切回前台刷新。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class OnboardingPermissionCenter: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable {
        case screenRecording, microphone, inputMonitoring, accessibility, camera

        var id: String { rawValue }

        var title: String {
            switch self {
            case .screenRecording: return L("屏幕录制")
            case .microphone: return L("麦克风")
            case .inputMonitoring: return L("输入监控")
            case .accessibility: return L("辅助功能")
            case .camera: return L("摄像头")
            }
        }

        var detail: String {
            switch self {
            case .screenRecording: return L("录制屏幕、截图与滚动长截图需要。")
            case .microphone: return L("录制麦克风声音需要。")
            case .inputMonitoring: return L("鼠标点击标记与键盘按键显示需要。")
            case .accessibility: return L("长截图自动滚动与划词翻译需要。")
            case .camera: return L("摄像头画中画需要。")
            }
        }

        var icon: LucideIcon {
            switch self {
            case .screenRecording: return .scan
            case .microphone: return .mic
            case .inputMonitoring: return .mousePointerClick
            case .accessibility: return .keyboard
            case .camera: return .video
            }
        }

        var isRequired: Bool { self == .screenRecording }
        var supportsDragGuide: Bool {
            self == .screenRecording || self == .inputMonitoring || self == .accessibility
        }

        func openSettings() {
            switch self {
            case .screenRecording: PermissionCenter.openScreenCaptureSettings()
            case .microphone: PermissionCenter.openMicrophoneSettings()
            case .inputMonitoring: PermissionCenter.openInputMonitoringSettings()
            case .accessibility: PermissionCenter.openAccessibilitySettings()
            case .camera: PermissionCenter.openCameraSettings()
            }
        }
    }

    enum Status: Equatable {
        case pending, waiting, off, skipped, granted
    }

    @Published var focus: Kind?
    @Published private(set) var granted: Set<Kind> = []
    @Published private(set) var denied: Set<Kind> = []
    @Published private(set) var waiting: Set<Kind> = []
    @Published private(set) var skipped: Set<Kind> = []
    /// 已在系统设置里开启、但当前进程要重启才能生效的权限
    @Published private(set) var needsRelaunch: Set<Kind> = []

    private var pollTimer: Timer?
    private var advanceTask: Task<Void, Never>?
    private var didLoad = false
    /// 跳过集合变化时回调（用于持久化，重启后保留）
    var onSkippedChanged: ((Set<Kind>) -> Void)?
    /// 授权后需要重启才能生效时由视图调用
    var onRelaunchRequested: (() -> Void)?

    func restoreSkipped(_ kinds: Set<Kind>) {
        guard !kinds.isEmpty else { return }
        skipped = kinds
    }

    static let advanceDelay: Duration = .milliseconds(1100)
    static let pollInterval: TimeInterval = 1.5

    var kinds: [Kind] { Kind.allCases }

    var requiredGranted: Bool { granted.contains(.screenRecording) }
    var grantedCount: Int { kinds.filter { granted.contains($0) }.count }

    func status(_ kind: Kind) -> Status {
        if granted.contains(kind) { return .granted }
        if skipped.contains(kind) { return .skipped }
        if waiting.contains(kind) { return .waiting }
        if denied.contains(kind) { return .off }
        return .pending
    }

    // MARK: - 生命周期

    func start() {
        Task {
            await refresh()
            if !didLoad {
                didLoad = true
                focus = nextOpen(after: nil)
            }
        }
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, NSApp.isActive else { return }
                Task { await self.refresh() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        advanceTask?.cancel()
        advanceTask = nil
        PermissionDragGuide.shared.stop()
    }

    // MARK: - 刷新

    func refresh() async {
        var nowGranted: Set<Kind> = []
        var nowDenied: Set<Kind> = []
        let screenPreflight = PermissionCenter.screenCaptureGranted()
        if screenPreflight { nowGranted.insert(.screenRecording) }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: nowGranted.insert(.microphone)
        case .denied, .restricted: nowDenied.insert(.microphone)
        default: break
        }
        let inputPreflight = PermissionCenter.inputMonitoringGranted()
        if inputPreflight { nowGranted.insert(.inputMonitoring) }
        let accessibilityPreflight = PermissionCenter.accessibilityGranted()
        if accessibilityPreflight { nowGranted.insert(.accessibility) }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: nowGranted.insert(.camera)
        case .denied, .restricted: nowDenied.insert(.camera)
        default: break
        }

        // 当前进程读不到新授权，但磁盘上已经开了：起一个子进程重新读 TCC，
        // 读到了就说明「已授权，需要重启应用才生效」。
        // 已判定需要重启的权限在重启前继续视为已授权，避免下一轮轮询又把它刷掉。
        var relaunchNow: Set<Kind> = []
        if !screenPreflight {
            if needsRelaunch.contains(.screenRecording) {
                nowGranted.insert(.screenRecording)
            } else if waiting.contains(.screenRecording), await probeGranted("--check-screen-capture-granted") {
                nowGranted.insert(.screenRecording)
                relaunchNow.insert(.screenRecording)
            }
        }
        if !inputPreflight {
            if needsRelaunch.contains(.inputMonitoring) {
                nowGranted.insert(.inputMonitoring)
            } else if waiting.contains(.inputMonitoring), await probeGranted("--check-input-monitoring-granted") {
                nowGranted.insert(.inputMonitoring)
                relaunchNow.insert(.inputMonitoring)
            }
        }
        if !accessibilityPreflight {
            if needsRelaunch.contains(.accessibility) {
                nowGranted.insert(.accessibility)
            } else if waiting.contains(.accessibility), await probeGranted("--check-accessibility-granted") {
                nowGranted.insert(.accessibility)
                relaunchNow.insert(.accessibility)
            }
        }

        if screenPreflight { needsRelaunch.remove(.screenRecording) }
        if inputPreflight { needsRelaunch.remove(.inputMonitoring) }
        if accessibilityPreflight { needsRelaunch.remove(.accessibility) }
        if !relaunchNow.isDisjoint(with: waiting) {
            needsRelaunch.formUnion(relaunchNow.intersection(waiting))
        }
        if denied != nowDenied { denied = nowDenied }
        let newlyGranted = nowGranted.subtracting(granted)
        if granted != nowGranted { granted = nowGranted }
        guard !newlyGranted.isEmpty else { return }
        waiting.subtract(newlyGranted)
        if !skipped.isDisjoint(with: newlyGranted) {
            skipped.subtract(newlyGranted)
            onSkippedChanged?(skipped)
        }
        if let guided = PermissionDragGuide.shared.kind, newlyGranted.contains(guided) {
            PermissionDragGuide.shared.stop()
        }
        // 需要重启的权限停留在当前页，让「退出并重新打开」按钮保持可见
        if let focus, newlyGranted.contains(focus), !needsRelaunch.contains(focus) {
            scheduleAdvance(from: focus)
        }
    }

    /// 起一个同二进制的子进程重新检查 TCC（800ms 超时）。子进程读到已授权 → 当前进程需要重启。
    private func probeGranted(_ argument: String) async -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = [argument]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global().async {
                        process.waitUntilExit()
                        group.leave()
                    }
                    if group.wait(timeout: .now() + .milliseconds(800)) == .timedOut {
                        process.terminate()
                        continuation.resume(returning: false)
                    } else {
                        continuation.resume(returning: process.terminationStatus == 0)
                    }
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    // MARK: - 操作

    /// 主按钮：未请求过就发起系统请求；请求过/被拒/等待中就打开对应设置页。
    func act(_ kind: Kind) {
        focus = kind
        advanceTask?.cancel()
        Task {
            switch (kind, status(kind)) {
            case (.screenRecording, .pending):
                _ = PermissionCenter.requestScreenCapture()
            case (.microphone, .pending):
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            case (.inputMonitoring, .pending):
                _ = PermissionCenter.requestInputMonitoring()
            case (.accessibility, .pending):
                _ = PermissionCenter.requestAccessibility()
            case (.camera, .pending):
                _ = await AVCaptureDevice.requestAccess(for: .video)
            default:
                break
            }
            await refresh()
            guard !granted.contains(kind) else { return }
            kind.openSettings()
            waiting.insert(kind)
            if kind.supportsDragGuide {
                PermissionDragGuide.shared.start(for: kind)
            }
        }
    }

    func skip(_ kind: Kind) {
        skipped.insert(kind)
        onSkippedChanged?(skipped)
        waiting.remove(kind)
        if PermissionDragGuide.shared.kind == kind {
            PermissionDragGuide.shared.stop()
        }
        if focus == kind {
            focus = nextOpen(after: kind)
        }
    }

    func select(_ kind: Kind) {
        advanceTask?.cancel()
        focus = kind
    }

    private func scheduleAdvance(from kind: Kind) {
        advanceTask?.cancel()
        advanceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.advanceDelay)
            guard !Task.isCancelled, let self, self.focus == kind else { return }
            self.focus = self.nextOpen(after: kind)
        }
    }

    private func nextOpen(after kind: Kind?) -> Kind? {
        let open = kinds.filter {
            let s = status($0)
            return s == .pending || s == .waiting || s == .off
        }
        guard let kind else { return open.first }
        guard let index = open.firstIndex(of: kind) else { return open.first }
        if open.indices.contains(index + 1) { return open[index + 1] }
        return open.first(where: { $0 != kind })
    }
}

// MARK: - 权限页

struct OnboardingPermissionsView: View {
    @ObservedObject var center: OnboardingPermissionCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var entrance = OnboardingEntranceState()

    var body: some View {
        HStack(alignment: .top, spacing: 36) {
            checklist
                .frame(width: 296, alignment: .leading)
                .entrance(0, appeared: entrance.appeared, reduceMotion: reduceMotion)
            stage
                .frame(maxWidth: .infinity)
                .entrance(1, appeared: entrance.appeared, reduceMotion: reduceMotion)
        }
        .padding(.horizontal, 40)
        .padding(.top, 30)
        .padding(.bottom, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            center.start()
            withAnimation(.easeOut(duration: 0.35)) { entrance.appeared = true }
        }
        .onDisappear { center.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await center.refresh() }
        }
    }

    // MARK: 左栏：检查清单

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("\(center.grantedCount) / \(center.kinds.count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(center.requiredGranted ? Color.green : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule(style: .continuous)
                        .fill((center.requiredGranted ? Color.green : Color.primary).opacity(0.12)))
                if center.requiredGranted {
                    Text(L("必选已就绪"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }
            .padding(.bottom, 12)

            Text(L("授予权限"))
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
            Text(L("屏幕录制是必选权限；其余按需开启，缺失只影响对应功能。"))
                .font(.system(size: 12))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)

            VStack(spacing: 6) {
                ForEach(Array(center.kinds.enumerated()), id: \.element) { index, kind in
                    PermissionChecklistRow(
                        kind: kind,
                        status: center.status(kind),
                        isActive: center.focus == kind,
                        onSelect: { center.select(kind) }
                    )
                    .entrance(index + 1, appeared: entrance.appeared, reduceMotion: reduceMotion)
                }
            }
            .padding(.top, 18)
        }
    }

    // MARK: 右栏：当前权限舞台

    @ViewBuilder
    private var stage: some View {
        VStack(spacing: 0) {
            if let kind = center.focus {
                PermissionStage(center: center, kind: kind)
                    .id(kind)
            } else {
                allSetStage
            }
        }
        .frame(maxWidth: .infinity, minHeight: 372)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(SettingsAppearance.color(SettingsAppearance.border), lineWidth: 0.5)
                )
        )
        .animation(Motion.standard(reduceMotion), value: center.focus)
    }

    private var allSetStage: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.14))
                    .frame(width: 88, height: 88)
                LucideImage(.check, size: 34)
                    .foregroundStyle(.green)
            }
            Text(L("全部就绪"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
            Text(L("权限已按要求开启，可以开始使用 Sakura-Cap 了。"))
                .font(.system(size: 12.5))
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

private struct PermissionChecklistRow: View {
    let kind: OnboardingPermissionCenter.Kind
    let status: OnboardingPermissionCenter.Status
    let isActive: Bool
    let onSelect: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                statusIcon
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(kind.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                        if kind.isRequired {
                            Text(L("必选"))
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.18)))
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? SettingsAppearance.color(SettingsAppearance.selection)
                          : Color.primary.opacity(hover.isHovered ? 0.06 : 0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isActive ? SettingsAppearance.color(SettingsAppearance.focus).opacity(0.35) : Color.clear,
                                  lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
    }

    private var statusIcon: some View {
        Group {
            switch status {
            case .granted: LucideImage(.circleCheck, size: 15).foregroundStyle(.green)
            case .off: LucideImage(.triangleAlert, size: 15).foregroundStyle(.orange)
            case .waiting: LucideImage(.circleDashed, size: 15).foregroundStyle(.orange)
            case .skipped: LucideImage(.circleDashed, size: 15).foregroundStyle(.secondary)
            case .pending: LucideImage(kind.icon, size: 15).foregroundStyle(.secondary)
            }
        }
        .frame(width: 18)
    }

    private var statusText: String {
        switch status {
        case .granted: return L("已开启")
        case .waiting: return L("等待中")
        case .off: return L("未开启")
        case .skipped: return L("已跳过")
        case .pending: return L("未开启")
        }
    }

    private var statusColor: Color {
        switch status {
        case .granted: return .green
        case .waiting, .off: return .orange
        default: return SettingsAppearance.color(SettingsAppearance.secondary)
        }
    }
}

private struct PermissionStage: View {
    @ObservedObject var center: OnboardingPermissionCenter
    let kind: OnboardingPermissionCenter.Kind

    private var status: OnboardingPermissionCenter.Status { center.status(kind) }

    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Color.pink.opacity(0.28), Color.orange.opacity(0.22)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 84, height: 84)
                LucideImage(kind.icon, size: 32)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
            }

            if status == .granted {
                Text(L("已开启"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.green)
                Text(grantedBody)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340)
                if center.needsRelaunch.contains(kind) {
                    Button {
                        center.onRelaunchRequested?()
                    } label: {
                        Text(L("退出并重新打开"))
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(SettingsAppearance.color(SettingsAppearance.focus)))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                    Text(L("重启后会自动回到这一页"))
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                }
            } else {
                Text(status == .waiting ? L("请在系统设置中打开 Sakura-Cap 的开关") : kind.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                    .multilineTextAlignment(.center)
                Text(hintText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 360)

                HStack(spacing: 10) {
                    Button {
                        center.act(kind)
                    } label: {
                        Text(primaryTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(SettingsAppearance.color(SettingsAppearance.focus)))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    if !kind.isRequired {
                        Button {
                            center.skip(kind)
                        } label: {
                            Text(L("跳过"))
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)

                if status == .waiting {
                    HStack(spacing: 6) {
                        Circle().fill(Color.green).frame(width: 6, height: 6)
                        Text(L("开启后会自动继续"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    }
                    .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
    }

    private var grantedBody: String {
        if center.needsRelaunch.contains(kind) {
            return L("已开启，但需要重启 Sakura-Cap 后才能生效。")
        }
        return kind.detail
    }

    private var hintText: String {
        switch status {
        case .pending:
            return kind.detail
        case .waiting:
            return L("已打开系统设置，授权完成后会自动继续。")
        case .off:
            return L("之前被拒绝了，需要在系统设置里手动打开。")
        case .skipped:
            return kind.detail
        case .granted:
            return kind.detail
        }
    }

    private var primaryTitle: String {
        switch status {
        case .pending: return L("去授权")
        case .waiting, .off, .skipped: return L("打开系统设置")
        case .granted: return L("已开启")
        }
    }
}

/// 引导页共用的依次入场状态：一个容器驱动整组节奏。
final class OnboardingEntranceState: ObservableObject {
    @Published var appeared = false
}

struct OnboardingEntranceModifier: ViewModifier {
    let index: Int
    let appeared: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 8)
                .animation(.easeOut(duration: 0.32).delay(Double(index) * 0.035), value: appeared)
        }
    }
}

extension View {
    func entrance(_ index: Int, appeared: Bool, reduceMotion: Bool) -> some View {
        modifier(OnboardingEntranceModifier(index: index, appeared: appeared, reduceMotion: reduceMotion))
    }
}
