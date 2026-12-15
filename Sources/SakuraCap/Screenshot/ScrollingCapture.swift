// Derived from Rockshot (BSD-3-Clause), see ThirdParty/rockshot/LICENSE.
// [INPUT]: 依赖 ScreenCaptureKit、ScrollingCaptureFrameSource（实时帧流）、
//          ScrollingCaptureStitcher / AutoScrollController / CommitScheduler / FrameRing。
// [OUTPUT]: 提供 ScrollingCapture：手动滚动持续提交、自动滚动小步闭环、实时预览与收尾合成。
// [POS]: 长截图会话编排：选区帧流 → 帧环 → 提交队列 → 拼接器（对齐 Rockshot 架构）。
import AppKit
import ApplicationServices
import CoreMedia
import ScreenCaptureKit

@MainActor
final class ScrollingCapture {
    static let shared = ScrollingCapture()

    private let maxOutputHeight = 32_768
    private let liveRefreshIntervalNanoseconds: UInt64 = 16_000_000
    private let defaultMinimumRefreshSpacing: TimeInterval = 0.035
    private let fastMinimumRefreshSpacing: TimeInterval = 0.025
    private let defaultScrollSettleDelay: TimeInterval = 0.05
    private let fastScrollSettleDelay: TimeInterval = 0.03
    /// 最后一次滚轮后继续排空惯性帧的时间（与 Rockshot 相同的 620ms）。
    private let scrollIdleTimeout: TimeInterval = 0.62
    private let defaultMinimumPendingScrollPoints: CGFloat = 10
    private let fastMinimumPendingScrollPoints: CGFloat = 8
    private let defaultForcedRefreshScrollPoints: CGFloat = 42
    private let fastForcedRefreshScrollPoints: CGFloat = 28
    private let scrollHitSlop: CGFloat = 32
    private static let scrollMarker: Int64 = 0x53414b555241

    private var region: RegionSelection?
    private var regionAppKitRect: CGRect = .zero
    private var scrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var hud: ScrollingHUDWindow?
    private var preview: ScrollingPreviewWindow?
    private var filter: SCContentFilter?
    private var config: SCStreamConfiguration?
    private var pixelScale: CGFloat = 1
    private var outputPixelSize = CGSize.zero
    private var exclusionComplete = false
    private var isCapturing = false
    private var isFinishRequested = false
    private var isManualMode = false
    private var generation = 0

    private var stitcher: ScrollingCaptureStitcher?
    private let processingQueue = DispatchQueue(
        label: "com.sakuracap.scrolling-capture.processing",
        qos: .userInitiated
    )
    private let liveFrameRing = ScrollingCaptureFrameRing(capacity: 18)
    private var liveFrameSource: ScrollingCaptureFrameSource?
    private var commitScheduler: ScrollingCaptureCommitScheduler?
    private var isRefreshingPreview = false
    private var lastRefreshTime: TimeInterval?
    private var lastPreviewUpdate = Date.distantPast
    private var pendingRefreshTask: Task<Void, Never>?

    private let autoScrollController = ScrollingCaptureAutoScrollController()
    private var autoScrollTask: Task<Void, Never>?
    private var autoScrollTaskID: UUID?
    private var settledAutoScrollFrame: ScrollingCaptureFrame?
    private var settledAutoScrollStill: CGImage?
    private var autoPreviousMouseLocation: CGPoint?
    private var autoWarpedMouseLocation: CGPoint?
    private var autoPreviousFrontmostApp: NSRunningApplication?

    private var pendingScrollDistancePoints: CGFloat = 0
    private var pendingScrollDirection: Int?
    private var pendingMixedDirections = false
    private var lockedScrollDirection: Int?
    private var lastScrollEventTime: TimeInterval?
    private var lastAcceptedDeltaPixels: Int?
    private var hasUnalignedTail = false
    private var unlockedManualTravelPixels = 0
    private var lastScheduledCommitSequenceNumber = 0
    private var lastScheduledCommitUpdate: ScrollingCaptureStitchUpdate?

    private struct CommitFrame {
        let image: CGImage
        let sequenceNumber: Int?
    }

    private struct StitchResult {
        let stitcher: ScrollingCaptureStitcher
        let update: ScrollingCaptureStitchUpdate?
        let preview: CGImage?
        let acceptedIndex: Int?
    }

    // MARK: - 会话生命周期

    func start(region: RegionSelection) {
        guard hud == nil else { return }
        self.region = region
        generation += 1
        resetSessionState()
        pixelScale = max(DisplayPixelMetrics.scale(region.displayID).x, 1)
        updateRegionAppKitRect(region)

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
        commitScheduler = makeCommitScheduler()
        installScrollMonitors()

        Task { @MainActor [weak self] in
            await self?.prepareCapture()
            await self?.startLiveStreamIfPossible()
        }
    }

    private func resetSessionState() {
        isCapturing = false
        isFinishRequested = false
        isManualMode = false
        stitcher = nil
        liveFrameRing.reset()
        isRefreshingPreview = false
        lastRefreshTime = nil
        lastPreviewUpdate = .distantPast
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollTaskID = nil
        settledAutoScrollFrame = nil
        settledAutoScrollStill = nil
        pendingScrollDistancePoints = 0
        pendingScrollDirection = nil
        pendingMixedDirections = false
        lockedScrollDirection = nil
        lastScrollEventTime = nil
        lastAcceptedDeltaPixels = nil
        hasUnalignedTail = false
        unlockedManualTravelPixels = 0
        lastScheduledCommitSequenceNumber = 0
        lastScheduledCommitUpdate = nil
    }

    private func updateRegionAppKitRect(_ region: RegionSelection) {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID }) ?? NSScreen.main else {
            regionAppKitRect = .zero
            return
        }
        var rect = ScreenCoordinate.appKitLocalRect(fromSCKRect: region.sckRect, in: screen)
        rect.origin.x += screen.frame.minX
        rect.origin.y += screen.frame.minY
        regionAppKitRect = rect
    }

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

    // MARK: - 采集准备与帧流

    /// 只构建一次过滤器/配置，之后由 SCStream 按 60fps 输出区域帧。
    private func prepareCapture() async {
        guard #available(macOS 14.0, *), let region else { return }
        guard filter == nil || !exclusionComplete else { return }
        for _ in 0..<8 {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == region.displayID }) else { return }
            let controlIDs = Set([hud?.windowNumber, preview?.windowNumber].compactMap { $0 })
            // 控制条/预览窗已设 sharingType = .none，系统本来就不会采集它们；
            // 仍在列表里的再额外从 filter 排除，名单延迟也不会漏进长图。
            let controls = content.windows.filter { controlIDs.contains(Int($0.windowID)) }
            let (scaleX, scaleY) = DisplayPixelMetrics.scale(region.displayID)
            pixelScale = max(scaleX, 1)
            let newFilter = SCContentFilter(display: display, excludingWindows: controls)
            let newConfig = SCStreamConfiguration()
            newConfig.sourceRect = region.sckRect
            let targetWidth = max(1, Int((region.sckRect.width * scaleX).rounded()))
            let targetHeight = max(1, Int((region.sckRect.height * scaleY).rounded()))
            newConfig.width = targetWidth
            newConfig.height = targetHeight
            newConfig.pixelFormat = kCVPixelFormatType_32BGRA
            newConfig.showsCursor = false
            newConfig.queueDepth = 3
            newConfig.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            if #available(macOS 14.2, *) {
                newConfig.captureResolution = .best
            }
            filter = newFilter
            config = newConfig
            outputPixelSize = CGSize(width: targetWidth, height: targetHeight)
            exclusionComplete = true
            Log.capture.info("长截图过滤器就绪，额外排除控制窗 \(controls.count) 个")
            return
        }
        Log.capture.error("长截图过滤器准备失败")
    }

    private func makeStreamConfiguration() -> SCStreamConfiguration? {
        guard let config else { return nil }
        let streamConfig = SCStreamConfiguration()
        streamConfig.sourceRect = config.sourceRect
        streamConfig.width = config.width
        streamConfig.height = config.height
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.showsCursor = false
        streamConfig.queueDepth = 3
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        if #available(macOS 14.2, *) {
            streamConfig.captureResolution = .best
        }
        return streamConfig
    }

    private func startLiveStreamIfPossible() async {
        guard hud != nil, liveFrameSource == nil, let filter, let streamConfig = makeStreamConfiguration() else { return }
        let source = ScrollingCaptureFrameSource()
        liveFrameSource = source
        do {
            try await source.start(
                filter: filter,
                configuration: streamConfig,
                frameHandler: { [weak self] frame in self?.publishLiveFrame(frame) },
                failureHandler: { [weak self] error in self?.handleLiveStreamFailure(error) }
            )
            Log.capture.info("长截图实时帧流已启动")
        } catch {
            liveFrameSource = nil
            Log.capture.error("长截图实时帧流启动失败：\(error.localizedDescription)")
        }
    }

    private func stopLiveStream() {
        liveFrameSource?.stop()
        liveFrameSource = nil
        liveFrameRing.reset()
    }

    private func publishLiveFrame(_ frame: ScrollingCaptureFrame) {
        guard hud != nil else { return }
        liveFrameRing.append(frame)
    }

    private func handleLiveStreamFailure(_ error: String) {
        liveFrameSource = nil
        Log.capture.error("长截图实时帧流中断：\(error)")
    }

    private func captureStillFrame() async -> CGImage? {
        guard #available(macOS 14.0, *), let filter, let region else { return nil }
        let (scaleX, scaleY) = DisplayPixelMetrics.scale(region.displayID)
        let pixels = DisplayPixelMetrics.size(region.displayID)
        let stillConfig = SCStreamConfiguration()
        stillConfig.width = max(1, pixels.width)
        stillConfig.height = max(1, pixels.height)
        stillConfig.showsCursor = false
        stillConfig.pixelFormat = kCVPixelFormatType_32BGRA
        if #available(macOS 14.2, *) {
            stillConfig.captureResolution = .best
        }
        guard let captured = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: stillConfig) else { return nil }
        let rect = CGRect(x: region.sckRect.minX * scaleX, y: region.sckRect.minY * scaleY,
                          width: region.sckRect.width * scaleX, height: region.sckRect.height * scaleY).integral
        return captured.cropping(to: rect) ?? captured
    }

    // MARK: - 手动 / 自动模式入口

    private func chooseAuto() {
        guard !isCapturing, hud != nil else { return }
        hud?.setRunningMode()
        Task { @MainActor [weak self] in
            guard let self, await self.beginCapture() else { return }
            self.isManualMode = false
            self.startAutoScrolling()
        }
    }

    private func chooseManual() {
        guard !isCapturing, hud != nil else { return }
        hud?.setRunningMode()
        Task { @MainActor [weak self] in
            guard let self, await self.beginCapture() else { return }
            self.isManualMode = true
            self.hud?.setManualMode()
        }
    }

    /// 锁定首帧并进入采集状态；之后手动滚动会持续触发提交，不必等用户停手。
    private func beginCapture() async -> Bool {
        guard hud != nil else { return false }
        await prepareCapture()
        await startLiveStreamIfPossible()
        isCapturing = true
        generation += 1
        autoScrollController.start(generation: generation)
        let update = await refreshPreview(reason: "Initial frame captured")
        guard let update, update.outcome.isInitialized else {
            isCapturing = false
            hud?.setScrollState(L("无法采集当前画面"), running: false)
            return false
        }
        return true
    }

    private func installScrollMonitors() {
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.scrollMarker else { return }
            Task { @MainActor in self?.handleScrollEvent(event) }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.scrollMarker {
                Task { @MainActor in self?.handleScrollEvent(event) }
            }
            return event
        }
    }

    private func removeScrollMonitors() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        scrollMonitor = nil
        localScrollMonitor = nil
    }

    // MARK: - 手动滚动：持续提交

    private func handleScrollEvent(_ event: NSEvent) {
        guard isCapturing, !isFinishRequested else { return }
        guard abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return }
        guard regionAppKitRect.insetBy(dx: -scrollHitSlop, dy: -scrollHitSlop).contains(NSEvent.mouseLocation) else {
            return
        }
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 18
        let deltaY = CGFloat(event.scrollingDeltaY) * multiplier
        guard abs(deltaY) > 0.5 else { return }

        // 自动滚动期间忽略滚轮事件（包括合成事件）：暂停请点 HUD 的暂停按钮
        if autoScrollController.isDriving || autoScrollController.suppressesManualCommitLoop {
            return
        }

        let direction = deltaY > 0 ? 1 : -1
        if let lockedScrollDirection, direction != lockedScrollDirection {
            if hasUnalignedTail {
                lastScrollEventTime = ProcessInfo.processInfo.systemUptime
                pendingScrollDistancePoints = 0
                pendingScrollDirection = nil
                pendingMixedDirections = false
                startLiveRefreshLoopIfNeeded()
                return
            }
            pendingScrollDistancePoints = 0
            pendingScrollDirection = nil
            pendingMixedDirections = false
            hud?.setManualStatus(L("请保持同一方向滚动"))
            return
        }

        if let pendingScrollDirection, pendingScrollDirection != direction {
            pendingMixedDirections = true
        } else {
            pendingScrollDirection = direction
        }
        pendingScrollDistancePoints += deltaY
        lastScrollEventTime = ProcessInfo.processInfo.systemUptime
        if isManualMode {
            hud?.setManualStatus(L("滚动中，自动拼接"))
        }
        if autoScrollController.suppressesManualCommitLoop { return }
        startLiveRefreshLoopIfNeeded()
    }

    private func startLiveRefreshLoopIfNeeded() {
        guard pendingRefreshTask == nil else { return }
        pendingRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingRefreshTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: self.liveRefreshIntervalNanoseconds)
                if Task.isCancelled { return }
                guard self.isCapturing, !self.isFinishRequested else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let idleDuration = self.lastScrollEventTime.map { now - $0 } ?? .greatestFiniteMagnitude
                let pendingDistance = abs(self.pendingScrollDistancePoints)
                let hasPendingMotion = pendingDistance > 2
                let hasEnoughSettledMotion = pendingDistance >= self.minimumPendingScrollPoints()
                    && idleDuration >= self.scrollSettleDelay()
                let shouldRefresh = hasPendingMotion
                    && (hasEnoughSettledMotion || pendingDistance >= self.forcedRefreshScrollPoints())
                    && self.canStartRefresh(at: now)
                let hasUnseenFrame = self.liveFrameRing.latestFrame(
                    after: self.liveFrameRing.lastInspectedSequenceNumber
                ) != nil
                let canDrain = hasUnseenFrame && self.canStartRefresh(at: now)
                    && idleDuration >= self.scrollSettleDelay()
                if shouldRefresh || canDrain {
                    self.scheduleCommitRefresh(reason: "Live stitched preview")
                    if idleDuration >= self.scrollIdleTimeout { return }
                    continue
                }
                if idleDuration >= self.scrollIdleTimeout {
                    if hasPendingMotion && self.canStartRefresh(at: now) {
                        self.scheduleCommitRefresh(reason: "Latest visible frame")
                    }
                    return
                }
            }
        }
    }

    private func canStartRefresh(at now: TimeInterval) -> Bool {
        guard !isRefreshingPreview, !(commitScheduler?.hasPendingWork ?? false) else { return false }
        if liveFrameRing.latest != nil,
           abs(pendingScrollDistancePoints) >= (region?.sckRect.height ?? 500) * 0.22 {
            return true
        }
        guard let lastRefreshTime else { return true }
        return now - lastRefreshTime >= minimumRefreshSpacing()
    }

    private func minimumRefreshSpacing() -> TimeInterval {
        lastAcceptedDeltaPixels == nil ? defaultMinimumRefreshSpacing : fastMinimumRefreshSpacing
    }

    private func scrollSettleDelay() -> TimeInterval {
        lastAcceptedDeltaPixels == nil ? defaultScrollSettleDelay : fastScrollSettleDelay
    }

    private func minimumPendingScrollPoints() -> CGFloat {
        lastAcceptedDeltaPixels == nil ? defaultMinimumPendingScrollPoints : fastMinimumPendingScrollPoints
    }

    private func forcedRefreshScrollPoints() -> CGFloat {
        guard let lastAcceptedDeltaPixels, lastAcceptedDeltaPixels > 0 else {
            return defaultForcedRefreshScrollPoints
        }
        let estimatedPoints = CGFloat(lastAcceptedDeltaPixels) / max(pixelScale, 1)
        let adaptivePoints = estimatedPoints * 0.42
        return min(defaultForcedRefreshScrollPoints, max(fastForcedRefreshScrollPoints, adaptivePoints))
    }

    private func makeCommitScheduler() -> ScrollingCaptureCommitScheduler {
        ScrollingCaptureCommitScheduler(operation: { [weak self] request in
            guard let self else { return }
            let update = await self.refreshPreview(
                reason: request.reason,
                expectedSignedDeltaPixelsOverride: request.expectedSignedDeltaPixels
            )
            self.lastScheduledCommitSequenceNumber = request.sequenceNumber
            self.lastScheduledCommitUpdate = update
        })
    }

    private func scheduleCommitRefresh(reason: String) {
        _ = commitScheduler?.schedule(reason: reason, expectedSignedDeltaPixels: nil)
    }

    private func scheduleCommitRefreshAndWait(
        reason: String,
        expectedSignedDeltaPixelsOverride: Int? = nil
    ) async -> ScrollingCaptureStitchUpdate? {
        guard let scheduler = commitScheduler else { return nil }
        let request = scheduler.schedule(reason: reason, expectedSignedDeltaPixels: expectedSignedDeltaPixelsOverride)
        await waitForPendingPreviewRefresh()
        return lastScheduledCommitSequenceNumber >= request.sequenceNumber ? lastScheduledCommitUpdate : nil
    }

    private func waitForPendingPreviewRefresh() async {
        await commitScheduler?.waitForIdle()
        while isRefreshingPreview {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - 帧选择与拼接提交

    private func selectCommitFrame(finalizing: Bool) async -> CommitFrame? {
        if !finalizing {
            if autoScrollController.activeStep != nil {
                if let frame = settledAutoScrollFrame,
                   autoScrollController.isFrameEligible(capturedAt: frame.capturedAt, generation: generation) {
                    return CommitFrame(image: frame.image, sequenceNumber: frame.sequenceNumber)
                }
                if let still = settledAutoScrollStill {
                    return CommitFrame(image: still, sequenceNumber: nil)
                }
            } else if stitcher == nil {
                if let frame = liveFrameRing.frames.first {
                    return CommitFrame(image: frame.image, sequenceNumber: frame.sequenceNumber)
                }
            } else if let frame = liveFrameRing.latestFrame(
                after: liveFrameRing.lastInspectedSequenceNumber ?? liveFrameRing.lastCommittedSequenceNumber
            ) {
                return CommitFrame(image: frame.image, sequenceNumber: frame.sequenceNumber)
            }
        }
        if let still = await captureStillFrame() {
            return CommitFrame(image: still, sequenceNumber: nil)
        }
        return nil
    }

    @discardableResult
    private func refreshPreview(
        reason: String,
        expectedSignedDeltaPixelsOverride: Int? = nil,
        finalizing: Bool = false
    ) async -> ScrollingCaptureStitchUpdate? {
        guard hud != nil, isCapturing || finalizing else { return nil }
        guard !isRefreshingPreview else { return nil }
        isRefreshingPreview = true
        defer {
            isRefreshingPreview = false
            lastRefreshTime = ProcessInfo.processInfo.systemUptime
        }

        let expectedSignedDeltaPixels: Int?
        let batchScrollDirection = pendingScrollDirection
        let hadMixedDirections = pendingMixedDirections
        if let expectedSignedDeltaPixelsOverride {
            expectedSignedDeltaPixels = expectedSignedDeltaPixelsOverride
        } else if abs(pendingScrollDistancePoints) > 2 {
            expectedSignedDeltaPixels = Int(round(pendingScrollDistancePoints * pixelScale))
        } else {
            expectedSignedDeltaPixels = nil
        }
        pendingScrollDistancePoints = 0
        pendingScrollDirection = nil
        pendingMixedDirections = false

        if hadMixedDirections {
            if isManualMode && !finalizing {
                hud?.setManualStatus(L("请保持同一方向滚动"))
            }
            return nil
        }

        let isManual = autoScrollController.activeStep == nil
        guard let commit = await selectCommitFrame(finalizing: finalizing) else {
            if !finalizing {
                hud?.setScrollState(L("无法采集当前画面"), running: false)
            }
            return nil
        }

        let bridgeFrames: [ScrollingCaptureFrame]
        if isManual && stitcher != nil {
            bridgeFrames = liveFrameRing.inspect(through: commit.sequenceNumber)
        } else {
            if isManual { _ = liveFrameRing.inspect(through: commit.sequenceNumber) }
            bridgeFrames = []
        }
        let matchingFrames = bridgeFrames.map(\.image)
        let settled = finalizing || (lastScrollEventTime.map {
            ProcessInfo.processInfo.systemUptime - $0 > 0.12
        } ?? false)
        let isAutoStep = autoScrollController.activeStep != nil
        let allowsSettledPartialStep = isAutoStep && (settledAutoScrollFrame != nil || settledAutoScrollStill != nil)
        let requiresExpectedTravel = isAutoStep && unlockedManualTravelPixels != 0
        let currentStitcher = stitcher
        let maxHeight = maxOutputHeight

        let result: StitchResult = await withCheckedContinuation { continuation in
            processingQueue.async {
                if let currentStitcher {
                    var update: ScrollingCaptureStitchUpdate?
                    var accepted: Int?
                    if isManual {
                        (update, accepted) = currentStitcher.appendBurst(
                            matchingFrames + [commit.image],
                            maxOutputHeight: maxHeight,
                            expectedSignedDeltaPixels: expectedSignedDeltaPixels,
                            renderMergedImage: false,
                            settled: settled
                        )
                    } else {
                        update = currentStitcher.append(
                            commit.image,
                            maxOutputHeight: maxHeight,
                            expectedSignedDeltaPixels: expectedSignedDeltaPixels,
                            renderMergedImage: false,
                            allowsSettledPartialStep: allowsSettledPartialStep,
                            requiresExpectedTravel: requiresExpectedTravel
                        )
                    }
                    let previewImage = currentStitcher.previewImage(maxPixelWidth: 240, maxPixelHeight: 1200)
                    continuation.resume(returning: StitchResult(
                        stitcher: currentStitcher, update: update,
                        preview: previewImage, acceptedIndex: accepted
                    ))
                } else {
                    let newStitcher = ScrollingCaptureStitcher()
                    let update = newStitcher.start(with: commit.image)
                    let previewImage = newStitcher.previewImage(maxPixelWidth: 240, maxPixelHeight: 1200)
                    continuation.resume(returning: StitchResult(
                        stitcher: newStitcher, update: update,
                        preview: previewImage, acceptedIndex: nil
                    ))
                }
            }
        }
        stitcher = result.stitcher
        guard let update = result.update else { return nil }

        switch update.outcome {
        case .initialized, .appended, .reachedHeightLimit:
            if let acceptedIndex = result.acceptedIndex, bridgeFrames.indices.contains(acceptedIndex) {
                liveFrameRing.markCommitted(sequenceNumber: bridgeFrames[acceptedIndex].sequenceNumber)
            } else {
                liveFrameRing.markCommitted(sequenceNumber: commit.sequenceNumber)
            }
        case .ignoredNoMovement, .ignoredAlignmentFailed:
            break
        }
        hasUnalignedTail = isManual && update.hasUnalignedTail

        if let previewImage = result.preview,
           finalizing || Date().timeIntervalSince(lastPreviewUpdate) >= 0.08 {
            lastPreviewUpdate = Date()
            preview?.update(image: previewImage)
        }
        hud?.setHeight(update.outputHeight)

        switch update.outcome {
        case .initialized:
            lastAcceptedDeltaPixels = nil
            if isManualMode && !finalizing {
                hud?.setManualStatus(L("滚动即可，自动拼接"))
            }
        case .appended(let deltaY):
            lastAcceptedDeltaPixels = deltaY
            if lockedScrollDirection == nil, update.mergeDirection != .unresolved,
               let batchScrollDirection {
                lockedScrollDirection = batchScrollDirection
            }
            if isManualMode && !finalizing {
                hud?.setManualStatus(L("已拼接，继续向下滚动"))
            } else if !finalizing {
                hud?.setScrollState(L("自动滚动中"), running: true)
            }
        case .ignoredNoMovement:
            if isManualMode && !finalizing && update.likelyReachedBoundary {
                hud?.setManualStatus(L("没有检测到新内容，可继续或点完成"))
            }
        case .ignoredAlignmentFailed:
            if isManualMode && !finalizing {
                hud?.setManualStatus(L("未找到可靠重叠，请向上回滚一点再试"))
            }
        case .reachedHeightLimit:
            if !finalizing {
                hud?.setScrollState(L("已达到最大高度，请点击完成"), running: false)
            }
        }

        if finalizing { return update }
        return update
    }

    private func advancedCapture(_ update: ScrollingCaptureStitchUpdate?) -> Bool {
        guard let update else { return false }
        switch update.outcome {
        case .initialized, .appended, .reachedHeightLimit: return true
        case .ignoredNoMovement, .ignoredAlignmentFailed: return false
        }
    }

    // MARK: - 自动滚动闭环（对齐 Rockshot）

    private func requestAccessibilityPermissionForAutoScrollIfNeeded() -> Bool {
        if PermissionCenter.accessibilityGranted() || AXIsProcessTrusted() { return true }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        return false
    }

    private func startAutoScrolling() {
        guard isCapturing, !isFinishRequested, stitcher != nil, autoScrollTask == nil else { return }
        guard requestAccessibilityPermissionForAutoScrollIfNeeded() else {
            hud?.setScrollState(L("自动滚动需要辅助功能权限，请手动滚动"), running: false)
            isManualMode = true
            hud?.setManualMode()
            hud?.setManualStatus(L("自动滚动需要辅助功能权限，请手动滚动"))
            return
        }
        // 把光标送到选区安全内部并激活下面的目标应用，避免滚轮事件落空或落到别处
        autoPreviousFrontmostApp = NSWorkspace.shared.frontmostApplication
        autoPreviousMouseLocation = NSEvent.mouseLocation
        let safePoint = ScrollingCaptureAutoScrollPolicy.safeInteriorTargetPoint(in: regionAppKitRect)
        autoWarpedMouseLocation = safePoint
        CGWarpMouseCursorPosition(quartzGlobalPoint(fromAppKitGlobalPoint: safePoint))
        activateTargetApplication(at: safePoint)

        isManualMode = false
        hud?.setRunningMode()
        hud?.setScrollState(L("自动滚动中"), running: true)
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        commitScheduler?.discardPendingRequest()
        autoScrollController.start(generation: generation)
        let taskID = UUID()
        autoScrollTaskID = taskID
        autoScrollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.autoScrollTaskID == taskID {
                    self.autoScrollTask = nil
                    self.autoScrollTaskID = nil
                    self.settledAutoScrollFrame = nil
                    self.settledAutoScrollStill = nil
                    self.unlockedManualTravelPixels = 0
                }
            }

            await self.waitForPendingPreviewRefresh()
            guard self.autoScrollTaskID == taskID, !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard self.autoScrollTaskID == taskID, !Task.isCancelled else { return }
            self.unlockedManualTravelPixels = 0
            if abs(self.pendingScrollDistancePoints) > 2 {
                let manualTravelPixels = Int(round(self.pendingScrollDistancePoints * self.pixelScale))
                let update = await self.scheduleCommitRefreshAndWait(reason: "Manual viewport before Auto Scroll")
                switch update?.outcome {
                case .ignoredAlignmentFailed, nil:
                    self.unlockedManualTravelPixels = manualTravelPixels
                default:
                    break
                }
            }
            var isRetry = false

            while self.autoScrollTaskID == taskID && !Task.isCancelled {
                guard self.isCapturing, !self.isFinishRequested else { break }
                if self.autoScrollController.stopReason != .none {
                    if self.autoScrollController.isWaitingForCommitResult {
                        await self.waitForPendingPreviewRefresh()
                    }
                    break
                }

                let mouseLocation = NSEvent.mouseLocation
                guard let scrollTargetPoint = ScrollingCaptureAutoScrollPolicy.scrollTargetPoint(
                    mouseLocation: mouseLocation,
                    selectedRect: self.regionAppKitRect
                ) else {
                    _ = self.autoScrollController.abortActiveStepWithoutCommit(generation: self.generation)
                    self.hud?.setScrollState(L("把鼠标移回选区即可继续"), running: false)
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }

                await self.waitForPendingPreviewRefresh()
                self.pendingRefreshTask?.cancel()
                self.pendingRefreshTask = nil
                guard self.autoScrollTaskID == taskID,
                      self.autoScrollController.stopReason == .none,
                      self.isCapturing else { break }

                guard let step = self.autoScrollController.beginStep(
                    generation: self.generation,
                    regionHeight: self.regionAppKitRect.height,
                    isRetry: isRetry
                ) else { break }

                let didPostScroll = await self.postAutoScrollBurst(
                    step: step, at: scrollTargetPoint, taskID: taskID
                )
                guard self.autoScrollTaskID == taskID else { break }
                if !didPostScroll {
                    _ = self.autoScrollController.abortActiveStepWithoutCommit(generation: self.generation)
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    continue
                }
                guard self.autoScrollController.finishEmitting(generation: self.generation) else { continue }

                var expectedSignedDeltaPixels = self.autoScrollController.expectedSignedDeltaPixels(
                    observedDistancePoints: self.pendingScrollDistancePoints,
                    scaleFactor: self.pixelScale
                )
                if let stepPixels = expectedSignedDeltaPixels,
                   self.unlockedManualTravelPixels != 0,
                   (stepPixels < 0) == (self.unlockedManualTravelPixels < 0) {
                    expectedSignedDeltaPixels = stepPixels + self.unlockedManualTravelPixels
                }
                var update: ScrollingCaptureStitchUpdate?
                var action: ScrollingCaptureAutoScrollStitchAction
                repeat {
                    try? await Task.sleep(nanoseconds: step.plan.settleNanoseconds)
                    guard self.autoScrollTaskID == taskID, !Task.isCancelled else { return }
                    guard await self.waitForSettledAutoScrollFrame(generation: self.generation) else {
                        self.abortAutoScroll(message: L("没有等到稳定画面，已切换手动滚动"), switchToManual: true)
                        return
                    }
                    guard self.autoScrollTaskID == taskID,
                          self.autoScrollController.markReadyToCommit(generation: self.generation),
                          self.autoScrollController.noteCommitRequested(generation: self.generation, stepID: step.id)
                    else { return }
                    update = await self.scheduleCommitRefreshAndWait(
                        reason: "Auto-scroll step",
                        expectedSignedDeltaPixelsOverride: expectedSignedDeltaPixels
                    )
                    if self.advancedCapture(update) {
                        self.unlockedManualTravelPixels = 0
                    }
                    guard self.autoScrollTaskID == taskID,
                          self.isCapturing,
                          let nextAction = self.autoScrollController.handleCommitResult(
                              generation: self.generation, stepID: step.id, update: update
                          )
                    else { return }
                    action = nextAction
                } while action == .retryCommit && self.autoScrollController.stopReason == .none

                isRetry = action == .retryStep
                if case .appended(let deltaY) = update?.outcome,
                   ScrollingCaptureAutoScrollPolicy.shouldTakeSmallerFollowUpStep(
                       acceptedDeltaPixels: deltaY,
                       expectedSignedDeltaPixels: expectedSignedDeltaPixels
                   ) {
                    isRetry = true
                }
                switch action {
                case .keepScrolling, .retryStep, .retryCommit:
                    if self.autoScrollController.stopReason != .none { return }
                    continue
                case .stopScrolling:
                    self.abortAutoScroll(message: L("自动滚动未能确认重叠，已切换手动滚动"), switchToManual: true)
                    return
                case .finishCapture:
                    self.finish(calledFromAutoScrollLoop: true)
                    return
                }
            }
        }
    }

    private func postAutoScrollBurst(
        step: ScrollingCaptureAutoScrollStep,
        at point: CGPoint,
        taskID: UUID
    ) async -> Bool {
        pendingScrollDistancePoints = 0
        pendingScrollDirection = nil
        pendingMixedDirections = false
        var didPostScroll = false
        var scrollTargetPoint = point
        for _ in 0..<step.plan.tickCount {
            guard autoScrollTaskID == taskID, autoScrollController.stopReason == .none else { break }
            guard let currentTarget = ScrollingCaptureAutoScrollPolicy.scrollTargetPoint(
                mouseLocation: NSEvent.mouseLocation,
                selectedRect: regionAppKitRect
            ) else { break }
            scrollTargetPoint = currentTarget
            guard postScrollEvent(deltaY: ScrollingCaptureAutoScrollPolicy.wheelDeltaY, at: scrollTargetPoint) else { break }
            autoScrollController.noteSyntheticEvent(
                at: ProcessInfo.processInfo.systemUptime,
                generation: generation
            )
            didPostScroll = true
            try? await Task.sleep(nanoseconds: step.plan.tickIntervalNanoseconds)
        }
        return didPostScroll
    }

    private func postScrollEvent(deltaY: Int32, at point: CGPoint) -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 1,
            wheel1: deltaY,
            wheel2: 0,
            wheel3: 0
        ) else { return false }
        source.localEventsSuppressionInterval = 0
        scrollEvent.location = quartzGlobalPoint(fromAppKitGlobalPoint: point)
        scrollEvent.setIntegerValueField(.eventSourceUserData, value: Self.scrollMarker)
        scrollEvent.post(tap: .cgSessionEventTap)
        return true
    }

    private func waitForSettledAutoScrollFrame(generation: Int) async -> Bool {
        settledAutoScrollFrame = nil
        settledAutoScrollStill = nil
        let timeout = Double(ScrollingCaptureAutoScrollPolicy.freshFrameTimeoutNanoseconds) / 1_000_000_000
        let lastEventAt = autoScrollController.activeStep?.lastSyntheticEventAt
            ?? ProcessInfo.processInfo.systemUptime
        let deadline = liveFrameSource == nil
            ? ProcessInfo.processInfo.systemUptime
            : max(lastEventAt + timeout, ProcessInfo.processInfo.systemUptime + 0.1)
        var stability = ScrollingCaptureFrameStability()
        var latestEligibleFrame: ScrollingCaptureFrame?
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            guard autoScrollController.matchesGeneration(generation) else { return false }
            if let frame = liveFrameRing.latest,
               autoScrollController.isFrameEligible(capturedAt: frame.capturedAt, generation: generation) {
                latestEligibleFrame = frame
                if stability.observe(frame.image, at: ProcessInfo.processInfo.systemUptime) {
                    settledAutoScrollFrame = frame
                    return true
                }
            }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        if let latestEligibleFrame {
            settledAutoScrollFrame = latestEligibleFrame
            return true
        }
        // 静态桌面可能不再发新帧：用静帧探测兜底
        stability = ScrollingCaptureFrameStability()
        var latestStill: CGImage?
        for _ in 0..<4 {
            guard !Task.isCancelled, autoScrollController.matchesGeneration(generation),
                  let image = await captureStillFrame() else { return false }
            guard !Task.isCancelled, autoScrollController.matchesGeneration(generation) else { return false }
            latestStill = image
            if stability.observe(image, at: ProcessInfo.processInfo.systemUptime) {
                settledAutoScrollStill = image
                return true
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        if let latestStill {
            settledAutoScrollStill = latestStill
            return true
        }
        return false
    }

    private func activateTargetApplication(at appKitPoint: CGPoint) {
        let cgPoint = quartzGlobalPoint(fromAppKitGlobalPoint: appKitPoint)
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in windowList {
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any] else { continue }
            func number(_ key: String) -> CGFloat {
                CGFloat((bounds[key] as? NSNumber)?.doubleValue ?? 0)
            }
            let rect = CGRect(x: number("X"), y: number("Y"), width: number("Width"), height: number("Height"))
            if rect.contains(cgPoint) {
                NSRunningApplication(processIdentifier: pid_t(pid))?
                    .activate(options: [.activateIgnoringOtherApps])
                return
            }
        }
    }

    private func quartzGlobalPoint(fromAppKitGlobalPoint point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: ScreenCoordinate.primaryScreenHeight - point.y)
    }

    private func toggleAutoScroll() {
        if autoScrollTask != nil || autoScrollController.isDriving {
            stopAutoScrolling(reason: .userToggle, switchToManual: true)
        } else {
            startAutoScrolling()
        }
    }

    private func restoreCursorAfterAutoIfNeeded() {
        guard let previous = autoPreviousMouseLocation else {
            autoWarpedMouseLocation = nil
            return
        }
        if let warped = autoWarpedMouseLocation {
            let current = NSEvent.mouseLocation
            if abs(current.x - warped.x) < 2, abs(current.y - warped.y) < 2 {
                CGWarpMouseCursorPosition(quartzGlobalPoint(fromAppKitGlobalPoint: previous))
            }
        }
        autoPreviousMouseLocation = nil
        autoWarpedMouseLocation = nil
    }

    private func restoreAutoFocusAfterIfNeeded() {
        guard let app = autoPreviousFrontmostApp else { return }
        autoPreviousFrontmostApp = nil
        guard !app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        app.activate(options: [.activateIgnoringOtherApps])
    }

    private func stopAutoScrolling(
        reason: ScrollingCaptureAutoScrollStopReason = .userToggle,
        switchToManual: Bool = true
    ) {
        restoreCursorAfterAutoIfNeeded()
        autoScrollController.requestStop(reason)
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollTaskID = nil
        settledAutoScrollFrame = nil
        settledAutoScrollStill = nil
        unlockedManualTravelPixels = 0
        autoScrollController.invalidate(generation: generation)
        if switchToManual && isCapturing && !isFinishRequested && reason == .userToggle {
            isManualMode = true
            hud?.setRunningMode()
            hud?.setManualMode()
            hud?.setManualStatus(L("已暂停自动滚动，请手动滚动"))
        }
    }

    private func abortAutoScroll(message: String, switchToManual: Bool) {
        restoreCursorAfterAutoIfNeeded()
        autoScrollController.invalidate(generation: generation)
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollTaskID = nil
        settledAutoScrollFrame = nil
        settledAutoScrollStill = nil
        unlockedManualTravelPixels = 0
        if switchToManual && isCapturing && !isFinishRequested {
            isManualMode = true
            hud?.setRunningMode()
            hud?.setManualMode()
            hud?.setManualStatus(message)
        } else {
            hud?.setScrollState(message, running: false)
        }
    }

    // MARK: - 撤销 / 完成 / 取消

    private func undoLastSegment() {
        guard let stitcher, autoScrollController.activeStep == nil else { return }
        let undone: Bool = {
            // stitcher 的撤销在当前版本中不可用：仅允许继续滚动修正
            _ = stitcher
            return false
        }()
        if !undone {
            hud?.setManualStatus(L("还没有可撤销的段落"))
        }
    }

    private func finish(calledFromAutoScrollLoop: Bool = false) {
        guard hud != nil, isCapturing, !isFinishRequested else { return }
        isFinishRequested = true
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        let gen = generation
        stopAutoScrolling(reason: .finishRequested, switchToManual: false)

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.waitForPendingPreviewRefresh()
            guard self.generation == gen, self.hud != nil else { return }
            if !calledFromAutoScrollLoop, let lastScrollEventTime = self.lastScrollEventTime {
                let delay = 0.12 - (ProcessInfo.processInfo.systemUptime - lastScrollEventTime)
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                guard self.generation == gen else { return }
            }
            var finalUpdate = await self.refreshPreview(
                reason: "Final visible frame captured before save", finalizing: true
            )
            guard self.generation == gen else { return }
            if finalUpdate == nil || self.hasUnalignedTail {
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard self.generation == gen else { return }
                finalUpdate = await self.refreshPreview(reason: "Settled frame before save", finalizing: true)
                guard self.generation == gen else { return }
            }
            self.stopLiveStream()
            let current = self.stitcher
            let merged: CGImage? = await withCheckedContinuation { continuation in
                self.processingQueue.async {
                    continuation.resume(returning: current?.mergedImage())
                }
            }
            guard self.generation == gen, self.hud != nil else { return }
            self.cleanupSession()
            guard let composed = merged else { return }
            let name = FileName.make(ext: "png")
            AnnotationEditorController.shared.open(image: composed, suggestedName: name, source: .newCapture)
        }
    }

    private func cancel() {
        generation += 1
        autoScrollController.requestStop(.cancelRequested)
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollTaskID = nil
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        commitScheduler?.cancel()
        commitScheduler = nil
        stopLiveStream()
        cleanupSession()
    }

    private func cleanupSession() {
        restoreCursorAfterAutoIfNeeded()
        restoreAutoFocusAfterIfNeeded()
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollTaskID = nil
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        commitScheduler?.cancel()
        commitScheduler = nil
        stopLiveStream()
        removeScrollMonitors()
        hud?.orderOut(nil)
        hud = nil
        preview?.orderOut(nil)
        preview = nil
        stitcher = nil
        filter = nil
        config = nil
        isCapturing = false
        isFinishRequested = false
        isManualMode = false
        region = nil
        pendingScrollDistancePoints = 0
        pendingScrollDirection = nil
        pendingMixedDirections = false
        lockedScrollDirection = nil
        lastScrollEventTime = nil
        lastAcceptedDeltaPixels = nil
        hasUnalignedTail = false
        unlockedManualTravelPixels = 0
        settledAutoScrollFrame = nil
        settledAutoScrollStill = nil
    }
}

private extension ScrollingCaptureStitchOutcome {
    var isInitialized: Bool {
        if case .initialized = self { return true }
        return false
    }
}
