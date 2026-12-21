import AppKit
import AVFoundation
import ScreenCaptureKit

/// Overrides for one MCP recording; never writes to the app's preferences.
struct AutomationRecordingConfiguration {
    enum Target {
        case window(SCContentFilter, name: String, frame: CGRect)
        case display(CGDirectDisplayID)
        case allDisplays
        case region(CGDirectDisplayID, CGRect)
    }

    let target: Target
    let outputDirectory: URL
    let fileNamePattern: String
    let durationLimit: TimeInterval?
    var systemAudio = false
    var microphone = false
    var microphoneDeviceID = ""
    var countdown = false
    var clickIndicators = false
    var keyDisplay = false
    var cameraPiP = false
    var cameraDeviceID = ""
    var cameraSize = 18.0
    var cameraCorner: PiPCorner = .bottomRight
    var cameraMirror = true
    var showFPSOverlay = false
    var soundCues = false
    var showCursor = true
    var codec: VideoCodec
    var quality: VideoQuality
    var customBitrateMbps: Double
    var fps: FPSOption
    var outputResolution: OutputResolution
    var colorSpace: ColorSpaceOption
}

/// 本次录制会话的目标屏幕/区域/窗口（运行时状态，不写入设置）。
enum RecordingSessionTarget: Equatable {
    case display(CGDirectDisplayID)
    case allDisplays
    case region(RegionSelection)
    case window(bounds: NSRect?, displayID: CGDirectDisplayID?)

    var primaryDisplayID: CGDirectDisplayID? {
        switch self {
        case .display(let id): return id
        case .allDisplays: return nil
        case .region(let region): return region.displayID
        case .window(_, let displayID): return displayID
        }
    }
}

/// 录制状态机：idle → preparing → countdown → recording → finalizing → idle。
/// 对外唯一入口（toggle/start/stop），面板、快捷键、菜单都走它。
@MainActor
final class RecordingController: ObservableObject {
    enum State: Equatable {
        case idle, ready, preparing, countdown, recording, finalizing
    }

    /// 当前唯一实例（弱引用）：手动打开工作台时回查最近录制的点击记录
    static weak var active: RecordingController?

    @Published private(set) var state: State = .idle
    /// 用户是否已经明确选过录制方式/目标（菜单打开 HUD 时默认未选）
    @Published private(set) var targetChosen = false
    /// 本次录制会话的明确目标；不再靠上次设置猜屏幕
    @Published private(set) var sessionTarget: RecordingSessionTarget?
    /// 本次录制输出格式：普通 MP4 或选区 GIF 动图
    @Published private(set) var sessionFormat: RecordingOutputFormat = .video
    /// 点菜单栏时鼠标所在屏幕，用于 HUD 默认落点（并行录制也用它作为 HUD 所在屏）
    @Published private(set) var preferredDisplayID: CGDirectDisplayID?
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var isPaused = false
    @Published private(set) var measuredFPS = 0
    @Published var banner: String?

    private(set) var lastSavedFiles: [URL] = []
    /// 每个保存文件对应的点击记录（自动聚焦用；与 lastSavedFiles 顺序一致）
    private(set) var lastSavedRecordings: [(url: URL, clicks: [RecordedClick])] = []

    let settings = AppSettings.shared

    private var sessions: [StreamSession] = []
    private var mic: MicCapture?
    private var timer: Timer?
    private var recordStart: TimeInterval?
    private var pauseStartedAt: TimeInterval?
    private var pausedTotal: TimeInterval = 0
    private var generation = 0
    private(set) var automationConfiguration: AutomationRecordingConfiguration?
    private var automationCompletion: (([URL], TimeInterval, String?) -> Void)?
    private var startTask: Task<Void, Never>?
    private var detachedFinalization: Task<[(url: URL, clicks: [RecordedClick])], Never>?
    private var focusEnabledForRecording = false
    private let screenMonitor = ScreenChangeMonitor()

    init() {
        RecordingController.active = self
        screenMonitor.onScreensChanged = { [weak self] in self?.handleScreensChanged() }
    }

    var isBusy: Bool { state != .idle }

    func toggle() {
        switch state {
        case .idle, .ready:
            start()
        default:
            stop()
        }
    }

    /// 点击菜单栏那一刻确定 HUD 所在屏
    func pinHUDDisplay(_ id: CGDirectDisplayID) {
        preferredDisplayID = id
    }

    /// 设定本次录制的输出格式（HUD 上显示 GIF 模式）
    func setSessionFormat(_ format: RecordingOutputFormat) {
        guard state == .idle || state == .ready else { return }
        sessionFormat = format
    }

    /// 设定本次录制的明确目标（显示/区域/窗口/全部屏）
    func setSessionTarget(_ target: RecordingSessionTarget?) {
        if let id = target?.primaryDisplayID {
            preferredDisplayID = id
        }
        sessionTarget = target
    }

    /// HUD 该显示在哪块屏幕：优先本次目标，其次点击菜单栏时的屏幕
    var hudDisplayID: CGDirectDisplayID? {
        sessionTarget?.primaryDisplayID ?? preferredDisplayID
    }

    func clearSessionTarget() {
        sessionTarget = nil
        preferredDisplayID = nil
        targetChosen = false
    }

    /// 选择完成后进入「待开始」：不立即采集，等用户点「开始录制」
    func arm() {
        guard state == .idle || state == .ready else { return }
        banner = nil
        if state == .idle { state = .ready }
        targetChosen = true
    }

    /// 从菜单打开录制 HUD：不预选任何方式，等用户在 HUD 上选
    func openHUD() {
        guard state == .idle else { return }
        banner = nil
        WindowCaptureStore.shared.clear()
        sessionTarget = nil
        sessionFormat = .video
        targetChosen = false
        state = .ready
    }

    /// HUD 上选定全屏等无需二次选择的模式
    func confirmTarget() {
        guard state == .ready else { return }
        targetChosen = true
    }

    /// 仅供 `--hud-probe` 回归：直接切换状态而不启动采集，用来复现 HUD 在各状态下的布局。
    func setStateForProbe(_ next: State) { state = next }

    /// 取消「待开始」状态
    func cancelArmed() {
        guard state == .ready else { return }
        WindowCaptureStore.shared.clear()
        clearSessionTarget()
        sessionFormat = .video
        state = .idle
    }

    /// 暂停/继续（仅录制中有意义）
    func togglePause() {
        guard state == .recording else { return }
        if isPaused {
            if let start = pauseStartedAt { pausedTotal += ProcessInfo.processInfo.systemUptime - start }
            pauseStartedAt = nil
            isPaused = false
            for session in sessions { session.resume() }
            Log.app.info("录制已继续")
        } else {
            isPaused = true
            measuredFPS = 0
            pauseStartedAt = ProcessInfo.processInfo.systemUptime
            for session in sessions { session.pause() }
            Log.app.info("录制已暂停")
        }
    }

    func start() {
        guard state == .idle || state == .ready else { return }
        if state == .ready && !targetChosen { return }
        beginStart()
    }

    @discardableResult
    func startForAutomation(_ configuration: AutomationRecordingConfiguration,
                            completion: @escaping ([URL], TimeInterval, String?) -> Void) -> Bool {
        guard state == .idle else { return false }
        sessionTarget = nil
        preferredDisplayID = nil
        automationConfiguration = configuration
        automationCompletion = completion
        beginStart()
        return true
    }

    private func beginStart() {
        generation += 1
        let gen = generation
        let usesGIF = automationConfiguration == nil && sessionFormat == .gif
        let microphone = usesGIF ? false : (automationConfiguration?.microphone ?? settings.recordMicrophone)
        let microphoneDeviceID = automationConfiguration?.microphoneDeviceID ?? settings.microphoneDeviceID
        banner = nil
        elapsed = 0
        state = .preparing
        startTask = Task {
            await startFlow(generation: gen, microphone: microphone, microphoneDeviceID: microphoneDeviceID)
            if startTask != nil {
                if state != .finalizing { state = .finalizing }
                await finish(wasRecording: false, duration: 0)
            }
        }
    }

    func stop() {
        switch state {
        case .idle, .finalizing:
            return
        case .ready:
            cancelArmed()
        case .preparing, .countdown:
            // Startup owns any resources it is still acquiring. Let it unwind and clean up once.
            generation += 1
            state = .finalizing
            startTask?.cancel()
        case .recording:
            tick()
            let duration = elapsed
            // Stop appending on every display before finalizing the first writer.
            for session in sessions { session.pause() }
            generation += 1
            state = .finalizing
            measuredFPS = 0
            stopTimer()
            isPaused = false
            pauseStartedAt = nil
            Task { await finish(wasRecording: true, duration: duration) }
        }
    }

    // MARK: - 启动流程

    private func startFlow(generation gen: Int, microphone: Bool, microphoneDeviceID: String) async {
        guard gen == generation else { return }
        let automation = automationConfiguration
        let outputFormat: RecordingOutputFormat = automation == nil ? sessionFormat : .video
        let isGIF = outputFormat == .gif

        func abort(_ message: String, showAlert: Bool = true) {
            guard gen == generation else { return }
            Log.app.error("录制启动失败: \(message, privacy: .public)")
            banner = message
            if showAlert && automation == nil {
                let alert = NSAlert()
                alert.messageText = L("无法开始录制")
                alert.informativeText = message
                alert.addButton(withTitle: L("好"))
                runModalAlert(alert)
            }
        }

        // 1. 屏幕录制权限
        guard PermissionCenter.screenCaptureGranted() else {
            if automation == nil { PermissionCenter.openScreenCaptureSettings() }
            abort(L("需要「屏幕录制」权限。已为你打开系统设置，请在「隐私与安全性 → 屏幕录制」中允许 Sakura-Cap，然后重新开始录制。"))
            return
        }
        guard gen == generation else { return }

        // 2. 输出目录（必须由用户选择）
        guard automation != nil || OutputDirectoryPicker.ensureDirectory() != nil else {
            abort(L("未选择输出目录，已取消录制"), showAlert: false)
            return
        }

        // 3. 刷新可采集内容（含窗口、显示器，天然覆盖热插拔）
        let catalog = DisplayCatalog.shared
        do {
            let displays = try await catalog.refresh()
            Log.app.notice("可采集内容: \(displays.count) 台显示器")
            if displays.isEmpty {
                if automation == nil { PermissionCenter.openScreenCaptureSettings() }
                abort(L("没有检测到可录制的显示器。请确认已在「隐私与安全性 → 屏幕录制」中允许 Sakura-Cap 访问。"))
                return
            }
        } catch {
            abort(L("无法获取可录制的内容。请在「隐私与安全性 → 屏幕录制」中确认已允许 Sakura-Cap 访问。"))
            return
        }
        guard gen == generation else { return }

        // 4. 生成录制计划
        let specs: [StreamSpec]
        do {
            specs = try StreamPlanner.buildSpecs(settings: settings, catalog: catalog, automation: automation,
                                                 outputFormat: outputFormat)
            for spec in specs {
                Log.app.notice("录制计划: \(spec.displayName, privacy: .public) \(spec.pixelWidth)×\(spec.pixelHeight) @\(spec.config.sourceRect.origin.x),\(spec.config.sourceRect.origin.y)+\(spec.config.sourceRect.width)x\(spec.config.sourceRect.height) 音频=\(spec.capturesSystemAudio)")
            }
        } catch {
            abort(String(format: L("无法开始录制：%@"), error.localizedDescription))
            return
        }

        // 5. 点击记录 / 点击指示 / 按键显示（可选功能，失败不阻断录制）
        // 点击记录（自动聚焦用）与「点击标记」显示解耦：权限可用就全程记录，
        // 只有点击标记开启时才主动申请输入监控权限、展示失败提示
        let clickIndicators = automation?.clickIndicators ?? settings.clickIndicatorEnabled
        if !isGIF, automation == nil || clickIndicators {
            IndicatorEngine.shared.onAnyClick = { [weak self] point in
                self?.recordClick(at: point)
            }
            IndicatorEngine.shared.beginCapture(requestIfNeeded: clickIndicators,
                                                showOverride: automation?.clickIndicators)
            if clickIndicators, !IndicatorEngine.shared.isMonitoring {
                banner = L("未获得「输入监控」权限，本次录制不含点击标记（不影响录制）。")
            }
        }
        if !isGIF, automation?.keyDisplay ?? settings.keyDisplayEnabled {
            KeyDisplay.shared.beginCapture(showOverride: automation?.keyDisplay)
            if !KeyDisplay.shared.isMonitoring {
                banner = L("未获得「输入监控」权限，本次录制不含按键提示（不影响录制）。")
            }
        }

        // 6. 麦克风：先启动并拿到实测格式（writer 建轨必须在 startWriting 之前，否则闪退）
        let micFormat = (microphone && !isGIF) ? await startMicrophoneAndGetFormat(
            deviceID: microphoneDeviceID, allowFallback: automation == nil, generation: gen) : nil
        guard gen == generation else { return }

        // 7. 创建各路 writer + stream（writer 未 arm，先热身丢帧，保证倒计时不入视频）
        sessions.removeAll()
        do {
            // 麦克风音轨只加进将要接收它的那一路 writer（并行模式 = 主屏路）
            let micTargetIndex: Int? = micFormat == nil
                ? nil
                : (specs.firstIndex { $0.capturesSystemAudio } ?? specs.indices.first)
            for (index, spec) in specs.enumerated() {
                let session = try StreamSession(
                    spec: spec,
                    codec: (automation?.codec ?? settings.codec).avCodecType,
                    quality: (automation?.quality ?? settings.quality),
                    frameRate: (automation?.fps ?? settings.fps).rawValue,
                    customBitrateMbps: (automation?.customBitrateMbps ?? settings.customBitrateMbps),
                    systemAudio: spec.capturesSystemAudio,
                    micAudio: index == micTargetIndex ? micFormat : nil)
                if index == 0 {
                    session.onFrameRate = { [weak self] fps in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == gen, self.state == .recording, !self.isPaused else { return }
                            self.measuredFPS = fps
                        }
                    }
                }
                sessions.append(session)
            }
            if let capture = mic, let micTargetIndex,
               sessions.indices.contains(micTargetIndex) {
                let micWriter = sessions[micTargetIndex].writer
                capture.setOnBuffer { buffer in
                    micWriter.appendAudio(buffer, track: .microphone)
                }
            }
        } catch {
            abort(L("无法启动屏幕采集。请在「隐私与安全性 → 屏幕录制」中确认已允许 Sakura-Cap 访问。"))
            return
        }

        // 8. 启动采集
        do {
            for session in sessions {
                guard gen == generation else { return }
                try await session.start()
            }
        } catch {
            abort(L("无法启动录制，请重试。若反复失败，请在「隐私与安全性 → 屏幕录制」中确认已允许 Sakura-Cap 访问。"))
            return
        }
        guard gen == generation else { return }

        // 9. 倒计时（不入视频）
        if automation?.countdown ?? settings.countdownEnabled {
            state = .countdown
            await CountdownCoordinator.run(seconds: 3, on: countdownScreens()) {
                self.generation == gen && self.state == .countdown
            }
            guard gen == generation else { return }
        }

        // 10. 先切换勿扰并等待完成，避免开录后的首批通知进入画面。
        if automation == nil, settings.dndDuringRecording {
            do {
                try await FocusMode.run(shortcut: settings.dndOnShortcut)
                focusEnabledForRecording = true
            } catch {
                guard gen == generation else { return }
                Log.app.error("开启勿扰失败: \(error.localizedDescription, privacy: .public)")
                banner = error.localizedDescription
                let alert = NSAlert()
                alert.messageText = L("勿扰未开启")
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: L("仍要录制"))
                alert.addButton(withTitle: L("取消录制"))
                if runModalAlert(alert) != .alertFirstButtonReturn { return }
            }
        }
        guard gen == generation else { return }
        if automation != nil, sessions.contains(where: { session in
            session.spec.displayID.map { CGDisplayIsActive($0) == 0 } ?? false
        }) {
            abort(L("所选显示器已断开"))
            return
        }

        // 11. 正式开录
        for session in sessions { session.armWriter() }
        recordStart = ProcessInfo.processInfo.systemUptime
        pauseStartedAt = nil
        pausedTotal = 0
        isPaused = false
        elapsed = 0
        startTimer()
        startTask = nil
        state = .recording
        SoundCue.playStart(enabled: automation?.soundCues)
        Log.app.info("开始录制：\(self.sessions.count) 路输出")
    }

    /// 录制中的一次全局点击：换算成视频内时间（剔除暂停）与画面归一化位置，
    /// 记到覆盖该点的哪一路会话上。点击标记未开启时不会收到回调。
    private func recordClick(at cgPoint: CGPoint) {
        guard state == .recording, !isPaused, let start = recordStart else { return }
        let time = max(0, ProcessInfo.processInfo.systemUptime - start - pausedTotal)
        for session in sessions {
            let bounds = session.spec.captureBounds
            guard bounds.width > 0, bounds.height > 0, bounds.contains(cgPoint) else { continue }
            let normalized = CGPoint(x: min(1, max(0, (cgPoint.x - bounds.minX) / bounds.width)),
                                     y: min(1, max(0, (cgPoint.y - bounds.minY) / bounds.height)))
            session.recordClick(RecordedClick(time: time, point: normalized))
            return
        }
    }

    /// 先启动麦克风并等待实测格式。格式必须在创建 FileWriter 前已知——
    /// AVAssetWriter 的所有轨道必须在 startWriting() 之前添加，懒建轨会抛异常闪退。
    private func startMicrophoneAndGetFormat(deviceID: String, allowFallback: Bool,
                                             generation gen: Int) async -> (sampleRate: Double, channels: Int)? {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        var granted = status == .authorized
        if status == .notDetermined {
            granted = await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard gen == generation else { return nil }
        guard granted else {
            banner = L("未获得麦克风权限，本次录制不含麦克风声音。")
            return nil
        }
        let capture = MicCapture()
        do {
            try capture.start(deviceID: deviceID, allowFallback: allowFallback)
        } catch {
            banner = L("麦克风不可用，本次录制不含麦克风声音。")
            return nil
        }
        mic = capture
        let format = await capture.waitForFormat(timeout: 1.5)
        guard gen == generation else { return nil }
        guard let format else {
            capture.stop()
            mic = nil
            banner = L("麦克风未就绪，本次录制不含麦克风声音。")
            return nil
        }
        return format
    }

    // MARK: - 停止流程

    private func finish(wasRecording: Bool, duration: TimeInterval) async {
        let automation = automationConfiguration
        let usedFormat = sessionFormat
        if wasRecording { SoundCue.playStop(enabled: automation?.soundCues) }
        IndicatorEngine.shared.endCapture()
        IndicatorEngine.shared.onAnyClick = nil
        KeyDisplay.shared.endCapture()
        mic?.stop(); mic = nil

        var saved = await teardownSessions(saveFiles: wasRecording)
        if let detachedFinalization {
            saved += await detachedFinalization.value
            self.detachedFinalization = nil
        }
        if wasRecording {
            lastSavedRecordings = saved
            lastSavedFiles = saved.map(\.url)
        }
        recordStart = nil
        if focusEnabledForRecording {
            focusEnabledForRecording = false
            do {
                try await FocusMode.run(shortcut: settings.dndOffShortcut)
            } catch {
                Log.app.error("关闭勿扰失败: \(error.localizedDescription, privacy: .public)")
                Toast.show(title: L("勿扰未关闭"), detail: error.localizedDescription)
            }
        }

        if wasRecording {
            if saved.isEmpty {
                let message = usedFormat == .gif
                    ? L("未能生成 GIF 动图。请缩短选区录制时长或重新选择区域后重试。")
                    : L("本次没有录到画面，文件未保存。请在「隐私与安全性 → 屏幕录制」中确认已允许 Sakura-Cap 访问，然后重试。")
                Log.app.error("录制零帧: \(message, privacy: .public)")
                banner = message
                if automation == nil {
                    let alert = NSAlert()
                    alert.messageText = L("未捕获到有效画面")
                    alert.informativeText = message
                    alert.addButton(withTitle: L("好"))
                    runModalAlert(alert)
                }
            } else {
                for entry in saved {
                    CompletionNotifier.shared.postSaved(url: entry.url, duration: duration)
                }
            }
        }
        Log.app.notice("停止录制，保存 \(saved.count) 个文件，时长 \(duration)，点击记录 \(saved.map(\.clicks.count), privacy: .public)")
        let completion = automationCompletion
        automationCompletion = nil
        automationConfiguration = nil
        startTask = nil
        elapsed = 0
        clearSessionTarget()
        sessionFormat = .video
        state = .idle
        completion?(saved.map(\.url), duration, saved.isEmpty ? banner : nil)
        if automation == nil, usedFormat != .gif, let first = saved.first, settings.autoTrimAfterRecording {
            WorkbenchWindowController.shared.show(url: first.url, origin: .recording, clicks: first.clicks)
        }
    }

    /// 收尾单路输出；GIF 会话把临时 MP4 逐帧转成 GIF 后删除临时文件。
    private func finalizeSession(_ session: StreamSession, saveFiles: Bool) async -> URL? {
        guard let captureURL = await session.finish(discardFiles: !saveFiles) else { return nil }
        guard session.spec.recordingFormat == .gif else { return captureURL }
        guard saveFiles else {
            try? FileManager.default.removeItem(at: captureURL)
            return nil
        }
        do {
            let asset = AVURLAsset(url: captureURL)
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else {
                try? FileManager.default.removeItem(at: captureURL)
                return nil
            }
            try await GIFExporter.export(asset: asset,
                                         timeRange: CMTimeRange(start: .zero, duration: duration),
                                         size: .original, maxPixel: 960, fps: 12,
                                         to: session.spec.fileURL)
            try? FileManager.default.removeItem(at: captureURL)
            return session.spec.fileURL
        } catch {
            Log.app.error("GIF 录制转换失败: \(error.localizedDescription, privacy: .public)")
            try? FileManager.default.removeItem(at: captureURL)
            return nil
        }
    }

    private func teardownSessions(saveFiles: Bool) async -> [(url: URL, clicks: [RecordedClick])] {
        let pending = sessions
        sessions.removeAll()
        var files: [(url: URL, clicks: [RecordedClick])] = []
        for session in pending {
            if let url = await finalizeSession(session, saveFiles: saveFiles) {
                files.append((url: url, clicks: session.recordedClicks))
            }
        }
        return files
    }

    // MARK: - 计时

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .recording else { return }
                self.tick()
                if let limit = self.automationConfiguration?.durationLimit, self.elapsed >= limit {
                    self.stop()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard state == .recording, let start = recordStart else { return }
        elapsed = max(0, (pauseStartedAt ?? ProcessInfo.processInfo.systemUptime) - start - pausedTotal)
    }

    // MARK: - 显示器热插拔（录制中被拔屏 → 优雅停止并保存该路文件）

    private func handleScreensChanged() {
        guard state == .recording else { return }
        let detached = sessions.filter { session in
            session.spec.displayID.map { CGDisplayIsActive($0) == 0 } ?? false
        }
        guard !detached.isEmpty else { return }
        // Remove ownership before the first await. Stop waits for detached writers as well.
        sessions.removeAll { session in detached.contains { $0 === session } }
        for session in detached { session.pause() }
        let previous = detachedFinalization
        detachedFinalization = Task {
            var saved = await previous?.value ?? []
            for session in detached {
                if let url = await finalizeSession(session, saveFiles: true) {
                    saved.append((url: url, clicks: session.recordedClicks))
                }
            }
            return saved
        }
        if sessions.isEmpty {
            stop()
        } else {
            banner = L("检测到显示器断开，对应录像已保存")
        }
    }

    // MARK: - 倒计时覆盖的目标屏幕

    private func countdownScreens() -> [NSScreen] {
        var screens: [NSScreen] = []
        for session in sessions {
            guard let id = session.spec.displayID,
                  let screen = NSScreen.screens.first(where: { $0.displayID == id }),
                  !screens.contains(screen) else { continue }
            screens.append(screen)
        }
        if screens.isEmpty, let main = NSScreen.main ?? NSScreen.screens.first {
            screens = [main]
        }
        return screens
    }

    // MARK: - 退出兜底

    func emergencyFinalize() {
        guard isBusy else { return }
        for session in sessions {
            _ = session.finishSyncBestEffort()
        }
    }
}
