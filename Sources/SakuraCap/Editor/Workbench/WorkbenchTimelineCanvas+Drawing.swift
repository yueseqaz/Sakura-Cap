import AppKit

extension WorkbenchTimelineCanvas {
    override func draw(_ dirtyRect: NSRect) {
        SettingsAppearance.canvas.setFill()
        bounds.fill()
        guard let model else { return }
        let document = model.document
        let laneCount = document.lanes.count
        let hasTTS = !document.ttsSegments.isEmpty

        // 行背景
        for row in Self.allRows(laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly) where row.kind != .ruler {
            let rect = NSRect(x: 0, y: row.y, width: frame.width, height: row.height)
            switch row.kind {
            case .video:
                NSColor.labelColor.withAlphaComponent(0.04).setFill()
            case .audio, .ttsLane:
                NSColor.labelColor.withAlphaComponent(0.02).setFill()
            default:
                NSColor.clear.setFill()
            }
            rect.fill()
        }

        drawRuler(dirtyRect, model: model)

        // 视频片段
        for (index, clip) in document.clips.enumerated() {
            let start = document.timelineStart(ofClip: clip.id)
            drawClip(clip, timelineStart: start, index: index, model: model)
        }

        // 音轨波形 + 音量段
        for (laneIndex, track) in (model.media?.audioTracks ?? []).enumerated() {
            drawAudioLane(laneIndex: laneIndex, track: track, model: model)
        }

        if hasTTS {
            drawTTSLane(model: model)
        }

        // 特效轨（纯音频无画面，不适用）
        if !audioOnly {
            drawEffectLane(kind: .focusLane, items: document.focuses.map { ($0.id, $0.sourceIn, $0.sourceOut) },
                           symbol: "plus.magnifyingglass", model: model)
            drawEffectLane(kind: .annotationLane, items: document.annotations.map { ($0.id, $0.sourceIn, $0.sourceOut) },
                           symbol: "pencil.tip", model: model)

            // 空轨道提示
            drawLaneHint(L("拖拽创建聚焦"), rowKind: .focusLane, model: model,
                         isEmpty: document.focuses.isEmpty)
            drawLaneHint(L("拖拽创建标注"), rowKind: .annotationLane, model: model,
                         isEmpty: document.annotations.isEmpty)
        }

        // 字幕轨（时间轴时间；音频模式也有）
        drawSubtitleLane(model: model)

        // 拖拽创建段的预览框
        if case .createRange(let kind) = drag {
            drawCreationPreview(kind: kind, model: model)
        }

        // 视频轨框选预览：横跨视频轨行高的高亮区域
        if case .videoRangeSelect = drag {
            let videoRow = Self.rowYRow(for: .video, laneCount: laneCount, hasTTS: hasTTS, audioOnly: audioOnly)
            let x0 = x(for: min(createAnchor, createCurrent))
            let x1 = x(for: max(createAnchor, createCurrent))
            let rect = NSRect(x: x0, y: videoRow.y + 1, width: max(2, x1 - x0), height: videoRow.height - 2)
            SettingsAppearance.accent.withAlphaComponent(0.28).setFill()
            rect.fill()
            SettingsAppearance.accent.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 1.5
            path.setLineDash([4, 3], count: 2, phase: 0)
            path.stroke()
        }

        // 拖动排序的插入线
        if case .moveClip = drag, let index = dragInsertIndex {
            let x = insertionLineX(index: index, model: model)
            drawVerticalLine(at: x, y: 0, height: frame.height,
                             color: SettingsAppearance.accent, dashed: false, width: 2)
        }
    }

    /// 空轨道左侧的轻量提示文案
    private func drawLaneHint(_ text: String, rowKind: RowKind, model: WorkbenchViewModel, isEmpty: Bool) {
        guard isEmpty else { return }
        let row = Self.rowYRow(for: rowKind, laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: SettingsAppearance.secondary,
        ]
        (text as NSString).draw(at: NSPoint(x: 8, y: row.y + row.height / 2 - 6), withAttributes: attrs)
    }

    /// 拖拽创建时画在对应轨道上的虚线预览框（两个夹点的雏形）
    private func drawCreationPreview(kind: RowKind, model: WorkbenchViewModel) {
        let hasTTS = !model.document.ttsSegments.isEmpty
        let row: Row
        switch kind {
        case .focusLane: row = Self.rowYRow(for: .focusLane, laneCount: model.document.lanes.count, hasTTS: hasTTS)
        case .annotationLane: row = Self.rowYRow(for: .annotationLane, laneCount: model.document.lanes.count, hasTTS: hasTTS)
        case .audio(let index): row = Self.rowYRow(for: .audio(index), laneCount: model.document.lanes.count, hasTTS: hasTTS, audioOnly: audioOnly)
        case .subtitleLane: row = Self.rowYRow(for: .subtitleLane, laneCount: model.document.lanes.count, hasTTS: hasTTS, audioOnly: audioOnly)
        default: return
        }
        let x0 = x(for: min(createAnchor, createCurrent))
        let x1 = x(for: max(createAnchor, createCurrent))
        let rect = NSRect(x: x0, y: row.y + 1, width: max(2, x1 - x0), height: row.height - 2)
        SettingsAppearance.accent.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        SettingsAppearance.accent.setStroke()
        path.lineWidth = 1.5
        path.setLineDash([4, 3], count: 2, phase: 0)
        path.stroke()
    }

    private func drawRuler(_ dirtyRect: NSRect, model: WorkbenchViewModel) {
        guard let row = Self.allRows(laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly).first(where: { $0.kind == .ruler }) else { return }
        let rect = NSRect(x: 0, y: row.y, width: frame.width, height: row.height)
        SettingsAppearance.sidebar.setFill()
        rect.fill()

        let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600]
        let step = steps.first(where: { CGFloat($0) * CGFloat(pps) >= 70 }) ?? 900
        let minor = step / 5
        // 标尺只画到视频结尾，不显示时长之外的刻度
        let visibleEnd = min(model.duration, time(forX: frame.width))

        let minorColor = NSColor.tertiaryLabelColor
        let majorColor = NSColor.secondaryLabelColor
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: majorColor]

        var t = 0.0
        var index = 0
        while t <= visibleEnd + minor {
            let x = x(for: t)
            let isMajor = index % 5 == 0
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x, y: rect.maxY - (isMajor ? 7 : 4)))
            line.line(to: NSPoint(x: x, y: rect.maxY))
            (isMajor ? majorColor : minorColor).setStroke()
            line.lineWidth = 1
            line.stroke()
            if isMajor {
                let label = Self.rulerLabel(t)
                let size = (label as NSString).size(withAttributes: attrs)
                (label as NSString).draw(at: NSPoint(x: x + 3, y: rect.minY + (rect.height - size.height) / 2),
                                         withAttributes: attrs)
            }
            index += 1
            t = Double(index) * minor
        }
    }

    static func rulerLabel(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    private func drawClip(_ clip: WorkbenchClip, timelineStart start: Double, index: Int, model: WorkbenchViewModel) {
        let row = Self.rowYRow(for: .video, laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly)
        let x0 = x(for: start)
        let width = max(3, CGFloat(clip.duration) * CGFloat(pps))
        let rect = NSRect(x: x0, y: row.y + 2, width: width, height: row.height - 4)
        guard rect.maxX >= 0, rect.minX <= frame.width else { return }

        let isSelected = model.selection == .clip(clip.id)
        let isHovered = hoverClipID == clip.id

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).setClip()

        // 底色（浅色模式下与画布拉开层次，缩略图未就绪时也能看清块范围）
        SettingsAppearance.accent.withAlphaComponent(0.10).setFill()
        rect.fill()

        // 缩略图条（纯音频无画面）
        if let media = model.media, !audioOnly, !media.thumbnails.isEmpty, media.thumbnailInterval > 0 {
            let slotWidth = CGFloat(media.thumbnailInterval) * CGFloat(pps)
            let aspect = max(0.1, media.videoAspect)
            let first = max(0, Int(floor(clip.sourceIn / media.thumbnailInterval)) - 1)
            let last = min(media.thumbnails.count - 1, Int(ceil(clip.sourceOut / media.thumbnailInterval)) + 1)
            for k in first...max(first, last) {
                let slotSourceStart = Double(k) * media.thumbnailInterval
                let slotX = x(for: start + (slotSourceStart - clip.sourceIn))
                guard slotX + slotWidth >= rect.minX, slotX <= rect.maxX else { continue }
                let image = media.thumbnails[k]
                // aspect-fill：按轨高铺满、水平居中于槽位
                let drawHeight = rect.height
                let drawWidth = drawHeight * CGFloat(aspect)
                let drawX = slotX + (slotWidth - drawWidth) / 2
                NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                    .draw(in: NSRect(x: drawX, y: rect.minY, width: drawWidth, height: drawHeight),
                          from: .zero, operation: .sourceOver, fraction: 0.9,
                          respectFlipped: true, hints: nil)
            }
        }

        if clip.muted {
            NSColor.black.withAlphaComponent(0.35).setFill()
            rect.fill()
            drawTintedSymbol("speaker.slash.fill", at: NSPoint(x: rect.minX + 6, y: rect.midY - 6), size: 12,
                             color: NSColor.white.withAlphaComponent(0.9))
        }

        // 边框
        let borderPath = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        if isSelected {
            SettingsAppearance.accent.setStroke()
            borderPath.lineWidth = 2
        } else if isHovered {
            NSColor.separatorColor.setStroke()
            borderPath.lineWidth = 1
        } else {
            NSColor.separatorColor.withAlphaComponent(0.7).setStroke()
            borderPath.lineWidth = 0.5
        }
        borderPath.stroke()

        // 选中时显示裁剪手柄
        if isSelected {
            for handleX in [rect.minX, rect.maxX] {
                let handleRect = NSRect(x: handleX - 2, y: rect.midY - 10, width: 4, height: 20)
                let path = NSBezierPath(roundedRect: handleRect, xRadius: 2, yRadius: 2)
                SettingsAppearance.accent.setFill()
                path.fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        // 片段序号
        if width > 34 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.85),
            ]
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            var attrs2 = attrs
            attrs2[.shadow] = shadow
            ("\(index + 1)" as NSString).draw(at: NSPoint(x: rect.minX + 6, y: rect.minY + 3), withAttributes: attrs2)
        }
    }

    private func drawAudioLane(laneIndex: Int, track: WorkbenchAudioTrack, model: WorkbenchViewModel) {
        let row = Self.rowYRow(for: .audio(laneIndex), laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly)
        let muted = model.document.lanes.indices.contains(laneIndex) && model.document.lanes[laneIndex].muted
        let volume = model.document.lanes.indices.contains(laneIndex) ? model.document.lanes[laneIndex].volume : 1

        let image = waveformImage(laneIndex: laneIndex, track: track, row: row, model: model)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: 0, y: row.y, width: frame.width, height: row.height)).setClip()
        image.draw(in: NSRect(x: 0, y: row.y, width: image.size.width, height: row.height),
                   from: .zero, operation: .sourceOver, fraction: muted ? 0.25 : 1)
        NSGraphicsContext.restoreGraphicsState()

        if muted {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor,
            ]
            (L("已静音") as NSString).draw(at: NSPoint(x: 8, y: row.y + row.height - 14), withAttributes: attrs)
        } else if volume < 0.99 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            ("\(Int(volume * 100))%" as NSString).draw(at: NSPoint(x: 8, y: row.y + row.height - 14), withAttributes: attrs)
        }

        // 音量段块（两端夹点可拖，选中高亮）
        for gain in model.document.audioGains where gain.laneIndex == laneIndex {
            let tlIn = model.document.timelineTime(forSource: gain.sourceIn)
            let tlOut = model.document.timelineTime(forSource: gain.sourceOut)
            let x0 = x(for: tlIn)
            let x1 = x(for: tlOut)
            let rect = NSRect(x: x0, y: row.y + 2, width: max(4, x1 - x0), height: row.height - 4)
            guard rect.maxX >= 0, rect.minX <= frame.width else { continue }
            let isSelected = model.selection == .audioGain(gain.id)
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            if gain.volume == 0 {
                SettingsAppearance.warning.withAlphaComponent(isSelected ? 0.55 : 0.38).setFill()
            } else {
                SettingsAppearance.accent.withAlphaComponent(isSelected ? 0.45 : 0.28).setFill()
            }
            path.fill()
            if isSelected {
                SettingsAppearance.accent.setStroke()
                path.lineWidth = 1.5
                path.stroke()
                // 两端夹点手柄
                for handleX in [rect.minX, rect.maxX] {
                    let handle = NSBezierPath(roundedRect: NSRect(x: handleX - 2, y: rect.midY - 9, width: 4, height: 18),
                                              xRadius: 2, yRadius: 2)
                    SettingsAppearance.accent.setFill()
                    handle.fill()
                }
            }
            if rect.width > 34 {
                let label = gain.volume == 0 ? L("已静音") : "\(Int(gain.volume * 100))%"
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                    .foregroundColor: SettingsAppearance.text,
                ]
                let size = (label as NSString).size(withAttributes: attrs)
                if rect.width > size.width + 12 {
                    (label as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                             withAttributes: attrs)
                }
            }
        }
    }

    /// 整条音轨的波形图（按当前缩放缓存为位图）
    private func waveformImage(laneIndex: Int, track: WorkbenchAudioTrack, row: WorkbenchTimelineCanvas.Row, model: WorkbenchViewModel) -> NSImage {
        let signature = "\(track.id)-\(pps)-\(frame.width)-\(model.document)-\(model.media?.waveforms[track.id]?.count ?? 0)"
        if signature == waveCacheSignature, let image = waveCacheImages[laneIndex] {
            return image
        }
        waveCacheSignature = signature
        let width = max(1, frame.width)
        let height = row.height
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        let midY = height / 2
        if let peaks = model.media?.waveforms[track.id], !peaks.isEmpty,
           let media = model.media, media.duration > 0 {
            let bucket = WorkbenchMedia.waveformBucket
            SettingsAppearance.accent.withAlphaComponent(0.55).setFill()
            let barWidth = CGFloat(bucket) * CGFloat(pps)
            for clip in model.document.clips {
                let start = model.document.timelineStart(ofClip: clip.id)
                let first = max(0, Int(clip.sourceIn / bucket))
                let last = min(peaks.count - 1, Int(ceil(clip.sourceOut / bucket)))
                for i in first...max(first, last) {
                    let peakSourceTime = Double(i) * bucket
                    guard peakSourceTime >= clip.sourceIn - bucket, peakSourceTime <= clip.sourceOut else { continue }
                    let x = CGFloat(start + (peakSourceTime - clip.sourceIn)) * CGFloat(pps)
                    let amp = CGFloat(peaks[i]) * (height - 8) / 2
                    let rect = NSRect(x: x, y: midY - amp, width: max(1, barWidth - 0.5), height: amp * 2)
                    rect.fill()
                }
            }
        } else {
            NSColor.separatorColor.setFill()
            NSRect(x: 0, y: midY - 0.5, width: width, height: 1).fill()
        }
        image.unlockFocus()
        waveCacheImages[laneIndex] = image
        return image
    }

    /// 字幕配音（TTS）轨绘制：配音片段胶囊 + 离线波形 + 静音/音量提示
    private func drawTTSLane(model: WorkbenchViewModel) {
        let row = Self.rowYRow(for: .ttsLane, laneCount: model.document.lanes.count, hasTTS: true, audioOnly: audioOnly)
        let muted = model.document.ttsMuted
        let volume = model.document.ttsVolume
        let laneSelected = model.selection == .ttsLane
        let total = model.timelineDuration > 0 ? model.timelineDuration : model.duration
        let bucket = WorkbenchMedia.waveformBucket

        for placed in model.document.placedTTSSegments(totalDuration: total) {
            let x0 = x(for: placed.start)
            let width = max(4, CGFloat(placed.duration) * CGFloat(pps))
            let rect = NSRect(x: x0, y: row.y + 3, width: width, height: row.height - 6)
            guard rect.maxX >= 0, rect.minX <= frame.width else { continue }

            let cueSelected = model.selection == .cue(placed.segment.cueID)
            let isSelected = cueSelected || laneSelected
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            SettingsAppearance.accent.withAlphaComponent(muted ? 0.12 : (isSelected ? 0.34 : 0.22)).setFill()
            path.fill()
            (cueSelected ? SettingsAppearance.accent : SettingsAppearance.accent.withAlphaComponent(laneSelected ? 0.75 : 0.45)).setStroke()
            path.lineWidth = cueSelected ? 1.5 : 0.75
            path.stroke()

            let peaks = model.ttsWaveforms[placed.segment.audioPath] ?? []
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 3, yRadius: 3).setClip()
            SettingsAppearance.accent.withAlphaComponent(muted ? 0.25 : 0.72).setFill()
            if !peaks.isEmpty {
                let barWidth = max(1, CGFloat(bucket) * CGFloat(pps) - 0.5)
                let maxAmpHeight = max(2, (rect.height - 8) / 2)
                for (i, peak) in peaks.enumerated() {
                    let offset = Double(i) * bucket
                    guard offset < placed.duration else { break }
                    let barX = rect.minX + CGFloat(offset) * CGFloat(pps)
                    let amp = max(1, CGFloat(peak) * maxAmpHeight)
                    NSRect(x: barX, y: rect.midY - amp, width: barWidth, height: amp * 2).fill()
                }
            } else {
                NSRect(x: rect.minX + 2, y: rect.midY - 0.5, width: max(1, rect.width - 4), height: 1).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        if muted {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor,
            ]
            (L("已静音") as NSString).draw(at: NSPoint(x: 8, y: row.y + row.height - 14), withAttributes: attrs)
        } else if volume < 0.99 {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            ("\(Int(volume * 100))%" as NSString).draw(at: NSPoint(x: 8, y: row.y + row.height - 14), withAttributes: attrs)
        }
    }

    private func drawEffectLane(kind: RowKind, items: [(id: UUID, startIn: Double, startOut: Double)],
                                symbol: String, model: WorkbenchViewModel) {
        guard !items.isEmpty else { return }
        let row = Self.rowYRow(for: kind, laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly)
        let editingID: UUID? = {
            switch kind {
            case .focusLane: return model.editingFocusID
            case .annotationLane: return model.editingAnnotationID
            default: return nil
            }
        }()
        guard !items.isEmpty else { return }
        for item in items {
            let x0 = x(for: model.document.timelineTime(forSource: item.startIn))
            let x1 = x(for: model.document.timelineTime(forSource: item.startOut))
            let rect = NSRect(x: x0, y: row.y + 2, width: max(4, x1 - x0), height: row.height - 4)
            guard rect.maxX >= 0, rect.minX <= frame.width else { continue }
            let isEditing = editingID == item.id
            let isSelected = isEditing || {
                switch kind {
                case .focusLane: return model.selection == .focus(item.id)
                case .annotationLane: return model.selection == .annotation(item.id)
                default: return false
                }
            }()
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            if isEditing {
                SettingsAppearance.accent.setFill()
            } else {
                SettingsAppearance.accent.withAlphaComponent(isSelected ? 0.5 : 0.35).setFill()
            }
            path.fill()
            if isSelected && !isEditing {
                SettingsAppearance.accent.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            drawTintedSymbol(symbol, at: NSPoint(x: rect.minX + 4, y: rect.midY - 6), size: 12,
                             color: isEditing ? .white : SettingsAppearance.text)
        }
    }

    /// 模板符号按指定颜色绘制（NSTextAttachment 会用前景色给模板图标着色）
    private func drawTintedSymbol(_ name: String, at point: NSPoint, size: CGFloat, color: NSColor) {
        guard let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        icon.isTemplate = true
        let attachment = NSTextAttachment()
        attachment.image = icon
        attachment.bounds = NSRect(x: 0, y: 0, width: size, height: size)
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: 1))
        text.draw(at: point)
    }

    private func drawVerticalLine(at x: CGFloat, y: CGFloat, height: CGFloat, color: NSColor, dashed: Bool, width: CGFloat) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: y))
        path.line(to: NSPoint(x: x, y: y + height))
        color.setStroke()
        path.lineWidth = width
        if dashed {
            path.setLineDash([4, 3], count: 2, phase: 0)
        }
        path.stroke()
    }

    /// 字幕轨绘制：字幕条（源时间 → 时间轴投影）+ 选中高亮 + 文本（超出裁剪）
    private func drawSubtitleLane(model: WorkbenchViewModel) {
        let row = Self.rowYRow(for: .subtitleLane, laneCount: model.document.lanes.count, hasTTS: !model.document.ttsSegments.isEmpty, audioOnly: audioOnly)
        let document = model.document
        for cue in document.subtitles {
            let x0 = x(for: document.timelineTime(forSource: cue.start))
            let x1 = x(for: document.timelineTime(forSource: cue.end))
            let rect = NSRect(x: x0, y: row.y + 2, width: max(4, x1 - x0), height: row.height - 4)
            guard rect.maxX >= 0, rect.minX <= frame.width else { continue }
            let isSelected = model.selection == .cue(cue.id)
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            SettingsAppearance.accent.withAlphaComponent(isSelected ? 0.5 : 0.3).setFill()
            path.fill()
            if isSelected {
                SettingsAppearance.accent.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            if rect.width > 30 {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10),
                    .foregroundColor: SettingsAppearance.text,
                ]
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: rect.insetBy(dx: 4, dy: 1)).setClip()
                let size = (cue.text as NSString).size(withAttributes: attrs)
                (cue.text as NSString).draw(at: NSPoint(x: rect.minX + 4, y: rect.midY - size.height / 2),
                                            withAttributes: attrs)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
}
