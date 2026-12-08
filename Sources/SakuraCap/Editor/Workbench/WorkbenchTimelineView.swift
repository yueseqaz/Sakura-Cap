// [INPUT]: 依赖WorkbenchViewModel、时间轴画布与 LucideIcon。
// [OUTPUT]: 提供时间轴 SwiftUI 桥接、滚动容器与轨道标题。
// [POS]: 工作台时间轴容器，同步滚动和轨道静音操作。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI


// MARK: - 布局常量

enum TimelineMetrics {
    static let headerWidth: CGFloat = 132
    static let rulerHeight: CGFloat = 24
    static let videoTrackHeight: CGFloat = 64
    static let audioLaneHeight: CGFloat = 44
    static let effectLaneHeight: CGFloat = 26
    static let rowSpacing: CGFloat = 1
    static let topPadding: CGFloat = 4
    static let bottomPadding: CGFloat = 8
    static let edgeHit: CGFloat = 6
    static let snapPixels: CGFloat = 8
    static let minPPS: Double = 4
    static let maxPPS: Double = 480
}

// MARK: - SwiftUI 桥接

/// 注意：本工具链的 SwiftUI 会按 representable 的【字段值】决定是否调用 updateNSView，
/// class 引用恒等不变会被跳过——因此把所有会变的状态以值类型字段传入。
struct WorkbenchTimeline: NSViewRepresentable {
    let model: WorkbenchViewModel
    let document: WorkbenchDocument
    let currentTime: Double
    let isPlaying: Bool
    let selection: WorkbenchViewModel.Selection?
    let pixelsPerSecond: Double
    let mediaStamp: Int
    let editingAnnotation: UUID?
    let isFullscreen: Bool
    let audioOnly: Bool

    init(model: WorkbenchViewModel) {
        self.model = model
        self.document = model.document
        self.currentTime = model.currentTime
        self.isPlaying = model.isPlaying
        self.selection = model.selection
        self.pixelsPerSecond = model.pixelsPerSecond
        self.mediaStamp = model.mediaStamp
        self.editingAnnotation = model.editingAnnotationID
        self.isFullscreen = model.isFullscreen
        self.audioOnly = model.isAudioOnly
    }

    func makeNSView(context: Context) -> WorkbenchTimelineContainer {
        WorkbenchTimelineContainer(model: model)
    }

    func updateNSView(_ view: WorkbenchTimelineContainer, context: Context) {
        view.sync(with: model)
    }
}

// MARK: - 容器：左轨头 + 右滚动区

final class WorkbenchTimelineContainer: NSView {
    private let headerColumn = WorkbenchHeaderColumn(frame: .zero)
    private let scrollView = NSScrollView()
    private let canvas = WorkbenchTimelineCanvas(frame: .zero)
    private let playhead = PlayheadOverlayView(frame: .zero)

    private var model: WorkbenchViewModel?
    private var audioOnly = false
    private var hasTTS = false
    private var didFitZoom = false
    private var lastSignature: Signature?
    private var lastPlayhead: Double = -1
    private var lastHeaderKey: HeaderLayoutKey?

    private struct HeaderLayoutKey: Equatable {
        var laneCount: Int
        var hasTTS: Bool
        var audioOnly: Bool
    }

    private struct Signature: Equatable {
        var document: WorkbenchDocument
        var pps: Double
        var thumbs: Int
        var lanesWithWave: Int
        var ttsWaveCount: Int
        var selection: WorkbenchViewModel.Selection?
        var editingAnnotation: UUID?
        var canvasWidth: CGFloat
    }

    init(model: WorkbenchViewModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        headerColumn.model = model
        addSubview(headerColumn)

        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .clear
        scrollView.documentView = canvas
        addSubview(scrollView)

        // 播放头浮层与画布共用滚动坐标：叠在 scrollView 之上，横向偏移由 sync 计算
        addSubview(playhead)

        // 滚动偏移变化时重绘播放头浮层（它按视口坐标画线）；滚动时收起悬停预览
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.playhead.needsDisplay = true
                self?.hideHoverPreview()
            }
        }

        // 视频轨悬停帧预览（在画布回调驱动下更新）
        addSubview(hoverPreview)
        hoverPreview.isHidden = true
        canvas.onHoverFrame = { [weak self] timelineTime, sourceTime, point in
            self?.handleHoverFrame(timelineTime: timelineTime, sourceTime: sourceTime, at: point)
        }
        canvas.onHideHoverFrame = { [weak self] in self?.hideHoverPreview() }
    }

    // MARK: 悬停帧预览

    private let hoverPreview = HoverPreviewView()
    private var hoverState: (timelineTime: Double, point: NSPoint)?
    private var hoverImage: CGImage?
    private var hoverBucket: Int?
    private var hoverRevealWork: DispatchWorkItem?

    func handleHoverFrame(timelineTime: Double, sourceTime: Double, at point: NSPoint) {
        guard let media = model?.media else { return }
        hoverState = (timelineTime, point)

        let bucket = Int((sourceTime * WorkbenchMedia.frameBucket).rounded())
        if hoverBucket != bucket {
            hoverBucket = bucket
            hoverImage = media.cachedHoverFrame(sourceSeconds: sourceTime)
            Task { [weak self] in
                guard let self else { return }
                let image = await media.loadHoverFrame(sourceSeconds: sourceTime)
                guard self.hoverBucket == bucket, let image else { return }
                self.hoverImage = image
                if self.hoverState != nil { self.refreshHoverPreview() }
            }
        }

        if hoverPreview.isHidden || hoverPreview.alphaValue < 0.05 {
            // 首次出现延迟一点，避免掠过时闪烁
            hoverRevealWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.hoverState != nil else { return }
                self.refreshHoverPreview()
                self.hoverPreview.isHidden = false
                if Motion.reduceMotion {
                    self.hoverPreview.alphaValue = 1
                } else {
                    self.hoverPreview.alphaValue = 0
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = Motion.fast
                        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        self.hoverPreview.animator().alphaValue = 1
                    }
                }
            }
            hoverRevealWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
        } else {
            refreshHoverPreview()
        }
    }

    func hideHoverPreview() {
        hoverRevealWork?.cancel()
        hoverRevealWork = nil
        hoverState = nil
        guard !hoverPreview.isHidden else { return }
        if Motion.reduceMotion {
            hoverPreview.isHidden = true
            hoverPreview.alphaValue = 1
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.08
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                hoverPreview.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.hoverState == nil else { return }
                    self.hoverPreview.isHidden = true
                    self.hoverPreview.alphaValue = 1
                }
            })
        }
    }

    private func refreshHoverPreview() {
        guard let state = hoverState else { return }
        hoverPreview.timeText = WorkbenchTimelineCanvas.rulerLabel(state.timelineTime)
            + String(format: ".%d", Int(state.timelineTime.truncatingRemainder(dividingBy: 1) * 10))
        hoverPreview.frameImage = hoverImage
        hoverPreview.videoAspect = model?.videoAspect ?? 16 / 9
        hoverPreview.needsDisplay = true

        // The callback point is in this container's coordinate system. Keep
        // the preview inside the actual timeline viewport (rather than the
        // header column), and scale it down when the window is narrow.
        let visibleRect = scrollView.frame.insetBy(dx: 4, dy: 4)
        let size = hoverPreview.sizeThatFits(visibleRect.size)
        var origin = NSPoint(x: state.point.x - size.width / 2,
                             y: state.point.y - size.height - 14)
        origin.x = min(max(visibleRect.minX, origin.x), visibleRect.maxX - size.width)
        if origin.y < visibleRect.minY {
            // 上方放不下（贴着轨道顶部）就弹在光标下方。
            origin.y = state.point.y + 14
        }
        // The track can be close to the bottom edge, so clamp after choosing
        // the preferred side as well. This also handles a short timeline pane.
        origin.y = min(max(visibleRect.minY, origin.y), visibleRect.maxY - size.height)
        hoverPreview.frame = NSRect(origin: origin, size: size)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    /// 动态缩放下限：时间轴最小时恰好铺满整个可视宽度（不显示视频之外的空白）。
    /// 视频很长装不下时退回静态 minPPS，允许滚动。
    private func minZoomPPS(for model: WorkbenchViewModel) -> Double {
        let visible = Double(scrollView.contentView.bounds.width)
        guard model.duration > 0, visible > 10 else { return TimelineMetrics.minPPS }
        return max(TimelineMetrics.minPPS, visible / model.duration)
    }

    private func clampZoom(_ pps: Double, for model: WorkbenchViewModel) -> Double {
        max(minZoomPPS(for: model), min(TimelineMetrics.maxPPS, pps))
    }

    // MARK: 布局

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let headerW = TimelineMetrics.headerWidth
        headerColumn.frame = NSRect(x: 0, y: 0, width: headerW, height: bounds.height)
        scrollView.frame = NSRect(x: headerW, y: 0,
                                  width: bounds.width - headerW, height: bounds.height)
        playhead.frame = scrollView.frame
        if let model {
            enforceZoomFloor(model)
        }
        relayoutContent()
        if !hoverPreview.isHidden {
            refreshHoverPreview()
        }
    }

    /// 窗口变大后动态下限抬高：时间轴重新恰好铺满（不留视频外的空白）
    private func enforceZoomFloor(_ model: WorkbenchViewModel) {
        let floor = minZoomPPS(for: model)
        if model.duration > 0, model.pixelsPerSecond < floor - 0.001 {
            model.pixelsPerSecond = min(floor, TimelineMetrics.maxPPS)
        }
    }

    private func relayoutContent() {
        guard let model else { return }
        enforceZoomFloor(model)
        let pps = CGFloat(model.pixelsPerSecond)
        // 画布宽度 = 视频时长 × 缩放，精确到视频结尾，不附加空白
        let width = max(scrollView.contentView.bounds.width, CGFloat(model.duration) * pps)
        let hasTTS = !model.document.ttsSegments.isEmpty
        self.hasTTS = hasTTS
        let height = WorkbenchTimelineCanvas.contentHeight(laneCount: model.document.lanes.count,
                                                           hasTTS: hasTTS,
                                                           audioOnly: audioOnly)
        canvas.model = model
        canvas.pps = model.pixelsPerSecond
        canvas.hasTTS = hasTTS
        let newFrame = NSRect(x: 0, y: 0, width: width, height: height)
        if canvas.frame.size != newFrame.size {
            canvas.frame = newFrame
        }
        playhead.canvas = canvas
        headerColumn.needsDisplay = true
    }

    // MARK: 与 SwiftUI 的同步（每次 @Published 变化都会进来）

    func sync(with model: WorkbenchViewModel) {
        self.model = model
        audioOnly = model.isAudioOnly
        hasTTS = !model.document.ttsSegments.isEmpty
        headerColumn.model = model
        headerColumn.audioOnly = audioOnly
        headerColumn.hasTTS = hasTTS
        canvas.audioOnly = audioOnly
        canvas.hasTTS = hasTTS
        // 时长异步加载完成后做一次自适应缩放（首帧 layout 时 duration 还是 0）：
        // 恰好铺满可视宽度，不多显示一秒空白
        if !didFitZoom, model.duration > 0 {
            let visible = scrollView.contentView.bounds.width
            if visible > 10 {
                didFitZoom = true
                let pps = clampZoom(visible / model.duration, for: model)
                if abs(pps - model.pixelsPerSecond) > 0.001 {
                    model.pixelsPerSecond = pps
                }
            }
        }
        relayoutContentIfNeeded(model)
        // 播放头：30Hz 高频路径，只刷浮层
        if abs(model.currentTime - lastPlayhead) > 0.0001 {
            lastPlayhead = model.currentTime
            playhead.needsDisplay = true
            if model.isPlaying { autoScrollToPlayhead(model) }
        }
    }

    private func relayoutContentIfNeeded(_ model: WorkbenchViewModel) {
        var lanesWithWave = 0
        if let media = model.media {
            lanesWithWave = media.waveforms.count
        }
        let signature = Signature(document: model.document,
                                  pps: model.pixelsPerSecond,
                                  thumbs: model.media?.thumbnails.count ?? 0,
                                  lanesWithWave: lanesWithWave,
                                  ttsWaveCount: model.ttsWaveforms.count,
                                  selection: model.selection,
                                  editingAnnotation: model.editingAnnotationID,
                                  canvasWidth: scrollView.contentView.bounds.width)
        if signature != lastSignature {
            lastSignature = signature
            relayoutContent()
            canvas.needsDisplay = true
            canvas.displayIfNeeded()
            playhead.needsDisplay = true
            let headerKey = HeaderLayoutKey(laneCount: model.document.lanes.count, hasTTS: hasTTS, audioOnly: audioOnly)
            if headerKey != lastHeaderKey {
                lastHeaderKey = headerKey
                headerColumn.refreshButtons()
            } else {
                headerColumn.updateMuteStates()
            }
        }
    }

    private func autoScrollToPlayhead(_ model: WorkbenchViewModel) {
        let pps = CGFloat(model.pixelsPerSecond)
        let playheadX = CGFloat(model.currentTime) * pps
        let visible = scrollView.contentView.bounds
        let margin: CGFloat = 60
        if playheadX < visible.minX + margin || playheadX > visible.maxX - margin {
            let maxOffset = max(0, canvas.bounds.width - visible.width)
            let target = min(maxOffset, max(0, playheadX - visible.width * 0.35))
            if Motion.reduceMotion {
                scrollView.contentView.setBoundsOrigin(NSPoint(x: target, y: 0))
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Motion.fast
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: target, y: 0))
                }
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option), let model {
            let pointerX = scrollView.convert(event.locationInWindow, to: canvas).x
            let anchor = timeUnderPointer(event)
            setZoomAtPointer(model.pixelsPerSecond * exp(-Double(event.scrollingDeltaY) * 0.025),
                             anchorTime: anchor, pointerX: pointerX)
            return
        }
        super.scrollWheel(with: event)
    }

    // MARK: 手势：捏合缩放

    private var pinchAnchorTime: Double?
    private var pinchBeginPPS: Double?

    override func magnify(with event: NSEvent) {
        switch event.phase {
        case .began:
            pinchAnchorTime = timeUnderPointer(event)
            pinchBeginPPS = model?.pixelsPerSecond
        case .changed:
            guard model != nil, let begin = pinchBeginPPS, let anchor = pinchAnchorTime else { return }
            let pointerX = scrollView.convert(event.locationInWindow, to: canvas).x
            setZoomAtPointer(begin * Double(event.magnification), anchorTime: anchor, pointerX: pointerX)
        default:
            pinchAnchorTime = nil
            pinchBeginPPS = nil
        }
    }

    private func timeUnderPointer(_ event: NSEvent) -> Double {
        let x = scrollView.convert(event.locationInWindow, to: canvas).x
        return Double(x) / max(model?.pixelsPerSecond ?? 1, 0.001)
    }

    private func setZoomAtPointer(_ pps: Double, anchorTime anchor: Double, pointerX: CGFloat) {
        guard let model else { return }
        let clamped = clampZoom(pps, for: model)
        guard abs(clamped - model.pixelsPerSecond) > 0.001 else { return }
        model.pixelsPerSecond = clamped
        relayoutContent()
        let targetOffset = max(0, CGFloat(anchor) * CGFloat(clamped) - pointerX)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: targetOffset, y: 0))
    }
}

// MARK: - 轨头列

final class WorkbenchHeaderColumn: NSView {
    var model: WorkbenchViewModel?
    var audioOnly = false {
        didSet { needsDisplay = true }
    }
    var hasTTS = false {
        didSet { needsDisplay = true }
    }
    private var muteButtons: [NSButton] = []
    private var ttsMuteButton: NSButton?

    override var isFlipped: Bool { true }

    /// 文档/媒体变化后重建静音按钮（位置与右侧波形行对齐）
    func refreshButtons() {
        muteButtons.forEach { $0.removeFromSuperview() }
        muteButtons = []
        ttsMuteButton?.removeFromSuperview()
        ttsMuteButton = nil
        guard let model, let superview = superview else { return }
        _ = superview
        let hasTTS = !model.document.ttsSegments.isEmpty
        for (index, _) in (model.media?.audioTracks ?? []).enumerated() {
            let y = WorkbenchTimelineCanvas.rowY(for: .audio(index),
                                                 laneCount: model.document.lanes.count,
                                                 hasTTS: hasTTS,
                                                 audioOnly: audioOnly)
            let height = TimelineMetrics.audioLaneHeight
            let button = NSButton(title: "", target: self, action: #selector(toggleMute(_:)))
            button.isBordered = false
            button.tag = index
            button.frame = NSRect(x: frame.width - 30, y: y + (height - 18) / 2, width: 22, height: 18)
            styleMuteButton(button, muted: muted(index))
            addSubview(button)
            muteButtons.append(button)
        }
        if hasTTS {
            let y = WorkbenchTimelineCanvas.rowY(for: .ttsLane,
                                                 laneCount: model.document.lanes.count,
                                                 hasTTS: true,
                                                 audioOnly: audioOnly)
            let height = TimelineMetrics.audioLaneHeight
            let button = NSButton(title: "", target: self, action: #selector(toggleTTSMute(_:)))
            button.isBordered = false
            button.frame = NSRect(x: frame.width - 30, y: y + (height - 18) / 2, width: 22, height: 18)
            styleMuteButton(button, muted: model.document.ttsMuted)
            addSubview(button)
            ttsMuteButton = button
        }
        needsDisplay = true
    }

    func updateMuteStates() {
        for button in muteButtons {
            styleMuteButton(button, muted: muted(button.tag))
        }
        if let ttsMuteButton, let model {
            styleMuteButton(ttsMuteButton, muted: model.document.ttsMuted)
        }
        needsDisplay = true
    }

    private func muted(_ index: Int) -> Bool {
        guard let model, model.document.lanes.indices.contains(index) else { return false }
        return model.document.lanes[index].muted
    }

    private func styleMuteButton(_ button: NSButton, muted: Bool) {
        button.contentTintColor = muted ? SettingsAppearance.error : .secondaryLabelColor
        let title = muted ? L("取消静音") : L("静音")
        button.image = (muted ? LucideIcon.volumeX : .volume2).image(accessibilityDescription: title)
        button.toolTip = title
    }

    @objc private func toggleMute(_ sender: NSButton) {
        model?.toggleLaneMute(sender.tag)
        styleMuteButton(sender, muted: muted(sender.tag))
    }

    @objc private func toggleTTSMute(_ sender: NSButton) {
        model?.toggleTTSMute()
        styleMuteButton(sender, muted: model?.document.ttsMuted ?? false)
    }

    override func draw(_ dirtyRect: NSRect) {
        SettingsAppearance.sidebar.setFill()
        bounds.fill()
        guard let model else { return }
        let laneCount = model.document.lanes.count
        let hasTTS = !model.document.ttsSegments.isEmpty
        // 行底色与右侧对应
        for row in WorkbenchTimelineCanvas.allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly) {
            let rect = NSRect(x: 0, y: row.y, width: frame.width, height: row.height)
            switch row.kind {
            case .ruler:
                continue
            case .video:
                NSColor.labelColor.withAlphaComponent(0.04).setFill()
                rect.fill()
            case .audio, .ttsLane:
                NSColor.labelColor.withAlphaComponent(0.02).setFill()
                rect.fill()
            case .focusLane, .annotationLane, .subtitleLane:
                NSColor.clear.setFill()
                rect.fill()
            }
        }
        // 文案
        let font = NSFont.systemFont(ofSize: 11)
        let color = SettingsAppearance.secondary
        func drawLabel(_ text: String, row: WorkbenchTimelineCanvas.Row, inset: CGFloat = 10) {
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let y = row.y + (row.height - font.capHeight * 1.4) / 2
            (text as NSString).draw(at: NSPoint(x: inset, y: y), withAttributes: attrs)
        }
        drawLabel(audioOnly ? L("音频") : L("屏幕视频"),
                  row: WorkbenchTimelineCanvas.rowYRow(for: .video, laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly))
        for (index, track) in (model.media?.audioTracks ?? []).enumerated() {
            drawLabel(track.title, row: WorkbenchTimelineCanvas.rowYRow(for: .audio(index), laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly), inset: 10)
        }
        if hasTTS {
            drawLabel(L("配音"), row: WorkbenchTimelineCanvas.rowYRow(for: .ttsLane, laneCount: laneCount, hasTTS: true, audioOnly: audioOnly))
        }
        if !audioOnly {
            drawLabel(L("画面聚焦"), row: WorkbenchTimelineCanvas.rowYRow(for: .focusLane, laneCount: laneCount, hasTTS: hasTTS))
            drawLabel(L("标注"), row: WorkbenchTimelineCanvas.rowYRow(for: .annotationLane, laneCount: laneCount, hasTTS: hasTTS))
        }
        drawLabel(L("字幕"), row: WorkbenchTimelineCanvas.rowYRow(for: .subtitleLane, laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly))
    }

    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        let p = convert(event.locationInWindow, from: nil)
        let laneCount = model.document.lanes.count
        let hasTTS = !model.document.ttsSegments.isEmpty
        for row in WorkbenchTimelineCanvas.allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly) {
            guard NSRect(x: 0, y: row.y, width: frame.width, height: row.height).contains(p) else { continue }
            switch row.kind {
            case .audio(let index): model.selection = .lane(index)
            case .ttsLane: model.selection = .ttsLane
            default: break
            }
        }
    }
}

// MARK: - 悬停帧预览浮层

/// 视频轨划过时显示对应帧 + 时间码的小浮层（容器坐标定位，自绘）
final class HoverPreviewView: NSView {
    var frameImage: CGImage?
    var timeText: String = ""
    var videoAspect: CGFloat = 16 / 9

    override var isFlipped: Bool { true }

    private let imageHeight: CGFloat = 132
    private let labelHeight: CGFloat = 18
    private let padding: CGFloat = 5

    var preferredSize: NSSize {
        let width = max(120, imageHeight * max(videoAspect, 0.3)) + padding * 2
        return NSSize(width: width, height: imageHeight + labelHeight + padding * 2)
    }

    /// Returns the largest preview that fits in the timeline viewport while
    /// preserving the image/label proportions.
    func sizeThatFits(_ maxSize: NSSize) -> NSSize {
        let ideal = preferredSize
        guard ideal.width > 0, ideal.height > 0,
              maxSize.width > 0, maxSize.height > 0 else { return ideal }
        let scale = min(1, min(maxSize.width / ideal.width, maxSize.height / ideal.height))
        return NSSize(width: ideal.width * scale, height: ideal.height * scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        // Use the current bounds so a constrained preview remains fully
        // drawable after sizeThatFits scales it down.
        let inset = min(padding, min(bounds.width, bounds.height) / 8)
        let label = min(labelHeight, max(12, bounds.height * 0.2))
        let imageHeight = max(1, bounds.height - label - inset * 2)
        let background = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                      xRadius: 8, yRadius: 8)
        NSColor.windowBackgroundColor.withAlphaComponent(0.97).setFill()
        background.fill()
        NSColor.separatorColor.setStroke()
        background.lineWidth = 1
        background.stroke()

        let imageRect = NSRect(x: inset, y: inset,
                               width: max(1, bounds.width - inset * 2), height: imageHeight)
        if let frameImage {
            let aspect = max(0.1, CGFloat(frameImage.width) / CGFloat(frameImage.height))
            var drawRect = imageRect
            if drawRect.width / aspect <= imageRect.height {
                drawRect.size.height = drawRect.width / aspect
            } else {
                drawRect.size.width = drawRect.height * aspect
            }
            drawRect.origin.x = imageRect.midX - drawRect.width / 2
            drawRect.origin.y = imageRect.midY - drawRect.height / 2
            // flipped 视图里必须 respectFlipped，否则画面垂直颠倒
            NSImage(cgImage: frameImage, size: NSSize(width: frameImage.width, height: frameImage.height))
                .draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1,
                      respectFlipped: true, hints: nil)
        } else {
            NSColor.quaternaryLabelColor.setFill()
            imageRect.fill()
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let size = (timeText as NSString).size(withAttributes: attrs)
        (timeText as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2,
                                                y: inset + imageHeight + (label - size.height) / 2),
                                    withAttributes: attrs)
    }
}

// MARK: - 播放头浮层（30Hz 只重绘自己）

final class PlayheadOverlayView: NSView {
    weak var canvas: WorkbenchTimelineCanvas?
    var currentTime: Double = 0

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let canvas, let model = canvas.model, model.duration > 0 else { return }
        // 画布坐标 → 滚动视口坐标（横向要减去滚动偏移）
        let scrollOffset = canvas.superview.map { scrollViewOffset($0) } ?? 0
        let x = CGFloat(model.currentTime) * CGFloat(canvas.pps) - scrollOffset
        guard x >= -6, x <= bounds.width + 6 else { return }
        // 顶部三角
        let triangle = NSBezierPath()
        triangle.move(to: NSPoint(x: x - 5, y: 1))
        triangle.line(to: NSPoint(x: x + 5, y: 1))
        triangle.line(to: NSPoint(x: x, y: 9))
        triangle.close()
        SettingsAppearance.accent.setFill()
        triangle.fill()
        // 竖线
        let line = NSBezierPath()
        line.move(to: NSPoint(x: x, y: 0))
        line.line(to: NSPoint(x: x, y: bounds.height))
        SettingsAppearance.accent.setStroke()
        line.lineWidth = 1
        line.stroke()
    }

    private func scrollViewOffset(_ container: NSView) -> CGFloat {
        // canvas 是 scrollView 的 documentView，浮层与 scrollView 同级；
        // 滚动偏移从 scrollView 的 contentView 取
        for case let scrollView as NSScrollView in container.subviews {
            return scrollView.contentView.bounds.minX
        }
        return 0
    }
}
