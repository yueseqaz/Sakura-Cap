// [INPUT]: 依赖应用翻译和 MiMo 设置、SubtitleTTS 与统一设置行组件。
// [OUTPUT]: 提供翻译服务与字幕配音设置分区。
// [POS]: PanelView 的服务设置扩展，承载认证、音色和试听入口。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import SwiftUI

extension PanelView {
    // MARK: - 翻译

    var translateSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            group("翻译与 AI 服务") {
                settingRow("服务商") {
                    Picker("服务商", selection: $settings.translateProvider) {
                        ForEach(TranslateProvider.allCases) { p in Text(p.label).tag(p) }
                    }.pickerStyle(.segmented).labelsHidden()
                }
                // 明示当前生效的服务：文本翻译 / OCR 翻译实际走的就是它
                HStack(spacing: 6) {
                    LucideImage(activeProviderConfigured ? .circleCheck : .circleDashed)
                        .foregroundStyle(SettingsAppearance.color(activeProviderConfigured ? SettingsAppearance.success : SettingsAppearance.warning))
                    Text(activeProviderStatus)
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if settings.translateProvider != .deepSeek {
                    fieldRow("API 地址") {
                        TextField("https://…/v1", text: $settings.translateBaseURL)
                            .accessibilityLabel(L("API 地址"))
                    }
                    settingRow("接口格式") {
                        Picker("接口格式", selection: $settings.translateCustomFormat) {
                            ForEach(CustomAPIFormat.allCases) { f in Text(f.label).tag(f.rawValue) }
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                }
                fieldRow("API Key") {
                    HStack(spacing: 8) {
                        SecureField("", text: settings.translateProvider == .deepSeek ? $settings.translateAPIKey : $settings.translateCustomAPIKey)
                            .accessibilityLabel(L("API Key"))
                        Button("清除") { ui.confirmClearKey = true }
                            .disabled(!activeProviderConfigured)
                            .confirmationDialog(L("确定清除当前服务的 API Key 吗？"), isPresented: $ui.confirmClearKey, titleVisibility: .visible) {
                                Button(L("清除"), role: .destructive) {
                                    if settings.translateProvider == .deepSeek {
                                        settings.translateAPIKey = ""
                                    } else {
                                        settings.translateCustomAPIKey = ""
                                    }
                                }
                                Button(L("取消"), role: .cancel) {}
                            }
                    }
                }
                fieldRow("模型") {
                    HStack(spacing: 8) {
                        if settings.activeTranslateModels.isEmpty || ui.manualModelEntry {
                            TextField("", text: settings.translateProvider == .deepSeek ? $settings.translateModel : $settings.translateCustomModel)
                                .accessibilityLabel(L("模型"))
                        } else {
                            Picker("模型", selection: settings.translateProvider == .deepSeek ? $settings.translateModel : $settings.translateCustomModel) {
                                ForEach(settings.activeTranslateModels, id: \.self) { m in Text(m).tag(m) }
                            }.labelsHidden()
                        }
                        if !settings.activeTranslateModels.isEmpty {
                            Button(ui.manualModelEntry ? L("列表选择") : L("手动输入")) {
                                withAnimation(Motion.quick(reduceMotion)) {
                                    ui.manualModelEntry.toggle()
                                }
                            }
                        }
                        Button {
                            fetchModels()
                        } label: {
                            if ui.isFetchingModels {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(L("获取中…"))
                                }
                            } else {
                                Text(L("获取模型"))
                            }
                        }
                        .disabled(ui.isFetchingModels || !activeProviderConfigured)
                    }
                }
                footnote("密钥保存在本机，仅发送给所选翻译服务。")
            }
            group("翻译偏好") {
                settingRow("原文语言") {
                    Picker("原文语言", selection: $settings.translateSourceLang) {
                        ForEach(TranslateLanguage.allCases.filter { $0 != .mutual }) { l in Text(l.label).tag(l.rawValue) }
                    }.labelsHidden().frame(width: pickerWidth)
                }
                settingRow("译文语言") {
                    Picker("译文语言", selection: $settings.translateTargetLang) {
                        ForEach(TranslateLanguage.allCases.filter { $0 != .auto }) { l in Text(l.label).tag(l.rawValue) }
                    }.labelsHidden().frame(width: pickerWidth)
                }
                settingRow("翻译风格") {
                    Picker("翻译风格", selection: $settings.translateStyle) {
                        ForEach(TranslateStyle.allCases) { s in Text(s.label).tag(s.rawValue) }
                    }.labelsHidden().frame(width: pickerWidth)
                }
            }
        }
    }

    /// 当前生效服务的描述：翻译窗口与 OCR 都走这个
    private var activeProviderStatus: String {
        guard activeProviderConfigured else { return L("已选择服务，尚未配置 API Key") }
        if settings.translateProvider == .deepSeek {
            return String(format: L("当前使用：DeepSeek（%@）"), settings.activeTranslateModel)
        }
        let format = CustomAPIFormat(rawValue: settings.translateCustomFormat) ?? .openAIChat
        return String(format: L("当前使用：自定义 · %@（%@）"), format.label, settings.activeTranslateModel)
    }

    private var activeProviderConfigured: Bool {
        !settings.activeTranslateAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func fetchModels() {
        guard !ui.isFetchingModels else { return }
        ui.isFetchingModels = true
        let provider = settings.translateProvider
        let base = provider == .deepSeek ? provider.defaultBaseURL : settings.translateBaseURL
        let key = settings.activeTranslateAPIKey
        Task {
            defer { ui.isFetchingModels = false }
            do {
                let format = provider == .deepSeek ? .openAIChat
                    : (CustomAPIFormat(rawValue: settings.translateCustomFormat) ?? .openAIChat)
                let models = try await TranslationService.fetchModels(baseURL: base, apiKey: key, format: format)
                guard !models.isEmpty else {
                    Toast.showError(title: L("获取模型失败"), detail: L("返回为空"))
                    return
                }
                if provider == .deepSeek {
                    settings.translateModels = models
                    if !models.contains(settings.translateModel) { settings.translateModel = models[0] }
                } else {
                    settings.translateCustomModels = models
                    if !models.contains(settings.translateCustomModel) { settings.translateCustomModel = models[0] }
                }
                ui.manualModelEntry = false
                Toast.showSuccess(title: L("已获取模型"), detail: "\(models.count)")
            } catch {
                Toast.showError(title: L("获取模型失败"), detail: error.localizedDescription)
            }
        }
    }

    // MARK: - 字幕配音（TTS）

    var ttsSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            group("配音引擎") {
                settingRow("默认引擎") {
                    Picker("默认引擎", selection: $settings.ttsProvider) {
                        ForEach(TTSProvider.allCases) { provider in Text(provider.label).tag(provider) }
                    }.pickerStyle(.segmented).labelsHidden()
                }
                HStack(spacing: 6) {
                    let ready = settings.ttsProvider == .system || settings.isMiMoTTSConfigured
                    LucideImage(ready ? .circleCheck : .circleDashed)
                        .foregroundStyle(SettingsAppearance.color(ready ? SettingsAppearance.success : SettingsAppearance.warning))
                    Text(ttsStatusText)
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if settings.ttsProvider == .mimo {
                    fieldRow("API Key") {
                        SecureField("", text: $settings.ttsMiMoAPIKey)
                            .accessibilityLabel(L("MiMo API Key"))
                    }
                    settingRow("默认音色") {
                        Picker("默认音色", selection: $settings.ttsMiMoVoice) {
                            ForEach(MiMoVoices.presets) { voice in Text(voice.name).tag(voice.id) }
                        }.labelsHidden().frame(width: pickerWidth)
                    }
                    fieldRow("配音风格") {
                        TextField(L("例如：自然温柔、新闻播报"), text: $settings.ttsMiMoStyle)
                            .accessibilityLabel(L("配音风格"))
                    }
                    HStack(spacing: 8) {
                        ttsTestButton.disabled(!settings.isMiMoTTSConfigured)
                        Button("清除认证") { ui.confirmClearMiMoTTS = true }
                            .disabled(settings.ttsMiMoAPIKey.isEmpty)
                            .confirmationDialog(L("确定清除 MiMo API Key 吗？"), isPresented: $ui.confirmClearMiMoTTS, titleVisibility: .visible) {
                                Button(L("清除"), role: .destructive) {
                                    SubtitleTTS.stopPreview()
                                    ui.isTestingTTS = false
                                    settings.ttsMiMoAPIKey = ""
                                }
                                Button(L("取消"), role: .cancel) {}
                            }
                        Link(L("获取 API Key"), destination: URL(string: "https://platform.xiaomimimo.com/console/api-keys")!)
                    }
                    footnote("使用 MiMo-V2.5-TTS 生成配音；字幕与风格指令发送至小米 MiMo，密钥仅保存在本机。")
                } else {
                    ttsTestButton
                    footnote("使用 macOS 系统内置语音离线合成字幕配音，可在视频工作台内选择本机音色。")
                }
            }
        }
        .onChange(of: settings.ttsProvider) { _ in
            SubtitleTTS.stopPreview()
            ui.isTestingTTS = false
        }
    }

    private var ttsTestButton: some View {
        Button { testTTS() } label: {
            if ui.isTestingTTS {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L("测试中…"))
                }
            } else {
                Text(L("试听测试"))
            }
        }
        .disabled(ui.isTestingTTS)
    }

    private var ttsStatusText: String {
        switch settings.ttsProvider {
        case .system:
            return L("当前使用：系统离线语音（AVSpeechSynthesizer）")
        case .mimo:
            guard settings.isMiMoTTSConfigured else { return L("已选择 MiMo 在线语音，请填写 API Key") }
            return String(format: L("当前使用：MiMo-V2.5-TTS（%@）"), MiMoVoices.resolvedID(settings.ttsMiMoVoice))
        }
    }

    private func testTTS() {
        ui.isTestingTTS = true
        SubtitleTTS.preview(text: L("你好，这里是 Sakura-Cap 字幕配音测试。"),
                            provider: settings.ttsProvider,
                            voiceID: settings.ttsProvider == .mimo ? settings.ttsMiMoVoice : settings.ttsSystemVoice,
                            rateMultiplier: 1.0,
                            mimoConfig: settings.mimoTTSConfig) { active, error in
            if !active { ui.isTestingTTS = false }
            if let error { Toast.showError(title: L("试听测试失败"), detail: error.localizedDescription) }
        }
    }

}
