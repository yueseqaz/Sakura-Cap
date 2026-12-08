// [INPUT]: 依赖 SubtitleTTS、应用语音设置与工作台字幕文档。
// [OUTPUT]: 提供配音引擎切换、试听、生成与音轨命令。
// [POS]: 工作台配音编排扩展，连接合成服务和时间轴。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Foundation

extension WorkbenchViewModel {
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
        case .mimo:
            ttsVoiceID = MiMoVoices.resolvedID(AppSettings.shared.ttsMiMoVoice)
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
        case .mimo:
            AppSettings.shared.ttsMiMoVoice = MiMoVoices.resolvedID(ttsVoiceID)
        }
    }

    var resolvedTTSVoiceID: String {
        switch ttsProvider {
        case .system:
            return ttsVoiceID
        case .mimo:
            return MiMoVoices.resolvedID(ttsVoiceID)
        }
    }

    func previewTTS(forCueID id: UUID) {
        if previewingTTSID == id {
            SubtitleTTS.stopPreview()
            previewingTTSID = nil
            return
        }
        guard let cue = document.subtitles.first(where: { $0.id == id }) else { return }
        if ttsProvider == .mimo && AppSettings.shared.mimoTTSConfig == nil {
            Toast.showError(title: L("尚未配置 MiMo 语音认证"), detail: L("请先在设置中填写 MiMo API Key"))
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        previewingTTSID = id
        SubtitleTTS.preview(text: cue.text,
                            provider: ttsProvider,
                            voiceID: resolvedTTSVoiceID,
                            rateMultiplier: ttsRate,
                            mimoConfig: AppSettings.shared.mimoTTSConfig) { [weak self] active, error in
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
        let mimoConfig = AppSettings.shared.mimoTTSConfig
        if ttsProvider == .mimo && mimoConfig == nil {
            let msg = L("请先在设置中填写 MiMo API Key")
            status = msg
            Toast.showError(title: L("尚未配置 MiMo 语音认证"), detail: msg)
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        let provider = ttsProvider
        let voice = resolvedTTSVoiceID
        let rate = ttsRate
        isGeneratingTTS = true
        ttsProgress = 0
        status = L("正在生成配音…")
        defer { isGeneratingTTS = false }
        var generatedURLs: [URL] = []
        var committed = false
        defer {
            if !committed { for url in generatedURLs { try? FileManager.default.removeItem(at: url) } }
        }
        do {
            try FileManager.default.createDirectory(at: ttsTempDirectory, withIntermediateDirectories: true)
            let ext = SubtitleTTS.preferredFileExtension(for: provider)
            var segments: [WorkbenchTTSSegment] = []
            var waveforms: [String: [Float]] = [:]
            for (index, cue) in cues.enumerated() {
                let fileURL = ttsTempDirectory.appendingPathComponent("tts-\(cue.id.uuidString)-\(UUID().uuidString).\(ext)")
                generatedURLs.append(fileURL)
                let dur = try await SubtitleTTS.synthesize(text: cue.text,
                                                           provider: provider,
                                                           voiceID: voice,
                                                           rateMultiplier: rate,
                                                           mimoConfig: mimoConfig,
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
            committed = true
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
        let mimoConfig = AppSettings.shared.mimoTTSConfig
        if ttsProvider == .mimo && mimoConfig == nil {
            let msg = L("请先在设置中填写 MiMo API Key")
            status = msg
            Toast.showError(title: L("尚未配置 MiMo 语音认证"), detail: msg)
            StatusItemController.showSettings(section: "tts")
            return
        }
        persistSelectedTTSVoice()
        let provider = ttsProvider
        let voice = resolvedTTSVoiceID
        let rate = ttsRate
        isGeneratingTTS = true
        ttsProgress = 0
        status = L("正在生成配音…")
        defer { isGeneratingTTS = false }
        var generatedURLs: [URL] = []
        var committed = false
        defer {
            if !committed { for url in generatedURLs { try? FileManager.default.removeItem(at: url) } }
        }
        do {
            try FileManager.default.createDirectory(at: ttsTempDirectory, withIntermediateDirectories: true)
            let ext = SubtitleTTS.preferredFileExtension(for: provider)
            let fileURL = ttsTempDirectory.appendingPathComponent("tts-\(cue.id.uuidString)-\(UUID().uuidString).\(ext)")
            generatedURLs.append(fileURL)
            let dur = try await SubtitleTTS.synthesize(text: cue.text,
                                                       provider: provider,
                                                       voiceID: voice,
                                                       rateMultiplier: rate,
                                                       mimoConfig: mimoConfig,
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
            committed = true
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

}
