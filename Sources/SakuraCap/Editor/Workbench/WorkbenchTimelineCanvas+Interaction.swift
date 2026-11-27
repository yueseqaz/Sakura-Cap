import AppKit

extension WorkbenchTimelineCanvas {
    override func mouseDown(with event: NSEvent) {
        guard let model else { return }
        onHideHoverFrame?()
        let p = convert(event.locationInWindow, from: nil)
        dragLastX = p.x
        guard let row = row(atY: p.y) else { return }

        switch row.kind {
        case .ruler:
            drag = .scrub
            model.beginScrub()
            model.seek(to: time(forX: p.x))
        case .video:
            handleVideoMouseDown(p, event: event, model: model)
        case .audio(let index):
            handleAudioMouseDown(p, laneIndex: index, model: model)
        case .ttsLane:
            handleTTSMouseDown(p, model: model)
        case .focusLane:
            if !handleEffectMouseDown(p, model: model, isFocus: true) {
                beginCreateRange(.focusLane, at: p, model: model)
            }
        case .annotationLane:
            if !handleEffectMouseDown(p, model: model, isFocus: false) {
                beginCreateRange(.annotationLane, at: p, model: model)
            }
        case .subtitleLane:
            handleCueMouseDown(p, model: model)
        }
    }

    /// 开始拖拽创建：先按下锚点，拖动中画预览，松开时生成段
    private func beginCreateRange(_ kind: RowKind, at p: NSPoint, model: WorkbenchViewModel) {
        model.beginScrub()
        drag = .createRange(kind)
        createAnchor = time(forX: p.x)
        createCurrent = createAnchor
        needsDisplay = true
    }

    private func handleVideoMouseDown(_ p: NSPoint, event: NSEvent, model: WorkbenchViewModel) {
        let document = model.document
        // 找命中片段
        for clip in document.clips {
            let start = document.timelineStart(ofClip: clip.id)
            let x0 = x(for: start)
            let x1 = x(for: start + clip.duration)
            guard p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit else { continue }
            model.selection = .clip(clip.id)
            let t = time(forX: p.x)
            // 边缘 → 裁剪；内部 → 排序拖动
            if abs(p.x - x0) <= TimelineMetrics.edgeHit {
                drag = .trimLeft(clip.id)
                model.beginUndoableDrag()
                model.beginScrub()
                model.seek(to: start)
                needsDisplay = true
                return
            }
            if abs(p.x - x1) <= TimelineMetrics.edgeHit {
                drag = .trimRight(clip.id)
                model.beginUndoableDrag()
                model.beginScrub()
                model.seek(to: start + clip.duration)
                needsDisplay = true
                return
            }
            if t >= start, t <= start + clip.duration {
                if event.modifierFlags.contains(.option) {
                    // ⌥ + 拖动保留原来的排序语义，并暂停播放头保持跟手
                    drag = .moveClip(clip.id)
                    dragInsertIndex = nil
                    model.beginScrub()
                    NSCursor.closedHand.set()
                    needsDisplay = true
                    return
                }
                // 普通拖动 = 框选时间范围，松开后弹出删除/静音/淡入淡出菜单
                drag = .videoRangeSelect
                createAnchor = time(forX: p.x)
                createCurrent = createAnchor
                model.beginScrub() // 拖选中暂停播放
                needsDisplay = true
                return
            }
        }
        // 空白：取消选择并定位
        model.selection = nil
        model.beginScrub()
        model.seek(to: time(forX: p.x))
    }

    /// 特效段命中：边缘 → 拉伸；内部 → 选中并进入编辑。返回是否命中任何段。
    private func handleEffectMouseDown(_ p: NSPoint, model: WorkbenchViewModel, isFocus: Bool) -> Bool {
        let document = model.document
        let items: [(id: UUID, startIn: Double, startOut: Double)] = isFocus
            ? document.focuses.map { ($0.id, $0.sourceIn, $0.sourceOut) }
            : document.annotations.map { ($0.id, $0.sourceIn, $0.sourceOut) }
        for item in items {
            let x0 = x(for: document.timelineTime(forSource: item.startIn))
            let x1 = x(for: document.timelineTime(forSource: item.startOut))
            guard p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit else { continue }
            if abs(p.x - x0) <= TimelineMetrics.edgeHit {
                model.selection = isFocus ? .focus(item.id) : .annotation(item.id)
                drag = .effectEdge(item.id, isFocus: isFocus, left: true)
                model.beginUndoableDrag()
                model.beginScrub()
                return true
            }
            if abs(p.x - x1) <= TimelineMetrics.edgeHit {
                model.selection = isFocus ? .focus(item.id) : .annotation(item.id)
                drag = .effectEdge(item.id, isFocus: isFocus, left: false)
                model.beginUndoableDrag()
                model.beginScrub()
                return true
            }
            if p.x > x0, p.x < x1 {
                drag = .effectMove(item.id, isFocus: isFocus)
                model.beginUndoableDrag()
                model.beginScrub()
                if isFocus { model.beginFocusEdit(item.id) } else { model.beginAnnotationSelection(item.id) }
                return true
            }
        }
        return false
    }

    /// 音频轨命中：音量段边缘 → 拉伸；段内 → 选中/移动；空白 → 拖拽创建音量段
    private func handleAudioMouseDown(_ p: NSPoint, laneIndex: Int, model: WorkbenchViewModel) {
        let document = model.document
        let gains = document.audioGains.filter { $0.laneIndex == laneIndex }
        for gain in gains {
            let x0 = x(for: document.timelineTime(forSource: gain.sourceIn))
            let x1 = x(for: document.timelineTime(forSource: gain.sourceOut))
            guard p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit else { continue }
            model.selection = .audioGain(gain.id)
            if abs(p.x - x0) <= TimelineMetrics.edgeHit {
                drag = .gainEdge(gain.id, left: true)
                model.beginUndoableDrag()
                model.beginScrub()
                return
            }
            if abs(p.x - x1) <= TimelineMetrics.edgeHit {
                drag = .gainEdge(gain.id, left: false)
                model.beginUndoableDrag()
                model.beginScrub()
                return
            }
            if p.x > x0, p.x < x1 {
                drag = .gainMove(gain.id)
                model.beginUndoableDrag()
                model.beginScrub()
                return
            }
        }
        // 空白：点选轨道 + 拖拽创建音量段
        model.selection = .lane(laneIndex)
        beginCreateRange(.audio(laneIndex), at: p, model: model)
    }

    private func handleTTSMouseDown(_ p: NSPoint, model: WorkbenchViewModel) {
        let total = model.timelineDuration > 0 ? model.timelineDuration : model.duration
        for placed in model.document.placedTTSSegments(totalDuration: total) {
            let x0 = x(for: placed.start)
            let x1 = x(for: placed.start + placed.duration)
            if p.x >= x0, p.x <= x1 {
                model.selection = .cue(placed.segment.cueID)
                needsDisplay = true
                return
            }
        }
        model.selection = .ttsLane
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let model else { return }
        autoscroll(with: event)
        let p = convert(event.locationInWindow, from: nil)
        let dt = time(forX: p.x - dragLastX)
        dragLastX = p.x
        let document = model.document

        switch drag {
        case .scrub:
            model.seek(to: time(forX: p.x))

        case .trimLeft(let id):
            guard let clip = document.clips.first(where: { $0.id == id }) else { return }
            let start = document.timelineStart(ofClip: id)
            let raw = time(forX: p.x)
            let snapped = snap(raw, excluding: id, model: model)
            let newIn = max(0, min(clip.sourceOut - 0.05, snapped - start))
            model.updateClipRange(id: id, sourceIn: newIn, sourceOut: clip.sourceOut)
            model.seek(to: max(start, snapped))
            needsDisplay = true

        case .trimRight(let id):
            guard let clip = document.clips.first(where: { $0.id == id }) else { return }
            let start = document.timelineStart(ofClip: id)
            let raw = time(forX: p.x)
            let snapped = snap(raw, excluding: id, model: model)
            let newOut = min(model.duration, max(clip.sourceIn + 0.05, snapped - start + clip.sourceIn))
            model.updateClipRange(id: id, sourceIn: clip.sourceIn, sourceOut: newOut)
            model.seek(to: max(start, min(document.duration, snapped)))
            needsDisplay = true

        case .moveClip(let id):
            let t = time(forX: p.x)
            let index = insertionIndex(forDraggedID: id, atTime: t, model: model)
            if index != dragInsertIndex {
                dragInsertIndex = index
                needsDisplay = true
            }

        case .effectMove(let id, let isFocus):
            shiftEffect(id: id, isFocus: isFocus, delta: dt, model: model)

        case .effectEdge(let id, let isFocus, let left):
            stretchEffect(id: id, isFocus: isFocus, left: left, atTimeline: time(forX: p.x), model: model)
            needsDisplay = true

        case .gainMove(let id):
            shiftGain(id: id, delta: dt, model: model)

        case .gainEdge(let id, let left):
            stretchGain(id: id, left: left, atTimeline: time(forX: p.x), model: model)
            needsDisplay = true

        case .cueEdge(let id, let left):
            stretchCue(id: id, left: left, atTimeline: time(forX: p.x), model: model)

        case .cueMove(let id):
            model.shiftCue(id: id, delta: dt)
            needsDisplay = true

        case .createRange:
            createCurrent = max(0, min(model.duration, time(forX: p.x)))
            needsDisplay = true

        case .videoRangeSelect:
            createCurrent = max(0, min(model.duration, time(forX: p.x)))
            needsDisplay = true

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let model else { return }
        switch drag {
        case .trimLeft, .trimRight:
            model.endTrim()
        case .moveClip(let id):
            if let index = dragInsertIndex {
                model.moveClip(id: id, toIndex: index)
            }
            dragInsertIndex = nil
        case .effectMove, .effectEdge:
            model.refreshOverlays()
            needsDisplay = true
        case .gainMove, .gainEdge, .cueEdge, .cueMove:
            needsDisplay = true
        case .createRange(let kind):
            commitCreateRange(kind, model: model)
        case .videoRangeSelect:
            commitVideoRangeSelect(event: event, model: model)
        default:
            break
        }
        drag = .none
        needsDisplay = true
    }

    /// 松手：把拖出的范围变成对应的段（聚焦/标注/音量段）
    private func commitCreateRange(_ kind: RowKind, model: WorkbenchViewModel) {
        let a = max(0, min(model.duration, min(createAnchor, createCurrent)))
        let b = max(0, min(model.duration, max(createAnchor, createCurrent)))
        guard b - a >= 0.2 else { return }
        switch kind {
        case .focusLane:
            model.createFocusRange(timelineStart: a, timelineEnd: b)
        case .annotationLane:
            model.createAnnotationRange(timelineStart: a, timelineEnd: b)
        case .audio(let laneIndex):
            model.createGainRange(laneIndex: laneIndex, timelineStart: a, timelineEnd: b)
        case .subtitleLane:
            if let s = model.document.sourceTime(atTimeline: a),
               let e = model.document.sourceTime(atTimeline: b), e > s {
                model.addCue(start: s, end: e)
            }
        default:
            break
        }
    }

    /// 视频轨框选松开：有效选区（至少拖动 5pt）才弹出删除/静音/淡入淡出菜单；否则按普通点击处理
    private func commitVideoRangeSelect(event: NSEvent, model: WorkbenchViewModel) {
        let a = max(0, min(model.duration, min(createAnchor, createCurrent)))
        let b = max(0, min(model.duration, max(createAnchor, createCurrent)))
        guard abs(x(for: b) - x(for: a)) >= 5, b - a >= 0.05 else { return } // 视为点击：mousedown 已选中片段
        pendingRange = (t0: a, t1: b)
        let muted = model.timelineRangeIsMuted(a, b)
        let menu = NSMenu()
        for (title, action) in [
            (L("删除选区"), #selector(rangeDeleteTapped)),
            (muted ? L("选区取消静音") : L("选区静音"), #selector(rangeMuteTapped)),
            (L("选区淡入淡出 0.5 秒"), #selector(rangeFadeTapped)),
            (L("清除选区淡入淡出"), #selector(rangeClearFadeTapped)),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func rangeDeleteTapped() {
        guard let model, let range = pendingRange else { return }
        model.deleteTimelineRange(range.t0, range.t1)
    }

    @objc private func rangeMuteTapped() {
        guard let model, let range = pendingRange else { return }
        model.setTimelineRangeMuted(range.t0, range.t1,
                                    muted: !model.timelineRangeIsMuted(range.t0, range.t1))
    }

    @objc private func rangeFadeTapped() {
        guard let model, let range = pendingRange else { return }
        model.setTimelineRangeFade(range.t0, range.t1, value: 0.5)
    }

    @objc private func rangeClearFadeTapped() {
        guard let model, let range = pendingRange else { return }
        model.setTimelineRangeFade(range.t0, range.t1, value: 0)
    }

    /// 字幕轨命中：边缘 → 拖动调时；内部 → 整体移动；空白 → 拖拽创建新字幕
    private func handleCueMouseDown(_ p: NSPoint, model: WorkbenchViewModel) {
        let document = model.document
        for cue in document.subtitles {
            let x0 = x(for: document.timelineTime(forSource: cue.start))
            let x1 = x(for: document.timelineTime(forSource: cue.end))
            guard p.x >= x0 - TimelineMetrics.edgeHit, p.x <= x1 + TimelineMetrics.edgeHit else { continue }
            model.selection = .cue(cue.id)
            if abs(p.x - x0) <= TimelineMetrics.edgeHit {
                drag = .cueEdge(cue.id, left: true)
                model.beginUndoableDrag()
                model.beginScrub()
            } else if abs(p.x - x1) <= TimelineMetrics.edgeHit {
                drag = .cueEdge(cue.id, left: false)
                model.beginUndoableDrag()
                model.beginScrub()
            } else {
                drag = .cueMove(cue.id)
                model.beginUndoableDrag()
                model.beginScrub()
            }
            needsDisplay = true
            return
        }
        beginCreateRange(.subtitleLane, at: p, model: model)
    }

    private func stretchCue(id: UUID, left: Bool, atTimeline t: Double, model: WorkbenchViewModel) {
        let clamped = max(0, min(model.timelineDuration, t))
        guard let cue = model.document.subtitles.first(where: { $0.id == id }),
              let source = model.document.sourceTime(atTimeline: clamped) else { return }
        if left {
            model.updateCueRange(id: id, start: source, end: cue.end)
        } else {
            model.updateCueRange(id: id, start: cue.start, end: source)
        }
        needsDisplay = true
    }

    private func shiftGain(id: UUID, delta: Double, model: WorkbenchViewModel) {
        let duration = model.duration
        guard duration > 0,
              let index = model.document.audioGains.firstIndex(where: { $0.id == id }) else { return }
        var gain = model.document.audioGains[index]
        let length = gain.sourceOut - gain.sourceIn
        let newIn = max(0, min(duration - length, gain.sourceIn + delta))
        gain.sourceIn = newIn
        gain.sourceOut = newIn + length
        model.updateGain(gain)
        needsDisplay = true
    }

    private func stretchGain(id: UUID, left: Bool, atTimeline t: Double, model: WorkbenchViewModel) {
        guard let source = model.document.sourceTime(atTimeline: max(0, t)),
              let index = model.document.audioGains.firstIndex(where: { $0.id == id }) else { return }
        var gain = model.document.audioGains[index]
        if left {
            gain.sourceIn = max(0, min(gain.sourceOut - 0.2, source))
        } else {
            gain.sourceOut = max(gain.sourceIn + 0.2, min(model.media?.duration ?? gain.sourceOut, source))
        }
        model.updateGain(gain)
    }

    // MARK: 特效拖拽（源时间 ↔ 时间轴投影）

    private func shiftEffect(id: UUID, isFocus: Bool, delta: Double, model: WorkbenchViewModel) {
        let duration = model.duration
        guard duration > 0 else { return }
        if isFocus, let index = model.document.focuses.firstIndex(where: { $0.id == id }) {
            var effect = model.document.focuses[index]
            let length = effect.sourceOut - effect.sourceIn
            var newIn = max(0, min(duration - length, effect.sourceIn + delta))
            newIn = max(0, min(duration - length, newIn))
            effect.sourceIn = newIn
            effect.sourceOut = newIn + length
            model.updateFocus(effect)
        } else if let index = model.document.annotations.firstIndex(where: { $0.id == id }) {
            var segment = model.document.annotations[index]
            let length = segment.sourceOut - segment.sourceIn
            let newIn = max(0, min(duration - length, segment.sourceIn + delta))
            segment.sourceIn = newIn
            segment.sourceOut = newIn + length
            model.updateAnnotationRange(segment)
        }
        needsDisplay = true
    }

    private func stretchEffect(id: UUID, isFocus: Bool, left: Bool, atTimeline t: Double, model: WorkbenchViewModel) {
        guard let source = model.document.sourceTime(atTimeline: max(0, t)) else { return }
        if isFocus, let index = model.document.focuses.firstIndex(where: { $0.id == id }) {
            var effect = model.document.focuses[index]
            if left {
                effect.sourceIn = max(0, min(effect.sourceOut - 0.1, source))
            } else {
                effect.sourceOut = max(effect.sourceIn + 0.1, min(model.media?.duration ?? effect.sourceOut, source))
            }
            model.updateFocus(effect)
        } else if let index = model.document.annotations.firstIndex(where: { $0.id == id }) {
            var segment = model.document.annotations[index]
            if left {
                segment.sourceIn = max(0, min(segment.sourceOut - 0.1, source))
            } else {
                segment.sourceOut = max(segment.sourceIn + 0.1, min(model.media?.duration ?? segment.sourceOut, source))
            }
            model.updateAnnotationRange(segment)
        }
    }

    // MARK: 吸附与排序

    /// 吸附到播放头 / 其他片段边缘 / 文档首尾；返回吸附后的时间
    private func snap(_ raw: Double, excluding id: UUID, model: WorkbenchViewModel) -> Double {
        let threshold = Double(TimelineMetrics.snapPixels / CGFloat(pps))
        var candidates: [Double] = [0, model.duration, model.currentTime]
        for clip in model.document.clips where clip.id != id {
            candidates.append(model.document.timelineStart(ofClip: clip.id))
            candidates.append(model.document.timelineStart(ofClip: clip.id) + clip.duration)
        }
        guard let nearest = candidates.min(by: { abs($0 - raw) < abs($1 - raw) }),
              abs(nearest - raw) <= threshold else { return raw }
        return nearest
    }

    private func insertionIndex(forDraggedID id: UUID, atTime t: Double, model: WorkbenchViewModel) -> Int {
        var index = 0
        var acc = 0.0
        for clip in model.document.clips where clip.id != id {
            if t > acc + clip.duration / 2 { index += 1 }
            acc += clip.duration
        }
        return index
    }

    func insertionLineX(index: Int, model: WorkbenchViewModel) -> CGFloat {
        var acc = 0.0
        var seen = 0
        for clip in model.document.clips where clip.id != dragCurrentID() {
            if seen == index { break }
            acc += clip.duration
            seen += 1
        }
        return x(for: acc)
    }

    private func dragCurrentID() -> UUID? {
        if case .moveClip(let id) = drag { return id }
        return nil
    }
}
