import AppKit
import ScreenCaptureKit

/// 长截图（滚动截屏）：框选区域后边滚动边采样，由 ScrollingStitcher 做位移确认与条带拼接。
/// 固定页眉/页脚、静态侧栏由多帧投票识别；自动滚动是"小步 → 等停稳 → 提交"的闭环。
@MainActor
final class ScrollingCapture {
    static let shared = ScrollingCapture()

    private var region: RegionSelection?
    private var autoScrollTask: Task<Void, Never>?
    private var scrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var hud: ScrollingHUDWindow?
    private var preview: ScrollingPreviewWindow?
    private var capturing = false
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var pixelScale: (x: CGFloat, y: CGFloat) = (2, 2)
    private var lastPreviewTime: Date = .distantPast
    private let stitcher = ScrollingStitcher()
    private var viewportHeight = 0
    private var autoScrolling = false
    private var manualMode = false
    private var manualTrackingTask: Task<Void, Never>?
    private var manualLastScrollAt = Date.distantPast
    private var manualCandidateFrame: ScrollingFrame?
    private var manualCandidateShift = 0
    private var manualCandidateReliable = false
    private var manualPreviousCandidateShift: Int?
    private var manualStableSamples = 0

    func start(region: RegionSelection) {
        // 防重入：已有会话进行中时忽略再次进入。
        // 否则下面的覆盖赋值会让旧滚动事件 monitor / HUD 永远失去引用、无法清理。
        guard hud == nil else { return }
        self.region = region
        stitcher.reset()
        viewportHeight = 0
        let hud = ScrollingHUDWindow(onFinish: { [weak self] in self?.finish() },
                                     onCancel: { [weak self] in self?.cancel() },
                                     onToggleScroll: { [weak self] in self?.toggleAutoScroll() },
                                     onChooseAuto: { [weak self] in self?.chooseAuto() },
                                     onChooseManual: { [weak self] in self?.chooseManual() },
                                     onUndo: { [weak self] in self?.undoLastSegment() })
        hud.orderFrontRegardless()
        self.hud = hud
        let preview = ScrollingPreviewWindow(region: region)
        preview.orderFrontRegardless()
        self.preview = preview
        filter = nil
        config = nil
        exclusionComplete = false
        placeControls()
        hud.setChooseMode()
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            // Synthetic events carry our marker; a user's wheel/trackpad input pauses automation.
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.scrollMarker else { return }
            Task { @MainActor in self?.handleUserScroll(event) }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.scrollMarker {
                Task { @MainActor in self?.handleUserScroll(event) }
            }
            return event
        }
        // 预热采集配置；真正的首帧在选择滚动方式之后才拍
        Task { @MainActor in await prepareCapture() }
    }

    // MARK: - 滚动方式选择

    private func chooseAuto() {
        guard stitcher.outputHeight == 0, region != nil else { return }
        hud?.setRunningMode()
        Task { @MainActor in
            await prepareCapture()
            await captureOnce()
            startAutoScroll()
        }
    }

    private func chooseManual() {
        guard stitcher.outputHeight == 0, region != nil else { return }
        hud?.setRunningMode()
        Task { @MainActor in
            await prepareCapture()
            guard await captureOnce() else {
                hud?.setScrollState(L("无法采集当前画面"), running: false)
                return
            }
            beginManualGuidance()
        }
    }

    /// 把控制条/预览窗放到框选所在屏幕上与区域不重叠的位置。
    /// SCK 的 excludingWindows 过滤在部分系统版本上不生效，物理避开才是可靠兜底。
    private func placeControls() {
        guard let region,
              let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }) ?? NSScreen.main else { return }
        var regionRect = ScreenCoordinate.appKitLocalRect(fromSCKRect: region.sckRect, in: screen)
        regionRect.origin.x += screen.frame.minX
        regionRect.origin.y += screen.frame.minY
        let visible = screen.visibleFrame
        if let hud {
            let size = hud.frame.size
            let candidates = [
                NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 16),
                NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 16),
            ]
            hud.setFrameOrigin(candidates.first { CGRect(origin: $0, size: size).intersection(regionRect).isNull } ?? candidates[0])
        }
        if let preview {
            let size = preview.frame.size
            let candidates = [
                NSPoint(x: visible.maxX - size.width - 16, y: visible.midY - size.height / 2),
                NSPoint(x: visible.minX + 16, y: visible.midY - size.height / 2),
            ]
            preview.setFrameOrigin(candidates.first { CGRect(origin: $0, size: size).intersection(regionRect).isNull } ?? candidates[0])
        }
    }

    private static let scrollMarker: Int64 = 0x53414b555241

    private enum AutoStepOutcome {
        case committed(delta: Int)
        case noMovement
        case failed
    }

    private func startAutoScroll() {
        guard region != nil, !autoScrolling, stitcher.outputHeight > 0 else { return }
        guard PermissionCenter.accessibilityGranted() || PermissionCenter.requestAccessibility() else {
            beginManualGuidance(message: L("自动滚动需要辅助功能权限，请手动滚动"))
            PermissionCenter.openAccessibilitySettings()
            return
        }
        manualMode = false
        manualTrackingTask?.cancel()
        manualTrackingTask = nil
        autoScrolling = true
        hud?.setRunningMode()
        hud?.setScrollState(L("自动滚动中"), running: true)
        autoScrollTask = Task { @MainActor [weak self] in
            var idleSteps = 0
            var committedSteps = 0
            // 用保守的初始步长，再根据实际位移校准到约 22% 视口，避免滚动过快。
            var lineStep = 2
            while let self, self.autoScrolling, !Task.isCancelled {
                let viewport = max(self.viewportHeight, 100)
                let targetDelta = max(24, Int(Double(viewport) * 0.22))
                let lines = max(1, min(6, lineStep))
                self.postScroll(lines: lines)
                let outcome = await self.waitForAutoStep()
                guard self.autoScrolling, !Task.isCancelled else { return }
                switch outcome {
                case .committed(let delta):
                    idleSteps = 0
                    committedSteps += 1
                    let ideal = Double(lines) * Double(targetDelta) / Double(max(delta, 1))
                    lineStep = max(1, min(6, Int(ideal.rounded())))
                    // 每步提交后留一点间隔，避免连续滚轮事件叠加成飞速滚动
                    try? await Task.sleep(for: .milliseconds(160))
                case .noMovement:
                    idleSteps += 1
                    if idleSteps >= 2 {
                        if committedSteps == 0 {
                            // 一次都没滚动：选区不可滚动或事件未命中，交给用户手动滚
                            self.stopAutoScroll(message: L("自动滚动没有生效，已切换手动滚动"),
                                                continueManually: true)
                        } else {
                            self.stopAutoScroll(continueManually: false)
                            self.finish()
                        }
                        return
                    }
                    // 可能是到底，也可能是这一步没生效；加大一点步长再试一次
                    lineStep = min(6, lines + 1)
                    try? await Task.sleep(for: .milliseconds(200))
                case .failed:
                    // 滚动过头或无法可靠重叠时不盲目继续滚，交给手动模式兜底
                    self.stopAutoScroll(message: L("自动滚动未能确认重叠，已切换手动滚动"),
                                        continueManually: true)
                    return
                }
            }
        }
    }

    /// 等待一次自动滚动完全停稳：连续匹配到相同位移后再等一小段确认，才提交这一帧。
    private func waitForAutoStep() async -> AutoStepOutcome {
        let deadline = Date().addingTimeInterval(1.8)
        var stableDelta: Int?
        var lastProbe: ScrollingMatchResult?
        var lastSample: ScrollingFrame?
        while Date() < deadline, autoScrolling, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(60))
            guard let frame = await captureCurrentFrame() else { continue }
            let sample = ScrollingFrame(image: frame)
            let probe = stitcher.match(sample)
            lastProbe = probe
            lastSample = sample
            guard probe.confident, probe.delta >= 6 else {
                stableDelta = nil
                continue
            }
            if let previous = stableDelta, abs(previous - probe.delta) <= 4 {
                // 隔一小段再抓一帧确认画面真的停住，避免滚动动画中途提前提交
                try? await Task.sleep(for: .milliseconds(110))
                guard autoScrolling, !Task.isCancelled else { return .failed }
                guard let confirm = await captureCurrentFrame() else {
                    stableDelta = nil
                    continue
                }
                let confirmSample = ScrollingFrame(image: confirm)
                let verify = stitcher.match(confirmSample)
                lastProbe = verify
                lastSample = confirmSample
                guard verify.confident, abs(verify.delta - probe.delta) <= 3 else {
                    stableDelta = verify.confident ? verify.delta : nil
                    continue
                }
                if append(confirmSample, expectedDelta: verify.delta) {
                    return .committed(delta: verify.delta)
                }
                return .failed
            }
            stableDelta = probe.delta
        }
        if lastProbe?.reason == "no-movement" { return .noMovement }
        if let lastSample, stitcher.isUnchanged(lastSample) { return .noMovement }
        return .failed
    }

    private func postScroll(lines: Int) {
        guard let region, let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }),
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                  wheel1: -Int32(lines), wheel2: 0, wheel3: 0) else { return }
        let frame = ScreenCoordinate.cgFrame(of: screen)
        event.location = CGPoint(x: frame.minX + region.sckRect.midX,
                                 y: frame.minY + region.sckRect.midY)
        event.setIntegerValueField(.eventSourceUserData, value: Self.scrollMarker)
        event.post(tap: .cghidEventTap)
    }

    private func toggleAutoScroll() {
        if autoScrolling { stopAutoScroll() } else { startAutoScroll() }
    }

    private func stopAutoScroll(message: String? = nil, continueManually: Bool = true) {
        guard autoScrolling else { return }
        autoScrolling = false
        autoScrollTask?.cancel()
        autoScrollTask = nil
        if continueManually {
            beginManualGuidance(message: message ?? L("已暂停自动滚动，请手动滚动"))
        }
    }

    /// 手动模式：正常向下滚动即可，停稳后自动确认重叠并拼接，不再要求滚到某个区间。
    private func beginManualGuidance(message: String? = nil) {
        manualMode = true
        manualTrackingTask?.cancel()
        manualTrackingTask = nil
        resetManualCandidate()
        hud?.setManualMode()
        if let message { hud?.setManualStatus(message) }
    }

    private func resetManualCandidate() {
        manualCandidateFrame = nil
        manualCandidateShift = 0
        manualCandidateReliable = false
        manualPreviousCandidateShift = nil
        manualStableSamples = 0
    }

    private func handleUserScroll(_ event: NSEvent) {
        if autoScrolling {
            stopAutoScroll()
            return
        }
        guard manualMode else { return }
        guard abs(event.scrollingDeltaY) > 0.01 else { return }
        manualLastScrollAt = Date()
        hud?.setManualStatus(L("检测到滚动，请停下"))
        guard manualTrackingTask == nil else { return }
        manualTrackingTask = Task { @MainActor [weak self] in
            await self?.trackManualScroll()
        }
    }

    private func trackManualScroll() async {
        defer { manualTrackingTask = nil }
        try? await Task.sleep(for: .milliseconds(100))
        while manualMode && !Task.isCancelled {
            if let frame = await captureCurrentFrame() {
                updateManualCandidate(frame)
            }
            let quietFor = Date().timeIntervalSince(manualLastScrollAt)
            if quietFor >= 0.3 {
                let settleStartedAt = manualLastScrollAt
                hud?.setManualStatus(L("正在等待页面稳定"))
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(95))
                    guard manualMode, !Task.isCancelled else { return }
                    if let frame = await captureCurrentFrame() {
                        updateManualCandidate(frame)
                    }
                    if manualCandidateReliable && manualStableSamples >= 2 { break }
                }
                // 稳定窗口内又出现新的滚动手势时，继续跟踪新位置
                guard manualLastScrollAt == settleStartedAt else { continue }
                commitManualCandidateIfReady()
                return
            }
            try? await Task.sleep(for: .milliseconds(110))
        }
    }

    private func updateManualCandidate(_ frame: CGImage) {
        guard stitcher.outputHeight > 0 else { return }
        let sample = ScrollingFrame(image: frame)
        let result = stitcher.match(sample)
        let shift = result.delta
        manualCandidateShift = shift
        manualCandidateReliable = result.confident && shift >= 3
        manualCandidateFrame = manualCandidateReliable ? sample : nil
        if manualCandidateReliable {
            if let previous = manualPreviousCandidateShift, abs(previous - shift) <= 4 {
                manualStableSamples += 1
            } else {
                manualStableSamples = 1
            }
            manualPreviousCandidateShift = shift
        } else {
            manualStableSamples = 0
            manualPreviousCandidateShift = nil
        }
    }

    private func commitManualCandidateIfReady() {
        guard manualCandidateReliable,
              manualStableSamples >= 2,
              let frame = manualCandidateFrame,
              manualCandidateShift >= 3 else {
            if manualCandidateShift > 0 {
                hud?.setManualStatus(L("未找到可靠重叠，请向上回滚一点再试"))
            } else {
                hud?.setManualStatus(L("继续滚动，停下后自动拼接"))
            }
            return
        }
        guard append(frame, expectedDelta: manualCandidateShift) else {
            hud?.setManualStatus(L("滚动过多或重叠不足，请向上回滚一点"))
            return
        }
        resetManualCandidate()
        hud?.setManualStatus(L("已拼接，继续向下滚动"))
    }

    private func captureCurrentFrame() async -> CGImage? {
        guard !capturing, let region else { return nil }
        capturing = true
        defer { capturing = false }
        guard #available(macOS 14.0, *), let filter, let config else { return nil }
        guard let full = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        let scale = pixelScale
        let rect = CGRect(x: region.sckRect.minX * scale.x, y: region.sckRect.minY * scale.y,
                          width: region.sckRect.width * scale.x, height: region.sckRect.height * scale.y).integral
        return full.cropping(to: rect) ?? full
    }

    /// 只构建一次过滤器/配置，之后每帧直接重采样，更跟手也更稳。
    /// 注意：SCShareableContent 的窗口列表会滞后于刚 orderFront 的控制窗——
    /// 若在注册完成前建过滤器，排除列表为空，状态条/预览就会被截进长图
    /// （且过滤器被缓存后永不重建）。因此重试到两个窗口都出现在列表里再缓存。
    private var exclusionComplete = false

    private func prepareCapture() async {
        guard #available(macOS 14.0, *), let region else { return }
        guard filter == nil || !exclusionComplete else { return }
        for _ in 0..<8 {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == region.displayID }) else { return }
            let controlIDs = Set([hud?.windowNumber, preview?.windowNumber].compactMap { $0 })
            let controls = content.windows.filter { controlIDs.contains(Int($0.windowID)) }
            if controls.count == controlIDs.count {
                // Keep these controls visible to remote viewers, but out of the long
                // screenshot itself so they cannot be stitched back into the page.
                let newFilter = SCContentFilter(display: display, excludingWindows: controls)
                // SCK 配置要真实像素、裁剪要真实缩放；CGDisplayPixelsWide 返回逻辑点，不能用
                let pixels = DisplayPixelMetrics.size(region.displayID)
                let (scaleX, scaleY) = DisplayPixelMetrics.scale(region.displayID)
                let newConfig = SCStreamConfiguration()
                newConfig.width = pixels.width
                newConfig.height = pixels.height
                newConfig.showsCursor = false
                newConfig.captureResolution = .best
                filter = newFilter
                config = newConfig
                pixelScale = (scaleX, scaleY)
                exclusionComplete = true
                Log.capture.info("长截图过滤器就绪，排除控制窗 \(controls.count) 个")
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        Log.capture.error("长截图过滤器未等到控制窗注册，排除列表可能不完整")
    }

    @discardableResult
    private func captureOnce() async -> Bool {
        guard let frame = await captureCurrentFrame() else { return false }
        return append(frame)
    }

    @discardableResult
    private func append(_ frame: CGImage, expectedDelta: Int? = nil) -> Bool {
        append(ScrollingFrame(image: frame), expectedDelta: expectedDelta)
    }

    @discardableResult
    private func append(_ frame: ScrollingFrame, expectedDelta: Int? = nil) -> Bool {
        viewportHeight = frame.height
        let outcome = stitcher.append(frame, expectedDelta: expectedDelta)
        switch outcome {
        case .initialized, .appended:
            updateHUD()
            return true
        case .ignoredNoMovement, .alignmentFailed, .heightLimit:
            return false
        }
    }

    private func updateHUD() {
        hud?.setHeight(stitcher.outputHeight)
        // 预览节流，避免长图越拼越大时合成开销拖慢采集
        let now = Date()
        guard now.timeIntervalSince(lastPreviewTime) > 1.2 else { return }
        lastPreviewTime = now
        if let composed = stitcher.previewImage(maxPixelWidth: 240) { preview?.update(image: composed) }
    }

    private func finish() {
        stopAutoScroll(continueManually: false)
        manualMode = false
        manualTrackingTask?.cancel()
        manualTrackingTask = nil
        removeScrollMonitor()
        hud?.orderOut(nil)
        hud = nil
        preview?.orderOut(nil)
        preview = nil
        guard let composed = compose() else { cancel(); return }
        let name = FileName.make(ext: "png")
        AnnotationEditorController.shared.open(image: composed, suggestedName: name, source: .newCapture)
        region = nil
    }

    private func cancel() {
        stopAutoScroll(continueManually: false)
        manualMode = false
        manualTrackingTask?.cancel()
        manualTrackingTask = nil
        removeScrollMonitor()
        hud?.orderOut(nil)
        hud = nil
        preview?.orderOut(nil)
        preview = nil
        stitcher.reset()
        region = nil
    }

    private func undoLastSegment() {
        guard !autoScrolling else { return }
        guard stitcher.undo() else {
            hud?.setManualStatus(L("还没有可撤销的段落"))
            return
        }
        resetManualCandidate()
        updateHUD()
        if manualMode {
            hud?.setManualStatus(L("已撤销上一段，请继续向下滚动"))
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        scrollMonitor = nil
        localScrollMonitor = nil
    }

    private func compose() -> CGImage? {
        stitcher.mergedImage()
    }
}
