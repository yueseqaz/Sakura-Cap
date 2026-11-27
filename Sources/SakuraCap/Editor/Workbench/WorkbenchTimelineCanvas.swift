import AppKit

// MARK: - 画布（时间轴内容：标尺 + 各轨 + 片段）

final class WorkbenchTimelineCanvas: NSView {
    enum RowKind: Equatable {
        case ruler
        case video
        case audio(Int)
        case ttsLane
        case focusLane
        case annotationLane
        case subtitleLane
    }

    struct Row {
        let kind: RowKind
        let y: CGFloat
        let height: CGFloat
    }

    var model: WorkbenchViewModel?
    /// 纯音频模式：视频行变成音频片段行（块/裁剪/排序，无缩略图），隐藏聚焦与标注轨
    var audioOnly = false {
        didSet { needsDisplay = true }
    }
    var hasTTS = false {
        didSet { needsDisplay = true }
    }
    var pps: Double = 60 {
        didSet { waveCacheSignature = nil; needsDisplay = true }
    }
    /// 视频轨悬停 → 通知容器显示帧预览（timelineTime、sourceTime、容器坐标点）
    var onHoverFrame: ((Double, Double, NSPoint) -> Void)?
    var onHideHoverFrame: (() -> Void)?

    // 拖拽状态
    enum DragMode {
        case none, scrub
        case trimLeft(UUID), trimRight(UUID)
        case moveClip(UUID)
        case effectMove(UUID, isFocus: Bool)
        case effectEdge(UUID, isFocus: Bool, left: Bool)
        case gainMove(UUID)
        case gainEdge(UUID, left: Bool)
        /// 字幕条两端夹点拖动调时
        case cueEdge(UUID, left: Bool)
        /// 字幕条整体拖动移动
        case cueMove(UUID)
        /// 轨道上拖拽创建新段（聚焦 / 标注 / 音量），两端夹点由拖拽范围决定
        case createRange(RowKind)
        /// 视频轨拖拽框选时间范围：松开后弹出删除/静音/淡入淡出菜单
        case videoRangeSelect
    }

    var drag: DragMode = .none
    var dragLastX: CGFloat = 0
    var dragInsertIndex: Int?
    /// createRange / videoRangeSelect 的起点时间与当前时间
    var createAnchor: Double = 0
    var createCurrent: Double = 0
    /// 视频轨框选松开后待操作的选区（菜单动作读取）
    var pendingRange: (t0: Double, t1: Double)?
    var hoverClipID: UUID?
    var hoverEdge: Bool = false
    var waveCacheSignature: String?
    var waveCacheImages: [Int: NSImage] = [:]
    private var trackingArea2: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 几何

    static func contentHeight(laneCount: Int, hasTTS: Bool = false, audioOnly: Bool = false) -> CGFloat {
        var rows = allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly)
        guard let last = rows.popLast() else { return 100 }
        return last.y + last.height + TimelineMetrics.bottomPadding
    }

    static func allRows(laneCount: Int, hasTTS: Bool = false, audioOnly: Bool = false) -> [Row] {
        var rows: [Row] = []
        var y = TimelineMetrics.topPadding
        func push(_ kind: RowKind, _ height: CGFloat) {
            rows.append(Row(kind: kind, y: y, height: height))
            y += height + TimelineMetrics.rowSpacing
        }
        push(.ruler, TimelineMetrics.rulerHeight)
        push(.video, audioOnly ? TimelineMetrics.audioLaneHeight : TimelineMetrics.videoTrackHeight)
        for index in 0..<max(0, laneCount) { push(.audio(index), TimelineMetrics.audioLaneHeight) }
        if hasTTS { push(.ttsLane, TimelineMetrics.audioLaneHeight) }
        if !audioOnly {
            push(.focusLane, TimelineMetrics.effectLaneHeight)
            push(.annotationLane, TimelineMetrics.effectLaneHeight)
        }
        push(.subtitleLane, TimelineMetrics.effectLaneHeight)
        return rows
    }

    static func rowY(for kind: RowKind, laneCount: Int, hasTTS: Bool = false, audioOnly: Bool = false) -> CGFloat {
        allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly).first(where: { $0.kind == kind })?.y ?? 0
    }

    static func rowYRow(for kind: RowKind, laneCount: Int, hasTTS: Bool = false, audioOnly: Bool = false) -> Row {
        allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly).first(where: { $0.kind == kind })
            ?? Row(kind: kind, y: 0, height: 20)
    }

    func row(atY y: CGFloat) -> Row? {
        guard let model else { return nil }
        return Self.allRows(laneCount: model.document.lanes.count, hasTTS: hasTTS, audioOnly: audioOnly)
            .first(where: { y >= $0.y && y < $0.y + $0.height })
    }

    func x(for time: Double) -> CGFloat { CGFloat(time) * CGFloat(pps) }
    func time(forX x: CGFloat) -> Double { Double(x / CGFloat(pps)) }

    // MARK: 悬停

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea2 { removeTrackingArea(trackingArea2) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea2 = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard let model else { return }
        let p = convert(event.locationInWindow, from: nil)
        var newHover: UUID?
        var edge = false
        var newCursor: NSCursor = .arrow
        if let row = row(atY: p.y) {
            switch row.kind {
            case .video:
                for clip in model.document.clips {
                    let start = model.document.timelineStart(ofClip: clip.id)
                    let x0 = x(for: start)
                    let x1 = x(for: start + clip.duration)
                    if p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit {
                        newHover = clip.id
                        edge = abs(p.x - x0) <= TimelineMetrics.edgeHit || abs(p.x - x1) <= TimelineMetrics.edgeHit
                        newCursor = edge ? .resizeLeftRight : (event.modifierFlags.contains(.option) ? .openHand : .arrow)
                        break
                    }
                }
            case .audio(let laneIndex):
                for gain in model.document.audioGains where gain.laneIndex == laneIndex {
                    let x0 = x(for: model.document.timelineTime(forSource: gain.sourceIn))
                    let x1 = x(for: model.document.timelineTime(forSource: gain.sourceOut))
                    if p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit {
                        edge = abs(p.x - x0) <= TimelineMetrics.edgeHit || abs(p.x - x1) <= TimelineMetrics.edgeHit
                        newCursor = edge ? .resizeLeftRight : .openHand
                        break
                    }
                }
            case .focusLane:
                for focus in model.document.focuses {
                    let x0 = x(for: model.document.timelineTime(forSource: focus.sourceIn))
                    let x1 = x(for: model.document.timelineTime(forSource: focus.sourceOut))
                    if p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit {
                        edge = abs(p.x - x0) <= TimelineMetrics.edgeHit || abs(p.x - x1) <= TimelineMetrics.edgeHit
                        newCursor = edge ? .resizeLeftRight : .openHand
                        break
                    }
                }
            case .annotationLane:
                for ann in model.document.annotations {
                    let x0 = x(for: model.document.timelineTime(forSource: ann.sourceIn))
                    let x1 = x(for: model.document.timelineTime(forSource: ann.sourceOut))
                    if p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit {
                        edge = abs(p.x - x0) <= TimelineMetrics.edgeHit || abs(p.x - x1) <= TimelineMetrics.edgeHit
                        newCursor = edge ? .resizeLeftRight : .openHand
                        break
                    }
                }
            case .subtitleLane:
                for cue in model.document.subtitles {
                    let x0 = x(for: model.document.timelineTime(forSource: cue.start))
                    let x1 = x(for: model.document.timelineTime(forSource: cue.end))
                    if p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit {
                        edge = abs(p.x - x0) <= TimelineMetrics.edgeHit || abs(p.x - x1) <= TimelineMetrics.edgeHit
                        newCursor = edge ? .resizeLeftRight : .openHand
                        break
                    }
                }
            default:
                break
            }
        }
        newCursor.set()
        if newHover != hoverClipID || edge != hoverEdge {
            hoverClipID = newHover
            hoverEdge = edge
            needsDisplay = true
        }

        // 视频轨悬停帧预览
        if newHover != nil, !edge,
           let container = enclosingScrollView?.superview as? WorkbenchTimelineContainer {
            let t = time(forX: p.x)
            if let hit = model.document.clip(atTimeline: t) {
                let clipStart = model.document.timelineStart(ofClip: hit.clip.id)
                let sourceT = hit.clip.sourceIn + max(0, min(hit.clip.duration, t - clipStart))
                let point = container.convert(event.locationInWindow, from: nil)
                onHoverFrame?(t, sourceT, point)
            }
        } else {
            onHideHoverFrame?()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverClipID != nil {
            hoverClipID = nil
            hoverEdge = false
            needsDisplay = true
        }
        onHideHoverFrame?()
    }

    override func cursorUpdate(with event: NSEvent) {
        if hoverEdge {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: 右键菜单

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let model else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        guard let row = row(atY: p.y) else { return nil }
        let menu = NSMenu()
        switch row.kind {
        case .video:
            let t = time(forX: p.x)
            if let (clip, _, _) = model.document.clip(atTimeline: t) {
                model.selection = .clip(clip.id)
                let split = NSMenuItem(title: L("在播放头处分割"), action: #selector(menuSplit), keyEquivalent: "")
                split.target = self
                menu.addItem(split)
                let muteTitle = clip.muted ? L("取消片段静音") : L("片段静音")
                let mute = NSMenuItem(title: muteTitle, action: #selector(menuToggleMute), keyEquivalent: "")
                mute.target = self
                menu.addItem(mute)
                if model.document.clips.count > 1 {
                    let delete = NSMenuItem(title: L("删除片段"), action: #selector(menuDeleteClip), keyEquivalent: "")
                    delete.target = self
                    menu.addItem(delete)
                }
            }
        case .audio(let index):
            if let gainID = hitGain(p, laneIndex: index, model: model) {
                model.selection = .audioGain(gainID)
                let gain = model.document.audioGains.first { $0.id == gainID }
                let toggleTitle = (gain?.volume ?? 1) == 0 ? L("恢复音量") : L("静音此段")
                let toggle = NSMenuItem(title: toggleTitle, action: #selector(menuToggleGain), keyEquivalent: "")
                toggle.representedObject = gainID
                toggle.target = self
                menu.addItem(toggle)
                let delete = NSMenuItem(title: L("删除音量段"), action: #selector(menuDeleteGain), keyEquivalent: "")
                delete.representedObject = gainID
                delete.target = self
                menu.addItem(delete)
            } else {
                model.selection = .lane(index)
                let lane = model.document.lanes.indices.contains(index) ? model.document.lanes[index] : nil
                let title = (lane?.muted ?? false) ? L("取消静音") : L("整轨静音")
                let item = NSMenuItem(title: title, action: #selector(menuToggleLaneMute(_:)), keyEquivalent: "")
                item.tag = index
                item.target = self
                menu.addItem(item)
            }
        case .ttsLane:
            model.selection = .ttsLane
            let muteTitle = model.document.ttsMuted ? L("取消静音") : L("静音配音")
            let muteItem = NSMenuItem(title: muteTitle, action: #selector(menuToggleTTSMute), keyEquivalent: "")
            muteItem.target = self
            menu.addItem(muteItem)
            let clearItem = NSMenuItem(title: L("清除配音"), action: #selector(menuClearTTS), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        case .focusLane:
            if let focus = hitEffect(p, isFocus: true, model: model) {
                model.selection = .focus(focus)
                let item = NSMenuItem(title: L("删除聚焦"), action: #selector(menuDeleteFocus), keyEquivalent: "")
                item.representedObject = focus
                item.target = self
                menu.addItem(item)
            }
        case .annotationLane:
            if let annotation = hitEffect(p, isFocus: false, model: model) {
                model.selection = .annotation(annotation)
                let item = NSMenuItem(title: L("删除标注段"), action: #selector(menuDeleteAnnotation), keyEquivalent: "")
                item.representedObject = annotation
                item.target = self
                menu.addItem(item)
            }
        default:
            return nil
        }
        return menu.items.isEmpty ? nil : menu
    }

    private func hitEffect(_ p: NSPoint, isFocus: Bool, model: WorkbenchViewModel) -> UUID? {
        let document = model.document
        let items: [(id: UUID, startIn: Double, startOut: Double)] = isFocus
            ? document.focuses.map { ($0.id, $0.sourceIn, $0.sourceOut) }
            : document.annotations.map { ($0.id, $0.sourceIn, $0.sourceOut) }
        for item in items {
            let x0 = x(for: document.timelineTime(forSource: item.startIn))
            let x1 = x(for: document.timelineTime(forSource: item.startOut))
            if p.x >= x0, p.x <= x1 { return item.id }
        }
        return nil
    }

    private func hitGain(_ p: NSPoint, laneIndex: Int, model: WorkbenchViewModel) -> UUID? {
        for gain in model.document.audioGains where gain.laneIndex == laneIndex {
            let x0 = x(for: model.document.timelineTime(forSource: gain.sourceIn))
            let x1 = x(for: model.document.timelineTime(forSource: gain.sourceOut))
            if p.x >= x0, p.x <= x1 { return gain.id }
        }
        return nil
    }

    @objc private func menuSplit() { model?.splitAtPlayhead() }
    @objc private func menuToggleMute() {
        guard let model, case .clip(let id)? = model.selection else { return }
        model.toggleClipMute(id)
    }
    @objc private func menuDeleteClip() {
        guard let model, case .clip(let id)? = model.selection else { return }
        model.deleteClip(id)
    }
    @objc private func menuToggleLaneMute(_ sender: NSMenuItem) {
        model?.toggleLaneMute(sender.tag)
    }
    @objc private func menuToggleTTSMute() {
        model?.toggleTTSMute()
    }
    @objc private func menuClearTTS() {
        model?.clearTTS()
    }
    @objc private func menuDeleteFocus(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        model?.removeFocus(id)
    }
    @objc private func menuDeleteAnnotation(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        model?.removeAnnotation(id)
    }
    @objc private func menuToggleGain(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        model?.toggleGainMute(id)
    }
    @objc private func menuDeleteGain(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        model?.removeGain(id)
    }
}
