// [INPUT]: 依赖WorkbenchViewModel、预览组件与 LucideImage。
// [OUTPUT]: 提供工作台工具栏、预览和属性布局。
// [POS]: 工作台主视图，组合时间轴与媒体编辑入口。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVKit
import SwiftUI

/// 录屏后期工作台：顶部工具栏 / 中央预览 / 右侧属性面板 / 底部多轨时间轴。
struct WorkbenchView: View {
    @ObservedObject var model: WorkbenchViewModel
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if !model.isFullscreen {
                toolbar
                    .transition(.opacity)
            }
            HStack(spacing: 8) {
                preview
                if !model.isFullscreen {
                    propertiesPanel
                        .frame(width: 276)
                        .transition(.opacity)
                }
            }
            .frame(maxHeight: .infinity)
            if !model.isFullscreen {
                WorkbenchTimeline(model: model)
                    .frame(height: timelineHeight)
                    .transition(.opacity)
            }
        }
        .padding(model.isFullscreen ? 0 : 12)
        .background(model.isFullscreen ? Color.black : SettingsAppearance.color(SettingsAppearance.canvas))
        .tint(SettingsAppearance.color(SettingsAppearance.accent))
        .frame(minWidth: 980, minHeight: 660)
        .animation(Motion.standard(reduceMotion), value: model.isFullscreen)
        .animation(Motion.quick(reduceMotion), value: model.document.ttsSegments.isEmpty)
        .animation(Motion.quick(reduceMotion), value: model.isAudioOnly)
        .task { await model.load() }
        .onDisappear {
            model.player.pause()
            SubtitleTTS.stopPreview()
        }
    }

    private var timelineHeight: CGFloat {
        let ttsHeight = model.document.ttsSegments.isEmpty ? 0 : Int(TimelineMetrics.audioLaneHeight + TimelineMetrics.rowSpacing)
        if model.isAudioOnly {
            let rows = 24 + 44 + model.document.lanes.count * 44 + ttsHeight + 26
            return CGFloat(rows) + 46
        }
        let rows = 24 + 64 + model.document.lanes.count * 44 + ttsHeight + 26 * 3
        return CGFloat(rows) + 46
    }

    // MARK: 顶部工具栏

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { model.undo() } label: {
                LucideImage(.undo2)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canUndo)
            .help(L("撤销 ⌘Z"))
            .accessibilityLabel(L("撤销 ⌘Z"))

            Button { model.redo() } label: {
                LucideImage(.redo2)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canRedo)
            .help(L("重做 ⇧⌘Z"))
            .accessibilityLabel(L("重做 ⇧⌘Z"))

            Button { model.splitAtPlayhead() } label: {
                LucideImage(.columns2)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canSplit)
            .help(L("在播放头处分割 S"))
            .accessibilityLabel(L("在播放头处分割 S"))

            Divider().frame(height: 20)

            Button { model.togglePlay() } label: {
                LucideImage(model.isPlaying ? .pause : .play)
                    .frame(width: 18)
                    .symbolReplaceTransition(reduceMotion: reduceMotion)
            }
            .buttonStyle(.bordered)
            .help(L("播放 / 暂停 空格"))
            .accessibilityLabel(L("播放 / 暂停 空格"))

            Text(CompletionNotifier.format(model.currentTime)).monospacedDigit()
            Text("/").foregroundStyle(.secondary)
            Text(CompletionNotifier.format(model.timelineDuration)).monospacedDigit().foregroundStyle(.secondary)

            Spacer()

            if !model.isAudioOnly {
                Button { model.autoFocusFromClicksTapped() } label: { Text(L("自动聚焦")) }
                    .buttonStyle(.bordered)
                    .disabled(model.isExporting || !model.hasRecordedClicks)
                    .help(model.hasRecordedClicks
                          ? L("按录制时记录的点击位置自动生成聚焦段")
                          : L("本次录制未记录点击（需在录制设置中开启点击标记）"))
                Button { model.captureFrameTapped() } label: { Text(L("截帧")) }
                    .buttonStyle(.bordered)
                    .disabled(model.isExporting)
                    .help(L("把当前帧存为 PNG 并打开标注"))
                Menu {
                    Button(L("全屏水印")) { model.chooseWatermark(.tiled) }
                    Button(L("图片水印")) { model.chooseWatermarkImage() }
                    if model.watermark != nil {
                        Divider()
                        Button(L("移除水印"), role: .destructive) { model.removeWatermark() }
                    }
                } label: {
                    LucideImage(.badge)
                    Text(L("水印"))
                }
                .menuStyle(.borderedButton)
                .disabled(model.isExporting)
                .help(L("添加或切换水印"))
                Button { model.exportGIFTapped() } label: { Text(L("GIF")) }
                    .buttonStyle(.bordered)
                    .disabled(model.isExporting || model.duration <= 0)
            }
            Button { model.transcribeTapped() } label: {
                if model.isTranscribing {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text("\(Int(model.transcriptionProgress * 100))%").monospacedDigit()
                    }
                } else {
                    Text(L("转写字幕"))
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.isTranscribing || model.isExporting || model.duration <= 0 || !model.subtitleCues.isEmpty)
            .help(model.isTranscribing
                  ? transcribeProgressText
                  : (model.subtitleCues.isEmpty
                     ? L("用系统语音识别为当前剪辑生成字幕（跟随系统语言）")
                     : L("已生成字幕；删除全部字幕后可重新转写")))
            Button {
                model.reloadTTSVoices(syncFromSettings: true)
                model.showTTSPopover.toggle()
            } label: {
                if model.isGeneratingTTS {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text("\(Int(model.ttsProgress * 100))%").monospacedDigit()
                    }
                } else {
                    Text(L("字幕配音"))
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.isGeneratingTTS || model.isExporting || model.subtitleCues.isEmpty)
            .help(model.isGeneratingTTS ? ttsProgressText : L("将字幕合成为配音音轨"))
            .popover(isPresented: $model.showTTSPopover, arrowEdge: .bottom) {
                ttsPopover
            }
            Button { model.exportSRTTapped() } label: { Text(L("导出字幕")) }
                .buttonStyle(.bordered)
                .disabled(model.isExporting || model.subtitleCues.isEmpty)
                .help(L("把字幕导出为 SRT 文件"))
            Button { model.deleteTapped() } label: {
                LucideImage(.trash2)
            }
            .buttonStyle(.bordered)
            .disabled(model.isExporting)
            .help(L("删除录像文件"))
            .accessibilityLabel(L("删除录像文件"))
            Button {
                model.exportTapped()
            } label: {
                if model.isExporting {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text(L("导出"))
                    }
                } else {
                    Text(L("导出"))
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isExporting || model.duration <= 0)
        }
    }

    // MARK: 中央预览

    private var preview: some View {
        PlayerView(player: model.player, prepareForFullscreen: model.prepareForFullscreen)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: model.isFullscreen ? 0 : 6))
            .overlay {
                switch model.loadState {
                case .loading:
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.regular)
                        Text(L("正在加载媒体…"))
                            .font(SettingsAppearance.detailFont)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .transition(.opacity)
                case .failed(let message):
                    Label(message, lucideIcon: .triangleAlert)
                        .font(SettingsAppearance.bodyFont)
                        .foregroundStyle(.white)
                        .padding(14)
                        .background(Color.red.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                        .transition(.opacity)
                case .ready:
                    if model.isAudioOnly {
                        VStack(spacing: 10) {
                            LucideImage(.audioLines, size: 44)
                                .foregroundStyle(.white.opacity(0.55))
                            Text(L("音频编辑中"))
                                .font(SettingsAppearance.detailFont)
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
            }
            .overlay {
                if !model.isFullscreen, let id = model.editingFocusID,
                   let focus = model.document.focuses.first(where: { $0.id == id }) {
                    FocusRectEditor(rect: focus.rect, videoAspect: model.videoAspect,
                                    onBeginEdit: { model.pushUndo() },
                                    onChange: { model.updateFocusRect($0) },
                                    onDone: { model.finishFocusEdit() })
                        .transition(.opacity)
                }
            }
            .overlay {
                if !model.isFullscreen, model.editingAnnotationID != nil {
                    GeometryReader { geometry in
                        let width = min(geometry.size.width, geometry.size.height * max(model.videoAspect, 0.1))
                        let height = width / max(model.videoAspect, 0.1)
                        WorkbenchAnnotationCanvasView(canvas: model.annotationCanvas)
                            .frame(width: width, height: height)
                            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if !model.isFullscreen, model.editingAnnotationID != nil {
                    AnnotationFloatingToolbar(model: model)
                        .padding(.bottom, 8)
                        .transition(Motion.opacityOrSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
                }
            }
            .overlay(alignment: .bottom) {
                if model.editingAnnotationID == nil, let cue = model.currentSubtitleCue {
                    Text(cue.text)
                        .font(.system(size: 15, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.6),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .padding(.bottom, 14)
                        .allowsHitTesting(false)
                        .id(cue.id)
                        .transition(.opacity)
                }
            }
            .animation(Motion.quick(reduceMotion), value: model.currentSubtitleCue?.id)
            .animation(Motion.quick(reduceMotion), value: model.editingAnnotationID != nil)
            .animation(Motion.quick(reduceMotion), value: model.editingFocusID != nil)
            .animation(Motion.quick(reduceMotion), value: model.loadState)
    }

    private var transcribeProgressText: String {
        String(format: L("正在转写… %d%%"), Int(model.transcriptionProgress * 100))
    }

    private var ttsProgressText: String {
        String(format: L("正在生成配音… %d%%"), Int(model.ttsProgress * 100))
    }

    private var ttsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("字幕配音（TTS）"))
                .font(.headline)
            Picker(L("配音引擎"), selection: Binding(
                get: { model.ttsProvider },
                set: { model.setTTSProvider($0) }
            )) {
                ForEach(TTSProvider.allCases) { p in
                    Text(p.label).tag(p)
                }
            }
            .pickerStyle(.segmented)
            if model.ttsProvider == .xunfei {
                HStack(spacing: 6) {
                    LucideImage(settings.isXunfeiTTSConfigured ? .circleCheck : .triangleAlert)
                        .foregroundStyle(settings.isXunfeiTTSConfigured ? Color.green : Color.orange)
                    Text(settings.isXunfeiTTSConfigured
                         ? String(format: L("讯飞已配置（%@）"), settings.ttsXunfeiAppID.trimmingCharacters(in: .whitespacesAndNewlines))
                         : L("尚未配置讯飞认证"))
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("设置…")) {
                        model.showTTSPopover = false
                        StatusItemController.showSettings(section: "tts")
                    }
                    .controlSize(.small)
                }
            }
            Picker(L("音色"), selection: Binding(
                get: { model.ttsVoiceID },
                set: {
                    model.ttsVoiceID = $0
                    model.persistSelectedTTSVoice()
                }
            )) {
                ForEach(model.availableVoices) { voice in
                    Text(voice.displayName).tag(voice.id)
                }
                if model.ttsProvider == .xunfei {
                    Text(L("自定义发音人（vcn）…")).tag(XunfeiVoices.customOptionID)
                }
            }
            .frame(width: 280)
            if model.ttsProvider == .xunfei && model.ttsVoiceID == XunfeiVoices.customOptionID {
                TextField(L("输入讯飞 vcn，如 x4_yezi"), text: $model.ttsCustomXunfeiVoice)
                    .textFieldStyle(.roundedBorder)
                    .font(SettingsAppearance.detailFont)
                    .onChange(of: model.ttsCustomXunfeiVoice) { _ in
                        model.persistSelectedTTSVoice()
                    }
            }
            HStack {
                Text(L("语速")).font(SettingsAppearance.detailFont)
                Slider(value: $model.ttsRate, in: 0.7...1.5, step: 0.05)
                Text(String(format: "%.2f×", model.ttsRate))
                    .font(SettingsAppearance.detailFont).monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L("配音音量")).font(SettingsAppearance.detailFont)
                Slider(value: Binding(get: { model.document.ttsVolume },
                                      set: { model.setTTSVolume($0) }), in: 0...1)
                Text("\(Int(model.document.ttsVolume * 100))%")
                    .font(SettingsAppearance.detailFont).monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Button(L("生成配音")) {
                    model.showTTSPopover = false
                    Task { await model.generateAllTTS() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.subtitleCues.isEmpty || model.isGeneratingTTS ||
                          (model.ttsProvider == .xunfei && !settings.isXunfeiTTSConfigured))
                if !model.document.ttsSegments.isEmpty {
                    Button(L("清除配音"), role: .destructive) {
                        model.clearTTS()
                        model.showTTSPopover = false
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(width: 312)
    }

    // MARK: 右侧属性面板

    private var propertiesPanel: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    switch model.selection {
                    case .clip(let id): clipProperties(id)
                    case .lane(let index): laneProperties(index)
                    case .ttsLane: ttsProperties()
                    case .focus(let id): focusProperties(id)
                    case .annotation(let id): annotationProperties(id)
                    case .audioGain(let id): gainProperties(id)
                    case .cue(let id): cueProperties(id)
                    case nil: documentProperties()
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(Motion.quick(reduceMotion), value: model.selection)
            }
            .frame(maxHeight: .infinity)
            if let status = model.status {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Text(status)
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { model.status = nil } label: {
                        LucideImage(.x, size: 10)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L("关闭提示"))
                    .accessibilityLabel(L("关闭提示"))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .transition(.opacity)
            }
        }
        .animation(Motion.quick(reduceMotion), value: model.status)
        .background(SettingsAppearance.color(SettingsAppearance.sidebar))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    func sectionTitle(_ text: String) -> some View {
        Text(text).font(SettingsAppearance.detailFont.weight(.semibold)).foregroundStyle(.secondary)
    }

    var videoSizeText: CGSize { model.videoSize }
}
