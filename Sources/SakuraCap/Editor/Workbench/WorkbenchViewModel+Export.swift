import AVFoundation
import AppKit

extension WorkbenchViewModel {
    // MARK: - 导出

    var hasEdits: Bool {
        if document.clips.count > 1 { return true }
        if let first = document.clips.first, duration > 0,
           abs(first.sourceIn) > 0.01 || abs(first.sourceOut - duration) > 0.01 { return true }
        if document.clips.contains(where: { $0.muted || $0.volume != 1 || $0.fadeIn > 0 || $0.fadeOut > 0 }) { return true }
        if document.lanes.contains(where: { $0.muted || $0.volume != 1 }) { return true }
        if !document.focuses.isEmpty { return true }
        if document.annotations.contains(where: { !$0.marks.isEmpty }) { return true }
        if !document.audioGains.isEmpty { return true }
        if !document.subtitles.isEmpty { return true }
        if !document.ttsSegments.isEmpty { return true }
        if document.watermark != nil { return true }
        return false
    }

    func exportTapped() {
        guard duration > 0.05 else { status = L("裁剪区间太短"); return }
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        let outURL = Self.availableURL(for: Self.outputURL(for: sourceURL))
        let alert = NSAlert()
        alert.messageText = L("导出剪辑后的视频")
        alert.informativeText = String(format: L("将导出为「%@」。"), outURL.lastPathComponent)
        let checkbox = NSButton(checkboxWithTitle: L("导出后删除原文件"), target: nil, action: nil)
        checkbox.state = .off
        checkbox.sizeToFit()
        alert.accessoryView = checkbox
        alert.addButton(withTitle: L("导出"))
        alert.addButton(withTitle: L("取消"))
        guard runModalAlert(alert, for: presentationWindow) == .alertFirstButtonReturn else { return }
        let deleteOriginal = checkbox.state == .on
        Task { await self.export(deleteOriginal: deleteOriginal, to: outURL) }
    }

    func export(deleteOriginal: Bool, to outURL: URL) async {
        guard duration > 0.05 else { status = L("裁剪区间太短"); return }
        guard let media else { status = L("无法读取视频时长"); return }
        isExporting = true
        status = nil
        player.pause()
        isPlaying = false
        defer { isExporting = false }

        do {
            let built = try await WorkbenchEngine.build(asset: media.asset, document: document,
                                                        videoSource: videoTrack, audioSources: audioSourceTracks)
            let preset = isAudioOnly
                ? (hasEdits ? AVAssetExportPresetAppleM4A : AVAssetExportPresetPassthrough)
                : (hasEdits ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough)
            guard let exporter = AVAssetExportSession(asset: built.composition, presetName: preset) else {
                status = L("无法创建导出任务")
                return
            }
            if !isAudioOnly {
                exporter.videoComposition = WorkbenchEngine.videoComposition(document: document,
                                                                             base: built.composition,
                                                                             renderSize: videoSize)
            }
            exporter.audioMix = WorkbenchEngine.audioMix(document: document,
                                                         audioTrackIDs: built.audioTrackIDs,
                                                         ttsTrackID: built.ttsTrackID)
            exporter.shouldOptimizeForNetworkUse = true
            if #available(macOS 15.0, *) {
                try await exporter.export(to: outURL, as: isAudioOnly ? .m4a : .mp4)
            } else {
                exporter.outputURL = outURL
                exporter.outputFileType = isAudioOnly ? .m4a : .mp4
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    exporter.exportAsynchronously {
                        if let error = exporter.error { cont.resume(throwing: error) }
                        else { cont.resume() }
                    }
                }
            }
            if deleteOriginal {
                do {
                    try FileManager.default.removeItem(at: sourceURL)
                    status = String(format: L("已导出并删除原文件：%@"), outURL.lastPathComponent)
                } catch {
                    // 原文件没删掉要如实告知，并保留窗口让用户知晓处理
                    Log.app.error("导出后删除原文件失败: \(self.sourceURL.lastPathComponent, privacy: .public) \(error.localizedDescription, privacy: .public)")
                    let msg = String(format: L("已导出 %@（原文件删除失败，请手动删除）"), outURL.lastPathComponent)
                    status = msg
                    NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    let warn = NSAlert()
                    warn.alertStyle = .warning
                    warn.messageText = L("导出成功，但原文件删除失败")
                    warn.informativeText = error.localizedDescription
                    warn.addButton(withTitle: L("好"))
                    runModalAlert(warn, for: presentationWindow)
                    return
                }
            } else {
                status = String(format: L("已导出 %@"), outURL.lastPathComponent)
            }
            NSWorkspace.shared.activateFileViewerSelecting([outURL])
            Toast.showSuccess(title: L("导出完成"), detail: outURL.lastPathComponent)
            isProgrammaticClose = true
            requestClose?()
        } catch {
            status = String(format: L("导出失败：%@"), error.localizedDescription)
            let alert = NSAlert()
            alert.messageText = L("导出失败")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert, for: presentationWindow)
        }
    }

    func exportGIFTapped() {
        guard duration > 0.05 else { status = L("裁剪区间太短"); return }
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        let outURL = Self.availableURL(for: Self.gifOutputURL(for: sourceURL))
        let alert = NSAlert()
        alert.messageText = L("导出 GIF")
        alert.informativeText = String(format: L("将导出为「%@」。"), outURL.lastPathComponent)
            + "\n" + L("GIF 适合短片段，较长视频会较慢、文件较大。")
        let label = NSTextField(labelWithString: L("尺寸"))
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: GIFSize.allCases.map { $0.label })
        popup.selectItem(at: 0)
        let accessory = NSStackView(views: [label, popup])
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        alert.accessoryView = accessory
        alert.addButton(withTitle: L("导出"))
        alert.addButton(withTitle: L("取消"))
        guard runModalAlert(alert, for: presentationWindow) == .alertFirstButtonReturn else { return }
        let index = max(0, min(popup.indexOfSelectedItem, GIFSize.allCases.count - 1))
        let size = GIFSize.allCases[index]
        Task { await self.exportGIF(size: size, to: outURL) }
    }

    func exportGIF(size: GIFSize, to outURL: URL) async {
        guard duration > 0.05 else { status = L("裁剪区间太短"); return }
        guard let media else { status = L("无法读取视频时长"); return }
        isExporting = true
        status = nil
        player.pause()
        isPlaying = false
        defer { isExporting = false }

        do {
            let built = try await WorkbenchEngine.build(asset: media.asset, document: document,
                                                        videoSource: videoTrack, audioSources: audioSourceTracks)
            try await GIFExporter.export(asset: built.composition,
                                         timeRange: CMTimeRange(start: .zero,
                                                                duration: CMTime(seconds: built.duration, preferredTimescale: 600)),
                                         size: size,
                                         videoComposition: WorkbenchEngine.videoComposition(document: document,
                                                                                             base: built.composition,
                                                                                             renderSize: videoSize),
                                         to: outURL)
            status = String(format: L("已导出 %@"), outURL.lastPathComponent)
            NSWorkspace.shared.activateFileViewerSelecting([outURL])
            Toast.show(title: L("GIF 导出完成"), detail: outURL.lastPathComponent)
        } catch {
            Log.app.error("GIF 导出失败: \(error.localizedDescription, privacy: .public)")
            status = String(format: L("导出失败：%@"), error.localizedDescription)
            let alert = NSAlert()
            alert.messageText = L("导出失败")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L("好"))
            runModalAlert(alert, for: presentationWindow)
        }
    }

    /// 截帧：把播放头所在帧（含特效与标注）存为 PNG，并打开标注编辑器
    func captureFrameTapped() {
        guard !isExporting, let dir = OutputDirectoryPicker.ensureDirectory(current: AppSettings.shared.outputDirectory) else { return }
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        player.pause()
        isPlaying = false
        let compositionAsset = appliedTimeline?.composition ?? AVURLAsset(url: sourceURL)
        let generator = AVAssetImageGenerator(asset: compositionAsset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = WorkbenchEngine.videoComposition(document: document,
                                                                       base: compositionAsset,
                                                                       renderSize: videoSize)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: currentTime, preferredTimescale: 600)
        Task { @MainActor in
            do {
                let cg = try await generator.image(at: time).image
                let url = dir.appendingPathComponent(FileName.make(ext: "png"))
                guard let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
                try data.write(to: url, options: .atomic)
                status = String(format: L("已截帧 %@"), url.lastPathComponent)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                AnnotationEditorController.shared.open(image: cg, suggestedName: url.lastPathComponent, source: .existingFile)
            } catch {
                status = String(format: L("截帧失败：%@"), error.localizedDescription)
            }
        }
    }

    /// 删除原始录像文件
    func deleteTapped() {
        let alert = NSAlert()
        alert.messageText = isAudioOnly ? L("删除录音文件") : L("删除录像文件")
        alert.informativeText = String(format: L("确定要删除「%@」吗？此操作不可撤销。"), sourceURL.lastPathComponent)
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("取消"))
        let deleteBtn = alert.addButton(withTitle: L("删除"))
        deleteBtn.hasDestructiveAction = true
        guard runModalAlert(alert, for: presentationWindow) == .alertSecondButtonReturn else { return }

        player.pause()
        isPlaying = false
        player.replaceCurrentItem(with: nil)
        do {
            try FileManager.default.removeItem(at: sourceURL)
            isProgrammaticClose = true
            requestClose?()
        } catch {
            status = String(format: L("删除失败：%@"), error.localizedDescription)
            let fail = NSAlert()
            fail.messageText = L("删除失败")
            fail.informativeText = error.localizedDescription
            fail.addButton(withTitle: L("好"))
            runModalAlert(fail, for: presentationWindow)
        }
    }

    /// 关窗确认；返回 true 允许关闭
    func confirmDiscard() -> Bool {
        if !hasEdits && origin == .manual { return true }
        let alert = NSAlert()
        alert.messageText = isAudioOnly ? L("确定放弃编辑吗？") : L("确定放弃剪辑吗？")
        var deleteCheckbox: NSButton?
        if origin == .recording {
            let box = NSButton(checkboxWithTitle: isAudioOnly ? L("删除录音原文件") : L("删除录屏原文件"),
                               target: nil, action: nil)
            box.state = .off
            box.sizeToFit()
            alert.accessoryView = box
            deleteCheckbox = box
        }
        alert.addButton(withTitle: L("取消"))
        let confirm = alert.addButton(withTitle: L("确定"))
        confirm.hasDestructiveAction = true
        guard runModalAlert(alert, for: presentationWindow) == .alertSecondButtonReturn else { return false }

        if deleteCheckbox?.state == .on {
            player.pause()
            isPlaying = false
            player.replaceCurrentItem(with: nil)
            try? FileManager.default.removeItem(at: sourceURL)
        }
        return true
    }

    // MARK: - 文件名

    private static func outputURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = (url.pathExtension.lowercased() == "m4a" || url.pathExtension.lowercased() == "mp3") ? "m4a" : "mp4"
        return dir.appendingPathComponent("\(base) - \(L("剪辑")).\(ext)")
    }

    private static func gifOutputURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        return dir.appendingPathComponent("\(base) - \(L("剪辑")).gif")
    }

    private static func availableURL(for preferred: URL) -> URL {
        guard FileManager.default.fileExists(atPath: preferred.path) else { return preferred }
        let base = preferred.deletingPathExtension()
        for index in 2...9999 {
            let candidate = base.deletingLastPathComponent()
                .appendingPathComponent("\(base.lastPathComponent) \(index)")
                .appendingPathExtension(preferred.pathExtension)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return base.deletingLastPathComponent()
            .appendingPathComponent("\(base.lastPathComponent) \(UUID().uuidString)")
            .appendingPathExtension(preferred.pathExtension)
    }
}
