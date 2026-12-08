// [INPUT]: 依赖工作台选择、可撤销编辑命令与原生颜色控件。
// [OUTPUT]: 提供片段、特效、字幕和水印属性界面。
// [POS]: 工作台右侧属性面板，绑定当前文档与选择。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

extension WorkbenchView {
    func documentProperties() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("视频"))
            LabeledRow(label: L("分辨率"), value: "\(Int(videoSizeText.width))×\(Int(videoSizeText.height))")
            LabeledRow(label: L("时长"), value: CompletionNotifier.format(model.timelineDuration))
            if !model.document.lanes.isEmpty {
                sectionTitle(L("音轨"))
                ForEach(model.document.lanes.indices, id: \.self) { index in
                    if index < model.media?.audioTracks.count ?? 0 {
                        laneVolumeRow(index: index, title: model.media!.audioTracks[index].title)
                    }
                }
            }
            Text(model.isAudioOnly
                 ? L("在音量轨上拖拽创建音量段；点击片段或音轨编辑属性。")
                 : L("在轨道上拖拽创建聚焦 / 标注 / 音量段；点击片段或音轨编辑属性。"))
                .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
            if !model.document.ttsSegments.isEmpty {
                ttsProperties()
            }
            if let watermark = model.watermark {
                watermarkProperties(watermark)
            }
        }
    }

    func ttsProperties() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("字幕配音"))
            LabeledRow(label: L("配音条数"), value: "\(model.document.ttsSegments.count)")
            HStack {
                Text(L("配音音量")).font(SettingsAppearance.detailFont)
                Slider(value: Binding(get: { model.document.ttsVolume },
                                      set: { model.setTTSVolume($0) }), in: 0...1)
                Text("\(Int(model.document.ttsVolume * 100))%")
                    .font(SettingsAppearance.detailFont).monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Toggle(L("静音配音"), isOn: Binding(
                    get: { model.document.ttsMuted },
                    set: { _ in model.toggleTTSMute() }))
                    .font(SettingsAppearance.detailFont)
                Spacer()
                Button(L("清除配音"), role: .destructive) { model.clearTTS() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func watermarkBinding<Value: Equatable>(_ keyPath: WritableKeyPath<WatermarkConfiguration, Value>,
                                                    fallback: Value) -> Binding<Value> {
        Binding(get: { model.watermark?[keyPath: keyPath] ?? fallback },
                set: { model.updateWatermark(keyPath, to: $0) })
    }

    func watermarkProperties(_ watermark: WatermarkConfiguration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("水印"))
            Picker(L("水印模式"), selection: watermarkBinding(\.mode, fallback: watermark.mode)) {
                ForEach(WatermarkMode.allCases) { mode in Text(mode.label).tag(mode) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("watermark.mode")
            TextField(L("输入水印文字"), text: watermarkBinding(\.text, fallback: watermark.text))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L("水印文字"))
                .accessibilityIdentifier("watermark.text")
            ColorPicker(L("文字颜色"), selection: Binding(
                get: { Color(nsColor: model.watermark?.color ?? .white) },
                set: { model.updateWatermark(\.colorHex, to: NSColor($0).hexString) }), supportsOpacity: false)
                .font(SettingsAppearance.detailFont)
                .accessibilityIdentifier("watermark.color")
            if watermark.mode == .single {
                Picker(L("位置"), selection: watermarkBinding(\.position, fallback: watermark.position)) {
                    ForEach(WatermarkPosition.allCases) { position in Text(position.label).tag(position) }
                }
            }
            HStack {
                Text(L("粗细")).font(SettingsAppearance.detailFont)
                Slider(value: watermarkBinding(\.fontWeight, fallback: watermark.fontWeight), in: -1...1)
                Text(String(format: "%.1f", watermark.fontWeight)).monospacedDigit()
                    .font(SettingsAppearance.detailFont)
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L("透明度")).font(SettingsAppearance.detailFont)
                Slider(value: watermarkBinding(\.opacity, fallback: watermark.opacity), in: 0.05...1)
                Text("\(Int(watermark.opacity * 100))%").monospacedDigit()
                    .font(SettingsAppearance.detailFont)
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L("大小")).font(SettingsAppearance.detailFont)
                Slider(value: watermarkBinding(\.scale, fallback: watermark.scale), in: 0.25...4)
                Text(String(format: "%.1f×", watermark.scale)).monospacedDigit()
                    .font(SettingsAppearance.detailFont)
                    .frame(width: 44, alignment: .trailing)
            }
            HStack {
                Text(L("旋转")).font(SettingsAppearance.detailFont)
                Slider(value: watermarkBinding(\.rotation, fallback: watermark.rotation), in: -180...180)
                Text("\(Int(watermark.rotation.rounded()))°").monospacedDigit()
                    .font(SettingsAppearance.detailFont)
                    .frame(width: 44, alignment: .trailing)
            }
            if watermark.mode == .tiled {
                HStack {
                    Text(L("间距")).font(SettingsAppearance.detailFont)
                    Slider(value: watermarkBinding(\.spacing, fallback: watermark.spacing), in: 1...4)
                    Text(String(format: "%.1f", watermark.spacing)).monospacedDigit()
                        .font(SettingsAppearance.detailFont)
                        .frame(width: 44, alignment: .trailing)
                }
            }
            if watermark.imagePath != nil {
                Button(L("更换图片")) { model.chooseWatermarkImage() }
                    .buttonStyle(.bordered)
                Button(L("移除图片")) { model.updateWatermark(\.imagePath, to: nil) }
                    .buttonStyle(.bordered)
            }
            Button(L("移除水印"), role: .destructive) { model.removeWatermark() }
                .buttonStyle(.bordered)
        }
    }

    func clipProperties(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(model.isAudioOnly ? L("音频片段") : L("视频片段"))
            if let clip = model.document.clips.first(where: { $0.id == id }) {
                LabeledRow(label: L("时长"), value: CompletionNotifier.format(clip.duration))
                LabeledRow(label: L("源区间"),
                           value: "\(CompletionNotifier.format(clip.sourceIn)) – \(CompletionNotifier.format(clip.sourceOut))")
                HStack {
                    Text(L("音量")).font(SettingsAppearance.detailFont)
                    Slider(value: Binding(get: { clip.volume },
                                          set: { model.setClipVolume($0, forClip: id) }), in: 0...2)
                        .controlSize(.small)
                    Text("\(Int(clip.volume * 100))%").monospacedDigit()
                        .font(SettingsAppearance.detailFont)
                        .frame(width: 44, alignment: .trailing)
                }
                Toggle(L("片段静音"), isOn: Binding(
                    get: { clip.muted },
                    set: { _ in model.toggleClipMute(id) }))
                    .font(SettingsAppearance.detailFont)
                fadeRow(label: L("声音淡入"), value: clip.fadeIn) { model.setClipFade(.in, $0, forClip: id) }
                fadeRow(label: L("声音淡出"), value: clip.fadeOut) { model.setClipFade(.out, $0, forClip: id) }
                Button(L("删除片段"), role: .destructive) { model.deleteClip(id) }
                    .buttonStyle(.bordered)
                    .disabled(model.document.clips.count <= 1)
            }
        }
    }

    private func fadeRow(label: String, value: Double, onChange: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(SettingsAppearance.detailFont)
                Spacer()
                Text("\(String(format: "%.1f", value))s")
                    .font(SettingsAppearance.detailFont).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: { onChange($0) }), in: 0...2)
                .controlSize(.small)
        }
    }

    func laneProperties(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("音轨"))
            if index < model.media?.audioTracks.count ?? 0 {
                laneVolumeRow(index: index, title: model.media!.audioTracks[index].title)
                Toggle(L("整轨静音"), isOn: Binding(
                    get: { model.document.lanes.indices.contains(index) && model.document.lanes[index].muted },
                    set: { _ in model.toggleLaneMute(index) }))
                    .font(SettingsAppearance.detailFont)
            }
        }
    }

    private func laneVolumeRow(index: Int, title: String) -> some View {
        HStack {
            Text(title).font(SettingsAppearance.detailFont)
            Spacer()
            Slider(value: Binding(
                get: { model.document.lanes.indices.contains(index) ? model.document.lanes[index].volume : 1 },
                set: { model.setLaneVolume($0, lane: index) }), in: 0...1)
                .frame(width: 100)
            Text("\(Int((model.document.lanes.indices.contains(index) ? model.document.lanes[index].volume : 1) * 100))%")
                .font(SettingsAppearance.detailFont).monospacedDigit()
                .frame(width: 36, alignment: .trailing)
        }
    }

    func focusProperties(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("画面聚焦"))
            if let focus = model.document.focuses.first(where: { $0.id == id }) {
                LabeledRow(label: L("范围"),
                           value: "\(CompletionNotifier.format(focus.sourceIn)) – \(CompletionNotifier.format(focus.sourceOut))")
                HStack {
                    Text(L("放大倍数")).font(SettingsAppearance.detailFont)
                    Spacer()
                    Text(String(format: "%.1f×", focus.zoom))
                        .font(SettingsAppearance.detailFont).monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Slider(value: Binding(get: { focus.zoom },
                                      set: { model.setFocusZoom($0, id: id) }), in: 1...6)
                    .controlSize(.small)
                Text(L("框选的是聚焦的区域；放大几倍在这里拖滑杆决定。"))
                    .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
                if model.editingFocusID == id {
                    Button(L("完成聚焦")) { model.finishFocusEdit() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(L("编辑聚焦框")) { model.beginFocusEdit(id) }
                        .buttonStyle(.bordered)
                }
                Button(L("删除聚焦"), role: .destructive) { model.removeFocus(id) }
                    .buttonStyle(.bordered)
            }
        }
    }

    /// 音量段属性：就地调音量 / 静音 / 删除（段的两端在时间轴上直接拖）
    func gainProperties(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("音量段"))
            if let gain = model.document.audioGains.first(where: { $0.id == id }) {
                if let tracks = model.media?.audioTracks,
                   tracks.indices.contains(gain.laneIndex) {
                    Text(tracks[gain.laneIndex].title)
                        .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
                }
                LabeledRow(label: L("范围"),
                           value: "\(CompletionNotifier.format(gain.sourceIn)) – \(CompletionNotifier.format(gain.sourceOut))")
                HStack {
                    Text(L("音量")).font(SettingsAppearance.detailFont)
                    Spacer()
                    Text("\(Int(gain.volume * 100))%")
                        .font(SettingsAppearance.detailFont).monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Slider(value: Binding(get: { gain.volume },
                                      set: { model.setGainVolume($0, id: id) }), in: 0...1)
                    .controlSize(.small)
                HStack {
                    Button(gain.volume == 0 ? L("恢复音量") : L("静音此段")) { model.toggleGainMute(id) }
                        .buttonStyle(.bordered)
                    Button(L("删除音量段"), role: .destructive) { model.removeGain(id) }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    /// 字幕条属性：就地编辑文本（识别错了直接改）、删除
    func cueProperties(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("字幕"))
            if let cue = model.document.subtitles.first(where: { $0.id == id }) {
                TextField(L("字幕文本"),
                          text: Binding(get: { cue.text },
                                        set: { model.updateCueText(id: id, text: $0) }),
                          axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                    .font(SettingsAppearance.detailFont)
                LabeledRow(label: L("范围"),
                           value: "\(CompletionNotifier.format(cue.start)) – \(CompletionNotifier.format(cue.end))")
                Text(L("两端夹点可在时间轴字幕轨上拖动调整。"))
                    .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button(model.previewingTTSID == id ? L("停止") : L("试听")) {
                        model.previewTTS(forCueID: id)
                    }
                    .disabled(cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    let hasTTS = model.document.ttsSegments.contains { $0.cueID == id }
                    Button(hasTTS ? L("更新此条配音") : L("生成此条配音")) {
                        Task { await model.generateTTS(forCueID: id) }
                    }
                    .disabled(cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isGeneratingTTS)
                    Button(L("删除字幕"), role: .destructive) { model.removeCue(id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .lineLimit(1)
            }
        }
    }

    func annotationProperties(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(L("标注段"))
            if let segment = model.document.annotations.first(where: { $0.id == id }) {
                LabeledRow(label: L("范围"),
                           value: "\(CompletionNotifier.format(segment.sourceIn)) – \(CompletionNotifier.format(segment.sourceOut))")
                if model.editingAnnotationID == id {
                    Text(L("工具栏在预览画面下方，直接在画面上绘制。"))
                        .font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
                    Button(L("完成标注")) { model.finishAnnotationSelection(commit: true) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(L("编辑标注")) { model.beginAnnotationSelection(id) }
                        .buttonStyle(.bordered)
                }
                Button(L("删除标注段"), role: .destructive) { model.removeAnnotation(id) }
                    .buttonStyle(.bordered)
            }
        }
    }
}

private struct LabeledRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label).font(SettingsAppearance.detailFont).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(SettingsAppearance.detailFont).monospacedDigit()
        }
    }
}
