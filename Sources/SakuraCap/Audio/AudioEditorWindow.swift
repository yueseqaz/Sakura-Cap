// [INPUT]: 依赖WorkbenchViewModel、共用呈现器与 LucideImage。
// [OUTPUT]: 提供音频编辑入口与音频编辑视图。
// [POS]: Audio 的编辑界面，复用工作台文档和时间轴。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVFoundation
import SwiftUI

// MARK: - 窗口与呈现

/// 音频编辑器入口：窗口创建/去重/快捷键/关窗确认统一在 MediaEditorWindowPresenter，
/// 此处保留类名与 show(url:origin:) 接口，调用方无需改动。
@MainActor
final class AudioEditorPresenter {
    static let shared = AudioEditorPresenter()

    func show(url: URL, origin: TrimOrigin) {
        MediaEditorWindowPresenter.shared.show(url: url, origin: origin, kind: .audioEditor)
    }
}

// MARK: - 页面

private final class AudioEditorUIState: ObservableObject {
    @Published var showsTranscript = false
}

struct AudioEditorView: View {
    @ObservedObject var model: WorkbenchViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var transcript = AudioTranscriptModel()
    @StateObject private var ui = AudioEditorUIState()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ZStack {
                AudioWaveform(model: model)
                if model.duration <= 0 {
                    VStack(spacing: 6) {
                        if let status = model.status {
                            Text(status)
                                .font(SettingsAppearance.detailFont)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.small)
                            Text(L("正在加载音频…"))
                                .font(SettingsAppearance.detailFont)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 110, maxHeight: 160)
            Divider()
            AudioTimeline(model: model)
                .frame(maxWidth: .infinity, minHeight: timelineMinHeight)
            Divider()
            inspector
                .animation(Motion.quick(reduceMotion), value: model.selection)
        }
        .background(SettingsAppearance.color(SettingsAppearance.canvas))
        .tint(SettingsAppearance.color(SettingsAppearance.accent))
        .frame(minWidth: 540, minHeight: 400)
        .task { await model.load() }
        .onDisappear { model.player.pause() }
        .sheet(isPresented: $ui.showsTranscript) {
            AudioTranscriptSheet(model: transcript)
        }
    }

    private var timelineMinHeight: CGFloat {
        20 + 40 + CGFloat(model.document.lanes.count) * 30 + 12
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { model.undo() } label: { LucideImage(.undo2) }
                .buttonStyle(.bordered).disabled(!model.canUndo).help(L("撤销 ⌘Z"))
                .accessibilityLabel(L("撤销 ⌘Z"))
            Button { model.redo() } label: { LucideImage(.redo2) }
                .buttonStyle(.bordered).disabled(!model.canRedo).help(L("重做 ⇧⌘Z"))
                .accessibilityLabel(L("重做 ⇧⌘Z"))
            Button { model.splitAtPlayhead() } label: { LucideImage(.columns2) }
                .buttonStyle(.bordered).disabled(!model.canSplit).help(L("在播放头处分割 S"))
                .accessibilityLabel(L("在播放头处分割 S"))
            Divider().frame(height: 20)
            Button { model.togglePlay() } label: {
                LucideImage(model.isPlaying ? .pause : .play)
                    .frame(width: 18)
                    .symbolReplaceTransition()
            }
            .buttonStyle(.bordered).help(L("播放 / 暂停 空格"))
            .accessibilityLabel(L("播放 / 暂停 空格"))
            Text(CompletionNotifier.format(model.currentTime)).monospacedDigit()
            Text("/").foregroundStyle(.secondary)
            Text(CompletionNotifier.format(model.timelineDuration)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            if model.isExporting { ProgressView().controlSize(.small).transition(.opacity) }
            if let status = model.status {
                Text(status).font(SettingsAppearance.detailFont).foregroundStyle(.secondary).lineLimit(1)
                    .transition(.opacity)
            }
            Button {
                ui.showsTranscript = true
                Task { await transcript.transcribe(url: model.sourceURL, duration: model.duration) }
            } label: {
                Label(L("转写"), lucideIcon: .scanText)
            }
            .buttonStyle(.bordered)
            .disabled(transcript.isTranscribing || model.isExporting || model.duration <= 0)
            .help(L("把录音转成文字"))
            Button(L("导出")) { model.exportTapped() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isExporting || model.duration <= 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// 底部操作区：按选中对象显示（片段 → 淡入淡出/静音/删除；音量段 → 音量/静音/删除）
    private var inspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.selection {
            case .clip(let id):
                if let clip = model.document.clips.first(where: { $0.id == id }) {
                    // 控件一行放不下时自动换成两行，避免「片段静音/删除片段」被裁出视野
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            clipHeader
                            fadeSlider(label: L("声音淡入"), value: clip.fadeIn) { model.setClipFade(.in, $0, forClip: id) }
                            fadeSlider(label: L("声音淡出"), value: clip.fadeOut) { model.setClipFade(.out, $0, forClip: id) }
                            clipVolumeControls(clip: clip, id: id)
                            clipMuteToggle(clip: clip, id: id)
                            Spacer(minLength: 12)
                            clipDeleteButton(id: id)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 14) {
                                clipHeader
                                fadeSlider(label: L("声音淡入"), value: clip.fadeIn) { model.setClipFade(.in, $0, forClip: id) }
                                fadeSlider(label: L("声音淡出"), value: clip.fadeOut) { model.setClipFade(.out, $0, forClip: id) }
                            }
                            HStack(spacing: 14) {
                                clipVolumeControls(clip: clip, id: id)
                                clipMuteToggle(clip: clip, id: id)
                                Spacer(minLength: 12)
                                clipDeleteButton(id: id)
                            }
                        }
                    }
                }
            case .audioGain(let id):
                if let gain = model.document.audioGains.first(where: { $0.id == id }) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            gainHeader
                            gainVolumeControls(gain: gain, id: id)
                            Button(gain.volume == 0 ? L("恢复音量") : L("静音此段")) { model.toggleGainMute(id) }
                                .buttonStyle(.bordered)
                            Spacer(minLength: 12)
                            Button(L("删除音量段"), role: .destructive) { model.removeGain(id) }
                                .buttonStyle(.bordered)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 14) {
                                gainHeader
                                gainVolumeControls(gain: gain, id: id)
                            }
                            HStack(spacing: 14) {
                                Button(gain.volume == 0 ? L("恢复音量") : L("静音此段")) { model.toggleGainMute(id) }
                                    .buttonStyle(.bordered)
                                Spacer(minLength: 12)
                                Button(L("删除音量段"), role: .destructive) { model.removeGain(id) }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            default:
                HStack(spacing: 12) {
                    Text(L("在时间轴上：拖边缘裁剪片段，拖动排序；音量轨上拖拽创建音量段。"))
                        .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
                    Spacer()
                    if !model.document.lanes.isEmpty {
                        Menu(L("在播放头添加音量段")) {
                            ForEach(Array((model.media?.audioTracks ?? []).enumerated()), id: \.offset) { index, track in
                                Button(track.title) {
                                    let start = min(model.currentTime, max(0, model.duration - 0.5))
                                    let end = min(model.duration, start + 3)
                                    guard end - start >= 0.2 else { return }
                                    model.createGainRange(laneIndex: index,
                                                          timelineStart: start,
                                                          timelineEnd: end)
                                }
                            }
                        }
                        .fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 54, alignment: .center)
    }

    private var clipHeader: some View {
        Text(L("音频片段")).font(SettingsAppearance.detailFont.weight(.semibold)).foregroundStyle(.secondary)
    }

    private var gainHeader: some View {
        Text(L("音量段")).font(SettingsAppearance.detailFont.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func clipVolumeControls(clip: WorkbenchClip, id: UUID) -> some View {
        HStack(spacing: 6) {
            Text(L("音量")).font(SettingsAppearance.detailFont)
            Slider(value: Binding(get: { clip.volume },
                                  set: { model.setClipVolume($0, forClip: id) }), in: 0...2)
                .controlSize(.small).frame(width: 90)
            Text("\(Int(clip.volume * 100))%").monospacedDigit()
                .font(SettingsAppearance.detailFont).frame(width: 40)
        }
    }

    private func clipMuteToggle(clip: WorkbenchClip, id: UUID) -> some View {
        Toggle(L("片段静音"), isOn: Binding(get: { clip.muted }, set: { _ in model.toggleClipMute(id) }))
            .font(SettingsAppearance.detailFont)
    }

    private func clipDeleteButton(id: UUID) -> some View {
        Button(L("删除片段"), role: .destructive) { model.deleteClip(id) }
            .buttonStyle(.bordered)
            .disabled(model.document.clips.count <= 1)
    }

    private func gainVolumeControls(gain: WorkbenchAudioGain, id: UUID) -> some View {
        HStack(spacing: 6) {
            Text(L("音量")).font(SettingsAppearance.detailFont)
            Slider(value: Binding(get: { gain.volume }, set: { model.setGainVolume($0, id: id) }), in: 0...1)
                .controlSize(.small).frame(width: 110)
            Text("\(Int(gain.volume * 100))%")
                .monospacedDigit()
                .font(SettingsAppearance.detailFont)
                .frame(width: 40, alignment: .trailing)
        }
    }

    private func fadeSlider(label: String, value: Double, onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(label).font(SettingsAppearance.detailFont)
            Slider(value: Binding(get: { value }, set: { onChange($0) }), in: 0...2)
                .controlSize(.small).frame(width: 90)
            Text("\(String(format: "%.1f", value))s").monospacedDigit()
                .font(SettingsAppearance.detailFont).foregroundStyle(.secondary).frame(width: 32)
        }
    }
}

// MARK: - 转写结果

struct AudioTranscriptSheet: View {
    @ObservedObject var model: AudioTranscriptModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(L("转写结果")).font(SettingsAppearance.titleFont)
                Spacer()
                if model.isTranscribing { ProgressView().controlSize(.small) }
            }
            Divider()
            if model.isTranscribing {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                Text(L("正在转写…"))
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            } else if let error = model.error {
                Text(error)
                    .font(SettingsAppearance.bodyFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.error))
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.text.isEmpty {
                Text(L("没有可转写的内容。"))
                    .font(SettingsAppearance.bodyFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            } else {
                ScrollView {
                    Text(model.text)
                        .font(SettingsAppearance.bodyFont)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            HStack {
                Button(L("复制")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.text, forType: .string)
                }
                .disabled(model.text.isEmpty)
                Spacer()
                Button(L("关闭")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 340)
    }
}
