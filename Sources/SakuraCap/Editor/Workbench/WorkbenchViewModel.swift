// [INPUT]: 依赖工作台文档、AVPlayer 与媒体加载和合成引擎。
// [OUTPUT]: 提供工作台可观察状态、选择、撤销与预览刷新。
// [POS]: 工作台状态入口，供编辑、配音和导出扩展协作。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AVFoundation
import AppKit
import SwiftUI

/// 录屏后期工作台的视图模型：磁性时间轴文档 + 播放 + 撤销/重做 + 导出。
/// 结构性变更（分割/删除/裁剪/重排）重建 AVMutableComposition；
/// 参数性变更（音量/静音/淡入淡出/特效）只更新 videoComposition/audioMix。
@MainActor
final class WorkbenchViewModel: ObservableObject {
    enum Selection: Equatable {
        case clip(UUID)
        case lane(Int)
        case ttsLane
        case watermark
        case focus(UUID)
        case annotation(UUID)
        case audioGain(UUID)
        case cue(UUID)
    }

    enum FadeKind { case `in`, out }
    enum LoadState: Equatable { case loading, ready, failed(String) }

    let sourceURL: URL
    var origin: TrimOrigin = .manual

    /// 程序主动关闭（导出成功/删除）时跳过关窗确认
    var isProgrammaticClose = false
    var requestClose: (() -> Void)?
    weak var presentationWindow: NSWindow?

    let player: AVPlayer
    /// 加载成功才有值（load 失败时为 nil，调用方须判空——IUO 曾是崩溃隐患）
    private(set) var media: WorkbenchMedia?
    var videoTrack: AVAssetTrack?
    var audioSourceTracks: [AVAssetTrack] = []
    var appliedTimeline: WorkbenchEngine.BuiltTimeline?

    @Published var document = WorkbenchDocument()
    @Published var duration: Double = 0
    /// 剪辑后时间轴的实际时长（当前应用的合成）；合成未重建时回退源媒体时长。
    /// 播放结束判断与 UI 总时长都必须用它——用源时长会在删片段后失真
    var timelineDuration: Double { appliedTimeline?.duration ?? duration }
    @Published var currentTime: Double = 0
    @Published var isPlaying = false
    @Published var selection: Selection?
    @Published var isExporting = false
    @Published var status: String?
    @Published var isFullscreen = false
    /// 上次播放已到结尾（再次播放从头开始）
    private(set) var playbackEnded = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published var pixelsPerSecond: Double = 60
    /// 媒体素材（缩略图/波形）生成进度计数，驱动时间轴刷新
    @Published private(set) var mediaStamp = 0

    // 标注编辑：与截图标注共用同一套画布和交互。
    @Published var editingAnnotationID: UUID?
    @Published var editingFocusID: UUID?
    let annotationCanvas = AnnotationCanvas(frame: .zero)
    @Published var annotationTool: AnnotationTool = .pen {
        didSet { annotationCanvas.tool = annotationTool }
    }
    @Published var annotationMosaicStyle: MosaicStyle = .pixelate {
        didSet { annotationCanvas.applyMosaicStyle(annotationMosaicStyle) }
    }
    @Published var annotationColor: NSColor = .systemRed {
        didSet { annotationCanvas.applyColor(annotationColor) }
    }
    @Published var annotationLineWidth: CGFloat = 4 {
        didSet { annotationCanvas.applyLineWidth(annotationLineWidth) }
    }
    @Published var annotationShapeFilled: Bool = false {
        didSet { annotationCanvas.applyShapeFilled(annotationShapeFilled) }
    }
    @Published var annotationFontSize: CGFloat = 28 {
        didSet { annotationCanvas.applyTextFontSize(annotationFontSize) }
    }
    @Published var annotationMosaicStrength: CGFloat = 4 {
        didSet { annotationCanvas.applyMosaicStrength(annotationMosaicStrength) }
    }

    /// 录制时记录的点击（仅「录制后自动打开」的工作台有值；手动打开的文件没有）
    var recordedClicks: [RecordedClick] = []

    // 字幕转写进度状态
    @Published var isTranscribing = false
    /// 已识别到的秒数 / 总时长（0–1），工具栏进度提示用
    @Published var transcriptionProgress: Double = 0

    // 字幕配音（TTS）状态
    @Published var showTTSPopover = false
    @Published var ttsProvider: TTSProvider = AppSettings.shared.ttsProvider
    @Published var availableVoices: [TTSVoiceOption] = []
    @Published var ttsVoiceID: String = WorkbenchViewModel.defaultVoice(for: AppSettings.shared.ttsProvider)
    @Published var ttsRate: Double = 1.0
    @Published var isGeneratingTTS = false
    @Published var ttsProgress: Double = 0
    @Published var previewingTTSID: UUID?
    @Published var ttsWaveforms: [String: [Float]] = [:]
    let ttsTempDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("sakuracap-tts-\(UUID().uuidString)", isDirectory: true)

    private static func defaultVoice(for provider: TTSProvider) -> String {
        switch provider {
        case .system:
            let saved = AppSettings.shared.ttsSystemVoice
            return saved.isEmpty ? SubtitleTTS.defaultVoiceID(for: .system) : saved
        case .mimo:
            return MiMoVoices.resolvedID(AppSettings.shared.ttsMiMoVoice)
        }
    }

    var watermarkUndoKey: PartialKeyPath<WatermarkConfiguration>?
    var watermarkUndoTime: TimeInterval = 0
    static let watermarkUndoInterval: TimeInterval = 0.7
    var watermarkColorEditing = false
    var watermarkColorHasSnapshot = false

    private var undoStack: [WorkbenchDocument] = []
    private var redoStack: [WorkbenchDocument] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var rebuildTask: Task<Void, Never>?
    private var rebuildToken = 0

    var videoAspect: CGFloat { media?.videoAspect ?? 16 / 9 }
    var videoSize: CGSize { media?.videoSize ?? CGSize(width: 1920, height: 1080) }
    /// 纯音频模式（m4a 录音编辑）：无画面轨
    @Published private(set) var isAudioOnly = false
    @Published private(set) var loadState: LoadState = .loading

    init(url: URL) {
        sourceURL = url
        player = AVPlayer(url: url)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = CMTimeGetSeconds(time)
                guard t.isFinite else { return }
                self.currentTime = t
                if self.isPlaying, self.timelineDuration > 0, t >= self.timelineDuration - 0.05 {
                    self.player.pause()
                    self.isPlaying = false
                    self.playbackEnded = true
                }
            }
        }
        // 纯音频的周期回调最后一拍常常到不了 duration-0.05，播放结束后 isPlaying
        // 仍为 true、按钮停在「暂停」态（要再点两下才能重播）——用系统结束通知兜底复位
        // object 传 nil：rebuildTimeline 会替换 player item，固定观察旧对象
        // 在编辑过的文档上永远等不到结束通知
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.player.pause()
                self.isPlaying = false
                self.playbackEnded = true
            }
        }
    }

    deinit {
        let playerRef = player
        let tObserver = timeObserver
        let eObserver = endObserver
        let tempDir = ttsTempDirectory
        Task { @MainActor in
            SubtitleTTS.stopPreview()
            if let tObserver { playerRef.removeTimeObserver(tObserver) }
            if let eObserver { NotificationCenter.default.removeObserver(eObserver) }
        }
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - 加载

    func load() async {
        loadState = .loading
        let asset = AVURLAsset(url: sourceURL)
        guard let d = try? await asset.load(.duration), d.isNumeric else {
            let msg = L("无法读取视频时长")
            status = msg
            loadState = .failed(msg)
            return
        }
        duration = CMTimeGetSeconds(d)

        var size = CGSize(width: 1920, height: 1080)
        var aspect: CGFloat = 16 / 9
        isAudioOnly = true
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            videoTrack = track
            isAudioOnly = false
            let natural = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let oriented = natural.applying(transform)
            if oriented.width != 0, oriented.height != 0 {
                aspect = abs(oriented.width / oriented.height)
                size = CGSize(width: abs(oriented.width), height: abs(oriented.height))
            }
        }

        var tracks: [WorkbenchAudioTrack] = []
        var sourceTracks: [AVAssetTrack] = []
        let loaded = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        for (index, track) in loaded.enumerated() {
            let metadata = (try? await track.load(.metadata)) ?? []
            let identifier = metadata.first(where: { $0.identifier == .commonIdentifierTitle })?.stringValue
            let title: String
            switch identifier {
            case "sakuracap.system": title = L("系统声音")
            case "sakuracap.microphone": title = L("麦克风")
            default:
                title = loaded.count == 2 ? (index == 0 ? L("系统声音") : L("麦克风"))
                    : String(format: L("音轨 %d"), index + 1)
            }
            tracks.append(WorkbenchAudioTrack(id: track.trackID, title: title))
            sourceTracks.append(track)
        }
        audioSourceTracks = sourceTracks

        let media = WorkbenchMedia(asset: asset, duration: duration, videoSize: size,
                                   videoAspect: aspect, audioTracks: tracks)
        media.onChange = { [weak self] in self?.mediaStamp += 1 }
        self.media = media

        document = WorkbenchDocument(
            clips: [WorkbenchClip(sourceIn: 0, sourceOut: duration)],
            lanes: tracks.map { _ in WorkbenchLane() })
        selection = document.clips.first.map { .clip($0.id) }

        // 首次布局把整条时间轴装进可视宽度
        if pixelsPerSecond <= 0 { pixelsPerSecond = 60 }

        await withTaskGroup(of: Void.self) { group in
            if !isAudioOnly {
                group.addTask { await media.generateThumbnails() }
            }
            group.addTask { await media.generateWaveforms() }
            await group.waitForAll()
        }
        loadState = .ready
        rebuildTimeline()
    }

    // MARK: - 撤销 / 重做

    func pushUndo() {
        watermarkUndoKey = nil
        undoStack.append(document)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        syncUndoFlags()
    }

    func undo() {
        setWatermarkColorEditing(false)
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(document)
        document = previous
        finishAnnotationSelection(commit: false)
        editingFocusID = nil
        validateSelection()
        syncUndoFlags()
        rebuildTimeline()
    }

    func redo() {
        setWatermarkColorEditing(false)
        guard let next = redoStack.popLast() else { return }
        undoStack.append(document)
        document = next
        finishAnnotationSelection(commit: false)
        editingFocusID = nil
        validateSelection()
        syncUndoFlags()
        rebuildTimeline()
    }

    private func syncUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    func validateSelection() {
        guard let selection else { return }
        switch selection {
        case .clip(let id):
            if !document.clips.contains(where: { $0.id == id }) { self.selection = document.clips.first.map { .clip($0.id) } }
        case .focus(let id):
            if !document.focuses.contains(where: { $0.id == id }) { self.selection = nil }
        case .annotation(let id):
            if !document.annotations.contains(where: { $0.id == id }) { self.selection = nil }
        case .audioGain(let id):
            if !document.audioGains.contains(where: { $0.id == id }) { self.selection = nil }
        case .cue(let id):
            if !document.subtitles.contains(where: { $0.id == id }) { self.selection = nil }
        case .lane(let index):
            if index >= document.lanes.count { self.selection = nil }
        case .ttsLane:
            if document.ttsSegments.isEmpty { self.selection = nil }
        case .watermark:
            if document.watermark == nil { self.selection = nil }
        }
    }

    // MARK: - 时间线重建（结构性变更）

    func rebuildTimeline() {
        rebuildTask?.cancel()
        rebuildToken += 1
        let token = rebuildToken
        let doc = document
        let keepTime = currentTime
        let wasPlaying = isPlaying
        guard let media else { return }
        let video = videoTrack
        let audio = audioSourceTracks
        guard video != nil || !audio.isEmpty || !doc.ttsSegments.isEmpty else { return }
        let asset = media.asset
        rebuildTask = Task { [weak self] in
            guard let self else { return }
            do {
                let built = try await WorkbenchEngine.build(asset: asset, document: doc,
                                                            videoSource: video, audioSources: audio)
                guard !Task.isCancelled, token == self.rebuildToken else { return }
                self.appliedTimeline = built
                let item = AVPlayerItem(asset: built.composition)
                if !self.isAudioOnly,
                   let comp = WorkbenchEngine.videoComposition(document: self.document, base: built.composition,
                                                               renderSize: self.videoSize,
                                                               excluding: self.editingAnnotationID) {
                    item.videoComposition = comp
                }
                if let mix = WorkbenchEngine.audioMix(document: self.document,
                                                      audioTrackIDs: built.audioTrackIDs,
                                                      ttsTrackID: built.ttsTrackID) {
                    item.audioMix = mix
                }
                if self.isPlaying { self.player.pause() }
                self.player.replaceCurrentItem(with: item)
                self.seek(to: min(keepTime, built.duration), updateTimeline: false)
                if wasPlaying { self.player.play() }
            } catch {
                self.status = error.localizedDescription
            }
        }
    }

    /// 参数性变更：不重建 composition，只刷新特效与混音
    func refreshOverlays() {
        guard let built = appliedTimeline, let item = player.currentItem else { return }
        if !isAudioOnly, editingFocusID == nil,
           let comp = WorkbenchEngine.videoComposition(document: document, base: built.composition,
                                                       renderSize: videoSize, excluding: editingAnnotationID) {
            item.videoComposition = comp
        } else {
            item.videoComposition = nil
        }
        item.audioMix = WorkbenchEngine.audioMix(document: document,
                                                 audioTrackIDs: built.audioTrackIDs,
                                                 ttsTrackID: built.ttsTrackID)
    }

    // MARK: - 播放

    func prepareForFullscreen() {
        if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
        if editingFocusID != nil { finishFocusEdit() }
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if editingAnnotationID != nil { finishAnnotationSelection(commit: true) }
            if editingFocusID != nil { finishFocusEdit() }
            if playbackEnded || timelineDuration <= 0 || currentTime >= timelineDuration - 0.15 {
                seek(to: 0, updateTimeline: true)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double, updateTimeline: Bool = true) {
        let t = max(0, min(timelineDuration, seconds))
        if updateTimeline, let id = editingAnnotationID,
           let segment = document.annotations.first(where: { $0.id == id }) {
            let s = document.timelineTime(forSource: segment.sourceIn)
            let e = document.timelineTime(forSource: segment.sourceOut)
            if t < s - 0.01 || t > e + 0.01 { finishAnnotationSelection(commit: true) }
        }
        currentTime = t
        playbackEnded = false
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func stepFrames(_ count: Int) {
        if isPlaying { togglePlay() }
        seek(to: currentTime + Double(count) / 30.0)
    }

    func beginScrub() {
        if isPlaying {
            player.pause()
            isPlaying = false
        }
    }
}
