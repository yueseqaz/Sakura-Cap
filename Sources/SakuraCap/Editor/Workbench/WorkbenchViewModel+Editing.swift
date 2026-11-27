import AVFoundation
import AppKit

extension WorkbenchViewModel {
    // MARK: - 片段操作

    var canSplit: Bool {
        guard let (clip, _, start) = document.clip(atTimeline: currentTime) else { return false }
        let local = currentTime - start
        return local > 0.05 && local < clip.duration - 0.05
    }

    func splitAtPlayhead() {
        guard let (clip, _, _) = document.clip(atTimeline: currentTime),
              split(at: currentTime) else { return }
        selection = .clip(clip.id)
    }

    /// 在指定时间轴时间处分割（离片段两端 >0.05s 才生效），用于时间轴框选操作
    @discardableResult
    func split(at timelineTime: Double) -> Bool {
        guard splitInPlace(at: timelineTime) else { return false }
        rebuildTimeline()
        return true
    }

    /// 分割本体：不压撤销、不重建（供批量操作共享同一次撤销快照）
    @discardableResult
    private func splitInPlace(at timelineTime: Double) -> Bool {
        guard let (clip, index, start) = document.clip(atTimeline: timelineTime) else { return false }
        let local = timelineTime - start
        guard local > 0.05, local < clip.duration - 0.05 else { return false }
        let mid = clip.sourceIn + local
        var left = clip
        left.sourceOut = mid
        left.fadeOut = 0
        var right = WorkbenchClip(sourceIn: mid, sourceOut: clip.sourceOut)
        right.muted = clip.muted
        right.volume = clip.volume
        right.fadeIn = 0
        document.clips[index] = left
        document.clips.insert(right, at: index + 1)
        return true
    }

    /// 完全落在时间轴 [lo, hi] 内的片段（不修改文档；菜单标签用或分割后调用）
    private func clipIDsInsideTimelineRange(_ lo: Double, _ hi: Double) -> [UUID] {
        var ids: [UUID] = []
        var cursor = 0.0
        for clip in document.clips {
            let start = cursor
            cursor += clip.duration
            if start >= lo - 0.001, cursor <= hi + 0.001 { ids.append(clip.id) }
        }
        return ids
    }

    /// 选区批量变更骨架：两端分割 → 对完全落入选区的片段应用变更 → 选中第一段 → 重建。
    /// 一次撤销快照；返回受影响片段 id。
    @discardableResult
    private func mutateTimelineRange(_ t0: Double, _ t1: Double, mutate: (inout WorkbenchClip) -> Void) -> [UUID] {
        guard duration > 0 else { return [] }
        let lo = min(t0, t1), hi = max(t0, t1)
        guard hi - lo >= 0.05 else { return [] }
        pushUndo()
        splitInPlace(at: lo)
        splitInPlace(at: hi)
        let ids = clipIDsInsideTimelineRange(lo, hi)
        guard !ids.isEmpty else {
            rebuildTimeline()
            return []
        }
        for id in ids {
            if let index = document.clips.firstIndex(where: { $0.id == id }) {
                mutate(&document.clips[index])
            }
        }
        selection = .clip(ids[0])
        rebuildTimeline()
        return ids
    }

    /// 删除时间轴选区（两端先分割，选区内片段全部移除）
    func deleteTimelineRange(_ t0: Double, _ t1: Double) {
        guard duration > 0 else { return }
        let lo = min(t0, t1), hi = max(t0, t1)
        guard hi - lo >= 0.05 else { return }
        pushUndo()
        splitInPlace(at: lo)
        splitInPlace(at: hi)
        let ids = clipIDsInsideTimelineRange(lo, hi)
        guard !ids.isEmpty else {
            rebuildTimeline()
            return
        }
        guard document.clips.count > ids.count else {
            status = L("至少保留一个片段")
            rebuildTimeline()
            return
        }
        for id in ids {
            if let index = document.clips.firstIndex(where: { $0.id == id }) {
                let clip = document.clips.remove(at: index)
                document.removeEffects(inside: clip.sourceIn, sourceOut: clip.sourceOut)
            }
        }
        if case .clip(let id) = selection, ids.contains(id) {
            selection = document.clips.first.map { .clip($0.id) }
        }
        rebuildTimeline()
    }

    /// 选区内片段统一（取消）静音
    func setTimelineRangeMuted(_ t0: Double, _ t1: Double, muted: Bool) {
        _ = mutateTimelineRange(t0, t1) { $0.muted = muted }
    }

    /// 选区内片段统一设置淡入淡出（秒）；0 = 清除
    func setTimelineRangeFade(_ t0: Double, _ t1: Double, value: Double) {
        _ = mutateTimelineRange(t0, t1) { $0.fadeIn = value; $0.fadeOut = value }
    }

    /// 选区内片段当前是否全部静音（只读，供菜单标签判断）
    func timelineRangeIsMuted(_ t0: Double, _ t1: Double) -> Bool {
        var any = false
        for id in clipIDsInsideTimelineRange(min(t0, t1), max(t0, t1)) {
            any = true
            if let clip = document.clips.first(where: { $0.id == id }), !clip.muted { return false }
        }
        return any
    }

    func deleteClip(_ id: UUID) {
        guard document.clips.count > 1 else {
            status = L("至少保留一个片段")
            return
        }
        guard let index = document.clips.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        let clip = document.clips.remove(at: index)
        document.removeEffects(inside: clip.sourceIn, sourceOut: clip.sourceOut)
        if selection == .clip(id) { selection = document.clips.first.map { .clip($0.id) } }
        rebuildTimeline()
    }

    /// 裁剪开始：压入撤销快照（拖动过程不再压）
    func beginTrim() { pushUndo() }

    /// 各类拖拽（裁剪/特效）统一在起始时压撤销快照
    func beginUndoableDrag() { pushUndo() }

    /// 裁剪拖动中：只改文档刷新时间轴，播放时间线等拖完再重建
    func updateClipRange(id: UUID, sourceIn: Double, sourceOut: Double) {
        guard let index = document.clips.firstIndex(where: { $0.id == id }),
              let mediaDuration = media?.duration, mediaDuration > 0 else { return }
        var inValue = max(0, min(sourceIn, mediaDuration))
        var outValue = max(0, min(sourceOut, mediaDuration))
        if outValue - inValue < 0.05 {
            if inValue == document.clips[index].sourceIn {
                outValue = inValue + 0.05
            } else {
                inValue = outValue - 0.05
            }
        }
        document.clips[index].sourceIn = inValue
        document.clips[index].sourceOut = outValue
    }

    /// 裁剪结束：重建时间线
    func endTrim() { rebuildTimeline() }

    /// 拖动排序：把片段移到目标下标（目标下标按「移除后」的数组计）
    func moveClip(id: UUID, toIndex target: Int) {
        guard let index = document.clips.firstIndex(where: { $0.id == id }) else { return }
        let clamped = max(0, min(target, document.clips.count - 1))
        guard clamped != index else { return }
        pushUndo()
        let clip = document.clips.remove(at: index)
        document.clips.insert(clip, at: clamped)
        rebuildTimeline()
    }

    /// 片段整体音量（连续调节不压撤销；创建/分割时已压过）
    func setClipVolume(_ value: Double, forClip id: UUID) {
        guard let index = document.clips.firstIndex(where: { $0.id == id }) else { return }
        document.clips[index].volume = max(0, min(2, value))
        refreshOverlays()
    }

    func toggleClipMute(_ id: UUID) {
        guard let index = document.clips.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        document.clips[index].muted.toggle()
        refreshOverlays()
    }

    func setClipFade(_ kind: FadeKind, _ value: Double, forClip id: UUID) {
        guard let index = document.clips.firstIndex(where: { $0.id == id }) else { return }
        let maxFade = document.clips[index].duration / 2
        switch kind {
        case .in: document.clips[index].fadeIn = max(0, min(maxFade, value))
        case .out: document.clips[index].fadeOut = max(0, min(maxFade, value))
        }
        refreshOverlays()
    }

    // MARK: - 音轨操作

    func setLaneVolume(_ volume: Double, lane index: Int) {
        guard document.lanes.indices.contains(index) else { return }
        document.lanes[index].volume = max(0, min(1, volume))
        refreshOverlays()
    }

    func toggleLaneMute(_ index: Int) {
        guard document.lanes.indices.contains(index) else { return }
        pushUndo()
        document.lanes[index].muted.toggle()
        refreshOverlays()
    }

    // MARK: - 聚焦特效（时间轴上拖拽创建，两端夹点 = sourceIn/Out）

    func createFocusRange(timelineStart: Double, timelineEnd: Double) {
        guard let sIn = document.sourceTime(atTimeline: timelineStart),
              let sOut = document.sourceTime(atTimeline: timelineEnd) else { return }
        pushUndo()
        let effect = WorkbenchFocus(id: UUID(), sourceIn: sIn,
                                    sourceOut: max(sIn + 0.2, sOut))
        document.focuses.append(effect)
        beginFocusEdit(effect.id)
    }

    func updateFocus(_ focus: WorkbenchFocus) {
        guard let index = document.focuses.firstIndex(where: { $0.id == focus.id }) else { return }
        document.focuses[index] = focus
        if editingFocusID == nil { refreshOverlays() }
    }

    func beginFocusEdit(_ id: UUID) {
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        beginScrub()
        editingFocusID = id
        selection = .focus(id)
        refreshOverlays()
    }

    /// 放大倍数（滑杆连续调节，不压撤销；创建段时已压过一次）
    func setFocusZoom(_ value: Double, id: UUID) {
        guard let index = document.focuses.firstIndex(where: { $0.id == id }) else { return }
        document.focuses[index].zoom = max(1, min(6, value))
        refreshOverlays()
    }

    /// 预览画面上自由框选的矩形（归一化，左上原点），拖动中实时生效
    func updateFocusRect(_ rect: CGRect) {
        guard let editingFocusID,
              let index = document.focuses.firstIndex(where: { $0.id == editingFocusID }) else { return }
        var r = rect
        r.size.width = max(WorkbenchFocus.minSide, min(1, r.size.width))
        r.size.height = max(WorkbenchFocus.minSide, min(1, r.size.height))
        r.origin.x = max(0, min(1 - r.size.width, r.origin.x))
        r.origin.y = max(0, min(1 - r.size.height, r.origin.y))
        document.focuses[index].rect = r
    }

    func finishFocusEdit() {
        editingFocusID = nil
        refreshOverlays()
    }

    func removeFocus(_ id: UUID) {
        guard document.focuses.contains(where: { $0.id == id }) else { return }
        pushUndo()
        document.focuses.removeAll { $0.id == id }
        if editingFocusID == id { editingFocusID = nil }
        if selection == .focus(id) { selection = nil }
        refreshOverlays()
    }

    // MARK: - 音量段（音频轨上拖拽创建：就地静音 / 降音量）

    func createGainRange(laneIndex: Int, timelineStart: Double, timelineEnd: Double) {
        guard document.lanes.indices.contains(laneIndex),
              let sIn = document.sourceTime(atTimeline: timelineStart),
              let sOut = document.sourceTime(atTimeline: timelineEnd) else { return }
        pushUndo()
        let gain = WorkbenchAudioGain(id: UUID(), laneIndex: laneIndex,
                                      sourceIn: sIn, sourceOut: max(sIn + 0.2, sOut),
                                      volume: 0)
        document.audioGains.append(gain)
        selection = .audioGain(gain.id)
        refreshOverlays()
    }

    func updateGain(_ gain: WorkbenchAudioGain) {
        guard let index = document.audioGains.firstIndex(where: { $0.id == gain.id }) else { return }
        document.audioGains[index] = gain
        refreshOverlays()
    }

    /// 音量滑杆连续拖动，不压撤销（创建时已压过一次）
    func setGainVolume(_ volume: Double, id: UUID) {
        guard let index = document.audioGains.firstIndex(where: { $0.id == id }) else { return }
        document.audioGains[index].volume = max(0, min(1, volume))
        refreshOverlays()
    }

    /// 静音 ⇄ 恢复原音量（50%）
    func toggleGainMute(_ id: UUID) {
        guard let index = document.audioGains.firstIndex(where: { $0.id == id }) else { return }
        pushUndo()
        document.audioGains[index].volume = document.audioGains[index].volume == 0 ? 0.5 : 0
        refreshOverlays()
    }

    func removeGain(_ id: UUID) {
        guard document.audioGains.contains(where: { $0.id == id }) else { return }
        pushUndo()
        document.audioGains.removeAll { $0.id == id }
        if selection == .audioGain(id) { selection = nil }
        refreshOverlays()
    }

    // MARK: - 标注特效（时间轴上拖拽创建）

    func createAnnotationRange(timelineStart: Double, timelineEnd: Double) {
        guard let sIn = document.sourceTime(atTimeline: timelineStart),
              let sOut = document.sourceTime(atTimeline: timelineEnd) else { return }
        pushUndo()
        let segment = WorkbenchAnnotation(id: UUID(), sourceIn: sIn,
                                          sourceOut: max(sIn + 0.2, sOut))
        document.annotations.append(segment)
        beginAnnotationSelection(segment.id)
    }

    func beginAnnotationSelection(_ id: UUID) {
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        if editingFocusID != nil { finishFocusEdit() }
        beginScrub()
        editingAnnotationID = id
        selection = .annotation(id)
        if let segment = document.annotations.first(where: { $0.id == id }) {
            annotationCanvas.loadAnnotations(segment.marks)
            annotationCanvas.baseImage = nil
            annotationCanvas.showsBaseImage = false
            annotationCanvas.tool = annotationTool
            annotationCanvas.mosaicStyle = annotationMosaicStyle
            annotationCanvas.mosaicStrength = annotationMosaicStrength
            annotationCanvas.color = annotationColor
            annotationCanvas.lineWidth = annotationLineWidth
            annotationCanvas.shapeFilled = annotationShapeFilled
            annotationCanvas.onChange = { [weak self] in self?.objectWillChange.send() }
            seek(to: document.timelineTime(forSource: (segment.sourceIn + segment.sourceOut) / 2),
                 updateTimeline: true)
        }
        refreshOverlays()
        Task { await loadAnnotationFrame(for: id, at: currentTime) }
    }

    private func loadAnnotationFrame(for id: UUID, at timelineSeconds: Double) async {
        guard let media,
              let segment = document.annotations.first(where: { $0.id == id }) else { return }
        let generator = AVAssetImageGenerator(asset: media.asset)
        generator.appliesPreferredTrackTransform = true
        if let comp = WorkbenchEngine.videoComposition(document: document, base: media.asset,
                                                       renderSize: videoSize, excluding: id) {
            generator.videoComposition = comp
        }
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // 标注锚定源时间：取段中点的源帧
        let sourceSeconds = (segment.sourceIn + segment.sourceOut) / 2
        let frame = try? await generator.image(at: CMTime(seconds: sourceSeconds, preferredTimescale: 600)).image
        guard editingAnnotationID == id else { return }
        annotationCanvas.baseImage = frame
        annotationCanvas.showsBaseImage = false
    }

    func finishAnnotationSelection(commit: Bool = true) {
        guard editingAnnotationID != nil else { return }
        if commit {
            annotationCanvas.finishTextEditing()
            if let id = editingAnnotationID,
               let index = document.annotations.firstIndex(where: { $0.id == id }),
               document.annotations[index].marks != annotationCanvas.annotations {
                pushUndo()
                document.annotations[index].marks = annotationCanvas.annotations
            }
        }
        editingAnnotationID = nil
        annotationCanvas.baseImage = nil
        refreshOverlays()
    }

    func updateAnnotationRange(_ annotation: WorkbenchAnnotation) {
        guard let index = document.annotations.firstIndex(where: { $0.id == annotation.id }) else { return }
        document.annotations[index] = annotation
        refreshOverlays()
    }

    func removeAnnotation(_ id: UUID) {
        guard document.annotations.contains(where: { $0.id == id }) else { return }
        pushUndo()
        finishAnnotationSelection(commit: false)
        document.annotations.removeAll { $0.id == id }
        if selection == .annotation(id) { selection = nil }
        refreshOverlays()
    }

    // MARK: - 水印

    var watermark: WatermarkConfiguration? { document.watermark }

    func chooseWatermark(_ mode: WatermarkMode) {
        guard !isAudioOnly else { return }
        var config = document.watermark ?? WatermarkConfiguration()
        config.mode = mode
        config.colorHex = config.colorHex.isEmpty ? "#FFFFFF" : config.colorHex
        if config.text.isEmpty && config.imagePath == nil { config.text = "Sakura-Cap" }
        pushUndo()
        document.watermark = config
        refreshOverlays()
    }

    func chooseWatermarkImage() {
        guard !isAudioOnly else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = L("选择图片水印")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var config = document.watermark ?? WatermarkConfiguration()
        config.mode = .single
        config.imagePath = url.path
        config.text = ""
        pushUndo()
        document.watermark = config
        refreshOverlays()
    }

    func updateWatermark(_ value: WatermarkConfiguration) {
        document.watermark = value
        refreshOverlays()
    }

    func removeWatermark() {
        guard document.watermark != nil else { return }
        pushUndo()
        document.watermark = nil
        refreshOverlays()
    }

    // MARK: - 点击自动聚焦（实验特性）

    var hasRecordedClicks: Bool { !recordedClicks.isEmpty }

    func autoFocusFromClicksTapped() {
        guard !recordedClicks.isEmpty, !isAudioOnly, !isExporting else { return }
        let alert = NSAlert()
        alert.messageText = L("按点击自动聚焦")
        alert.informativeText = String(
            format: L("将根据录制的 %d 次点击生成聚焦段（2× 放大，可在属性面板调整），现有聚焦段会被替换，⌘Z 可撤销。"),
            recordedClicks.count)
        alert.addButton(withTitle: L("生成"))
        alert.addButton(withTitle: L("取消"))
        guard runModalAlert(alert, for: presentationWindow) == .alertFirstButtonReturn else { return }
        generateFocusFromClicks()
    }

    /// 点击分组 → 聚焦段：1 秒内且位移不大的连续点击归为一段；
    /// 段前后各留 0.5s / 1.5s 缓冲，相邻段不重叠。
    private func generateFocusFromClicks() {
        guard duration > 0 else { return }
        let side: CGFloat = 0.36
        var groups: [[RecordedClick]] = []
        for click in recordedClicks.sorted(by: { $0.time < $1.time }) {
            if var group = groups.last, let last = group.last,
               click.time - last.time <= 1.0,
               hypot(click.point.x - last.point.x, click.point.y - last.point.y) <= 0.3 {
                group.append(click)
                groups[groups.count - 1] = group
            } else {
                groups.append([click])
            }
        }

        var focuses: [WorkbenchFocus] = []
        var previousEnd = 0.0
        for group in groups {
            guard let first = group.first, let last = group.last else { continue }
            let start = max(0, first.time - 0.5)
            let end = min(duration, last.time + 1.5)
            let clampedStart = max(start, previousEnd + 0.01)
            guard end - clampedStart >= 0.2 else { continue }
            previousEnd = end
            let centerX = group.reduce(0) { $0 + $1.point.x } / CGFloat(group.count)
            let centerY = group.reduce(0) { $0 + $1.point.y } / CGFloat(group.count)
            let originX = max(0, min(1 - side, centerX - side / 2))
            let originY = max(0, min(1 - side, centerY - side / 2))
            focuses.append(WorkbenchFocus(id: UUID(), sourceIn: clampedStart, sourceOut: end,
                                          rect: CGRect(x: originX, y: originY, width: side, height: side),
                                          zoom: 2))
        }
        guard !focuses.isEmpty else {
            status = L("没有生成聚焦段（点击过于集中或超出时长）。")
            return
        }
        pushUndo()
        document.focuses = focuses
        selection = nil
        status = String(format: L("已生成 %d 个聚焦段，可在时间轴与属性面板微调。"), focuses.count)
        refreshOverlays()
    }

    // MARK: - 字幕转写（实验特性）

    /// 字幕条（锚定【源时间】，与聚焦/标注一致；按开始时间排序）
    var subtitleCues: [SubtitleCue] { document.subtitles.sorted { $0.start < $1.start } }

    /// 播放头当前所在的字幕条（预览浮层用；字幕源时间 → 时间轴投影后判断）
    var currentSubtitleCue: SubtitleCue? {
        let t = currentTime
        return document.subtitles.first { cue in
            let s = document.timelineTime(forSource: cue.start)
            let e = document.timelineTime(forSource: cue.end)
            return s <= t && t < e
        }
    }

    /// 直接开始转写，语言跟随系统设置
    func transcribeTapped() {
        guard !isTranscribing, duration > 0.05, !isExporting else { return }
        Task { await transcribe() }
    }

    private func transcribe() async {
        guard let media else { return }
        isTranscribing = true
        transcriptionProgress = 0
        status = L("正在提取音频…")
        defer { isTranscribing = false }
        do {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sakuracap-subtitle-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let built = try await WorkbenchEngine.build(asset: media.asset, document: document,
                                                        videoSource: videoTrack, audioSources: audioSourceTracks)
            try await SubtitleTranscriber.exportTimelineAudio(
                asset: built.composition,
                audioMix: WorkbenchEngine.audioMix(document: document, audioTrackIDs: built.audioTrackIDs),
                to: tempURL)
            status = L("正在转写…")
            let total = max(0.1, timelineDuration)
            let cues = try await SubtitleTranscriber.recognize(audioURL: tempURL, locale: Locale.current) { seconds in
                let progress = min(0.99, seconds / total)
                Task { @MainActor in self.transcriptionProgress = progress }
            }
            guard !cues.isEmpty else {
                status = L("转写完成，但没有识别到语音。")
                return
            }
            // 转写结果锚定到【源时间】：与聚焦/标注一致，之后再剪辑也能跟着内容走
            let sourceCues = cues.compactMap { cue -> SubtitleCue? in
                guard let s = document.sourceTime(atTimeline: cue.start),
                      let e = document.sourceTime(atTimeline: cue.end),
                      e > s + 0.05 else { return nil }
                return SubtitleCue(id: cue.id, start: s, end: e, text: cue.text)
            }
            guard !sourceCues.isEmpty else {
                status = L("转写完成，但没有识别到语音。")
                return
            }
            pushUndo()
            document.subtitles = sourceCues.sorted { $0.start < $1.start }
            validateSelection()
            status = String(format: L("已生成 %d 条字幕，可在下方字幕轨编辑，或导出字幕。"), sourceCues.count)
        } catch {
            status = String(format: L("转写失败：%@"), error.localizedDescription)
        }
    }

    // MARK: - 字幕条编辑（字幕轨选中 / 拖边调时 / 拖动移动 / 属性面板改文本）

    func addCue(start: Double, end: Double) {
        guard duration > 0 else { return }
        let s = max(0, min(start, duration - 0.2))
        let e = max(s + 0.5, min(duration, end))
        pushUndo()
        let cue = SubtitleCue(start: s, end: e, text: L("新字幕"))
        document.subtitles.append(cue)
        document.subtitles.sort { $0.start < $1.start }
        selection = .cue(cue.id)
    }

    func updateCueText(id: UUID, text: String) {
        guard let index = document.subtitles.firstIndex(where: { $0.id == id }) else { return }
        document.subtitles[index].text = text
    }

    /// 拖动字幕条两端调整时间（源时间；拖动开始时已压撤销快照）
    func updateCueRange(id: UUID, start: Double, end: Double) {
        guard let index = document.subtitles.firstIndex(where: { $0.id == id }),
              let mediaDuration = media?.duration, mediaDuration > 0 else { return }
        let newStart = max(0, min(start, end - 0.2))
        let newEnd = max(newStart + 0.2, min(mediaDuration, end))
        document.subtitles[index].start = newStart
        document.subtitles[index].end = newEnd
        if let ttsIndex = document.ttsSegments.firstIndex(where: { $0.cueID == id }) {
            document.ttsSegments[ttsIndex].sourceStart = newStart
        }
    }

    /// 拖动字幕条整体移动（源时间整体平移）
    func shiftCue(id: UUID, delta: Double) {
        guard let index = document.subtitles.firstIndex(where: { $0.id == id }),
              let mediaDuration = media?.duration, mediaDuration > 0 else { return }
        let cue = document.subtitles[index]
        let length = cue.end - cue.start
        let newStart = max(0, min(mediaDuration - length, cue.start + delta))
        document.subtitles[index].start = newStart
        document.subtitles[index].end = newStart + length
        if let ttsIndex = document.ttsSegments.firstIndex(where: { $0.cueID == id }) {
            document.ttsSegments[ttsIndex].sourceStart = newStart
        }
    }

    func removeCue(_ id: UUID) {
        guard document.subtitles.contains(where: { $0.id == id }) else { return }
        pushUndo()
        document.subtitles.removeAll { $0.id == id }
        let removedTTS = document.ttsSegments.contains { $0.cueID == id }
        document.ttsSegments.removeAll { $0.cueID == id }
        if selection == .cue(id) { selection = nil }
        if document.ttsSegments.isEmpty, selection == .ttsLane { selection = nil }
        if removedTTS { rebuildTimeline() }
    }

    // MARK: - 字幕配音（TTS）

    func reloadTTSVoices(syncFromSettings: Bool = false) {
        if syncFromSettings {
            ttsProvider = AppSettings.shared.ttsProvider
        }
        availableVoices = SubtitleTTS.availableVoices(for: ttsProvider)
        switch ttsProvider {
        case .system:
            let saved = AppSettings.shared.ttsSystemVoice
            if availableVoices.contains(where: { $0.id == ttsVoiceID }) {
                break
            } else if !saved.isEmpty, availableVoices.contains(where: { $0.id == saved }) {
                ttsVoiceID = saved
            } else {
                ttsVoiceID = SubtitleTTS.defaultVoiceID(for: .system)
            }
        case .xunfei:
            let saved = AppSettings.shared.ttsXunfeiVoice.trimmingCharacters(in: .whitespacesAndNewlines)
            if saved.isEmpty {
                ttsVoiceID = XunfeiVoices.defaultVoiceID
            } else if XunfeiVoices.isPreset(saved) {
                ttsVoiceID = saved
            } else {
                ttsCustomXunfeiVoice = saved
                ttsVoiceID = XunfeiVoices.customOptionID
            }
        }
    }

    func setTTSProvider(_ provider: TTSProvider) {
        guard ttsProvider != provider else { return }
        SubtitleTTS.stopPreview()
        previewingTTSID = nil
        ttsProvider = provider
        AppSettings.shared.ttsProvider = provider
        reloadTTSVoices(syncFromSettings: false)
    }

    func persistSelectedTTSVoice() {
        switch ttsProvider {
        case .system:
            AppSettings.shared.ttsSystemVoice = ttsVoiceID
        case .xunfei:
            if ttsVoiceID == XunfeiVoices.customOptionID {
                let custom = ttsCustomXunfeiVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                if !custom.isEmpty { AppSettings.shared.ttsXunfeiVoice = custom }
            } else {
                AppSettings.shared.ttsXunfeiVoice = ttsVoiceID
            }
        }
    }

    var resolvedTTSVoiceID: String {
        switch ttsProvider {
        case .system:
            return ttsVoiceID
        case .xunfei:
            if ttsVoiceID == XunfeiVoices.customOptionID {
                let custom = ttsCustomXunfeiVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                return custom.isEmpty ? XunfeiVoices.defaultVoiceID : custom
            }
            return ttsVoiceID.isEmpty ? XunfeiVoices.defaultVoiceID : ttsVoiceID
        }
    }

    func previewTTS(forCueID id: UUID) {
        if previewingTTSID == id {
            SubtitleTTS.stopPreview()
            previewingTTSID = nil
            return
        }
        guard let cue = document.subtitles.first(where: { $0.id == id }) else { return }
        if ttsProvider == .xunfei && AppSettings.shared.xunfeiTTSConfig == nil {
            Toast.showError(title: L("尚未配置讯飞语音认证"), detail: L("请先在设置中填写 APPID、APISecret 与 APIKey"))
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        previewingTTSID = id
        SubtitleTTS.preview(text: cue.text,
                            provider: ttsProvider,
                            voiceID: resolvedTTSVoiceID,
                            rateMultiplier: ttsRate,
                            xunfeiConfig: AppSettings.shared.xunfeiTTSConfig) { [weak self] active, error in
            guard let self else { return }
            if !active && self.previewingTTSID == id {
                self.previewingTTSID = nil
            }
            if let error {
                let msg = String(format: L("试听失败：%@"), error.localizedDescription)
                self.status = msg
                Toast.showError(title: L("试听失败"), detail: error.localizedDescription)
            }
        }
    }

    func generateAllTTS() async {
        let cues = subtitleCues.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cues.isEmpty, !isGeneratingTTS, !isExporting else { return }
        let xunfeiConfig = AppSettings.shared.xunfeiTTSConfig
        if ttsProvider == .xunfei && xunfeiConfig == nil {
            let msg = L("请先在设置中填写讯飞 APPID、APISecret 与 APIKey")
            status = msg
            Toast.showError(title: L("尚未配置讯飞语音认证"), detail: msg)
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        isGeneratingTTS = true
        ttsProgress = 0
        status = L("正在生成配音…")
        defer { isGeneratingTTS = false }
        do {
            try FileManager.default.createDirectory(at: ttsTempDirectory, withIntermediateDirectories: true)
            let ext = SubtitleTTS.preferredFileExtension(for: ttsProvider)
            let voice = resolvedTTSVoiceID
            var segments: [WorkbenchTTSSegment] = []
            var waveforms: [String: [Float]] = [:]
            for (index, cue) in cues.enumerated() {
                let fileURL = ttsTempDirectory.appendingPathComponent("tts-\(cue.id.uuidString)-\(UUID().uuidString).\(ext)")
                let dur = try await SubtitleTTS.synthesize(text: cue.text,
                                                           provider: ttsProvider,
                                                           voiceID: voice,
                                                           rateMultiplier: ttsRate,
                                                           xunfeiConfig: xunfeiConfig,
                                                           to: fileURL)
                let peaks = await SubtitleTTS.waveformPeaks(from: fileURL, bucketSeconds: WorkbenchMedia.waveformBucket)
                waveforms[fileURL.path] = peaks
                segments.append(WorkbenchTTSSegment(cueID: cue.id,
                                                    sourceStart: cue.start,
                                                    audioPath: fileURL.path,
                                                    duration: dur))
                ttsProgress = Double(index + 1) / Double(cues.count)
            }
            pushUndo()
            for (path, peaks) in waveforms { ttsWaveforms[path] = peaks }
            document.ttsSegments = segments
            rebuildTimeline()
            status = String(format: L("已为 %d 条字幕生成配音"), segments.count)
        } catch {
            status = String(format: L("生成配音失败：%@"), error.localizedDescription)
        }
    }

    func generateTTS(forCueID id: UUID) async {
        guard let cue = document.subtitles.first(where: { $0.id == id }),
              !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !isGeneratingTTS, !isExporting else { return }
        let xunfeiConfig = AppSettings.shared.xunfeiTTSConfig
        if ttsProvider == .xunfei && xunfeiConfig == nil {
            let msg = L("请先在设置中填写讯飞 APPID、APISecret 与 APIKey")
            status = msg
            Toast.showError(title: L("尚未配置讯飞语音认证"), detail: msg)
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        isGeneratingTTS = true
        ttsProgress = 0
        status = L("正在生成配音…")
        defer { isGeneratingTTS = false }
        do {
            try FileManager.default.createDirectory(at: ttsTempDirectory, withIntermediateDirectories: true)
            let ext = SubtitleTTS.preferredFileExtension(for: ttsProvider)
            let fileURL = ttsTempDirectory.appendingPathComponent("tts-\(cue.id.uuidString)-\(UUID().uuidString).\(ext)")
            let dur = try await SubtitleTTS.synthesize(text: cue.text,
                                                       provider: ttsProvider,
                                                       voiceID: resolvedTTSVoiceID,
                                                       rateMultiplier: ttsRate,
                                                       xunfeiConfig: xunfeiConfig,
                                                       to: fileURL)
            let peaks = await SubtitleTTS.waveformPeaks(from: fileURL, bucketSeconds: WorkbenchMedia.waveformBucket)
            let segment = WorkbenchTTSSegment(cueID: cue.id,
                                              sourceStart: cue.start,
                                              audioPath: fileURL.path,
                                              duration: dur)
            pushUndo()
            ttsWaveforms[fileURL.path] = peaks
            document.ttsSegments.removeAll { $0.cueID == id }
            document.ttsSegments.append(segment)
            document.ttsSegments.sort { $0.sourceStart < $1.sourceStart }
            rebuildTimeline()
            status = L("已更新该条字幕配音")
        } catch {
            status = String(format: L("生成配音失败：%@"), error.localizedDescription)
        }
    }

    func setTTSVolume(_ volume: Double) {
        document.ttsVolume = max(0, min(1, volume))
        refreshOverlays()
    }

    func toggleTTSMute() {
        pushUndo()
        document.ttsMuted.toggle()
        refreshOverlays()
    }

    func clearTTS() {
        guard !document.ttsSegments.isEmpty else { return }
        pushUndo()
        document.ttsSegments.removeAll()
        if selection == .ttsLane { selection = nil }
        rebuildTimeline()
        status = L("已清除字幕配音")
    }

    func exportSRTTapped() {
        // SRT 跟随导出视频（时间轴时间）：字幕源时间投影回时间轴
        let cues = subtitleCues.compactMap { cue -> (start: Double, end: Double, text: String)? in
            let s = document.timelineTime(forSource: cue.start)
            let e = document.timelineTime(forSource: cue.end)
            guard e > s else { return nil }
            return (s, e, cue.text)
        }
        guard !cues.isEmpty, !isExporting else { return }
        let dir = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        var url = dir.appendingPathComponent("\(base).srt")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(index).srt")
            index += 1
        }
        do {
            try Self.srtText(cues: cues).write(to: url, atomically: true, encoding: .utf8)
            status = String(format: L("已导出 %@"), url.lastPathComponent)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            status = String(format: L("导出失败：%@"), error.localizedDescription)
        }
    }

    private static func srtTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let total = Int(clamped)
        let milliseconds = Int((clamped - Double(total)) * 1000)
        return String(format: "%02d:%02d:%02d,%03d", total / 3600, (total % 3600) / 60, total % 60, milliseconds)
    }

    private static func srtText(cues: [(start: Double, end: Double, text: String)]) -> String {
        var lines: [String] = []
        for (index, cue) in cues.enumerated() {
            lines.append("\(index + 1)")
            lines.append("\(srtTimestamp(cue.start)) --> \(srtTimestamp(cue.end))")
            lines.append(cue.text)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
