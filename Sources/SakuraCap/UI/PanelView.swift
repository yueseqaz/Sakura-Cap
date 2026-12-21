// [INPUT]: 依赖设置模型、服务扩展、Lucide 与共享选色器。
// [OUTPUT]: 提供设置分区导航与即时配置界面。
// [POS]: UI 的设置主视图，连接录制、服务与权限配置。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import SwiftUI
import AVFoundation

private final class SettingsHelpState: ObservableObject {
    @Published var showsFileName = false
    @Published var showsShortcuts = false
}

final class PanelUIState: ObservableObject {
    @Published var isFetchingModels = false
    @Published var manualModelEntry = false
    @Published var confirmClearKey = false
    @Published var confirmClearMiMoTTS = false
    @Published var isTestingTTS = false
}

/// 设置面板：左侧分区导航，右侧即时生效的设置。
struct PanelView: View {
    @ObservedObject var viewModel: PanelViewModel
    @ObservedObject private var controller: RecordingController
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject private var camera = CameraPiP.shared
    @StateObject private var help = SettingsHelpState()
    @StateObject var ui = PanelUIState()
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private enum Section: String, CaseIterable, Identifiable {
        case record, assist, hotkeys, translate, tts, imageHost, permissions, general, about

        var id: String { rawValue }
        var label: String {
            switch self {
            case .record: return L("录制")
            case .assist: return L("辅助")
            case .hotkeys: return L("快捷键")
            case .translate: return L("翻译与 AI")
            case .tts: return L("配音")
            case .imageHost: return L("图床")
            case .permissions: return L("权限")
            case .general: return L("通用")
            case .about: return L("关于")
            }
        }
        var icon: LucideIcon {
            switch self {
            case .record: return .circleDot
            case .assist: return .mousePointerClick
            case .hotkeys: return .keyboard
            case .translate: return .languages
            case .tts: return .audioLines
            case .imageHost: return .cloud
            case .permissions: return .shieldCheck
            case .general: return .settings
            case .about: return .info
            }
        }
    }

    private let labelWidth: CGFloat = 112

    init(viewModel: PanelViewModel) {
        self.viewModel = viewModel
        self.controller = viewModel.controller
    }

    private var selected: Section {
        Section(rawValue: viewModel.settingsSection) ?? .general
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(SettingsAppearance.color(SettingsAppearance.separator))
                .frame(width: SettingsAppearance.borderWidth)
            VStack(alignment: .leading, spacing: 20) {
                header
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        Color.clear.frame(height: 0).id("panelTop")
                        content
                            .id(selected)
                            .transition(.opacity)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 4)
                    }
                    .onChange(of: viewModel.settingsSection) { _ in
                        withAnimation(Motion.quick(reduceMotion)) {
                            proxy.scrollTo("panelTop", anchor: .top)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                if let banner = controller.banner {
                    Label(banner, lucideIcon: .info)
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(Motion.opacityOrSlideTransition(edge: .bottom, reduceMotion: reduceMotion))
                }
                footer
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Motion.standard(reduceMotion), value: controller.banner != nil)
            .animation(Motion.standard(reduceMotion), value: settings.recordMicrophone)
            .animation(Motion.standard(reduceMotion), value: settings.quality)
            .animation(Motion.standard(reduceMotion), value: settings.clickIndicatorEnabled)
            .animation(Motion.standard(reduceMotion), value: settings.cameraPiPEnabled)
            .animation(Motion.standard(reduceMotion), value: settings.translateProvider)
            .animation(Motion.standard(reduceMotion), value: settings.ttsProvider)
            .animation(Motion.standard(reduceMotion), value: settings.imageHostProvider)
            .animation(Motion.standard(reduceMotion), value: settings.dndDuringRecording)
        }
        .background(GlassSurfaceBackground(role: .window, cornerRadius: 0))
        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
        .font(SettingsAppearance.bodyFont)
        .tint(SettingsAppearance.color(SettingsAppearance.accent))
        .buttonStyle(SettingsButtonStyle())
        .textFieldStyle(SettingsFieldStyle())
        .controlSize(.regular)
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .onAppear { viewModel.appear() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.refreshPermissions()
        }
    }

    // MARK: - 导航与状态

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Sakura-Cap")
                .font(SettingsAppearance.bodyFont.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.top, 22)
                .padding(.bottom, 24)
            VStack(spacing: 4) {
                ForEach(Section.allCases) { section in
                    Button {
                        withAnimation(Motion.standard(reduceMotion)) {
                            viewModel.settingsSection = section.rawValue
                        }
                    } label: {
                        HStack(spacing: 10) {
                            LucideImage(section.icon).frame(width: 18)
                                .accessibilityHidden(true)
                            Text(section.label)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SettingsNavigationStyle(selected: selected == section))
                    .accessibilityAddTraits(selected == section ? .isSelected : [])
                }
            }
            Spacer(minLength: 16)
            if controller.state != .idle {
                Label(controller.state == .recording ? L("正在录制") : statusText,
                      lucideIcon: controller.state == .recording ? .circleDot : .circleDashed)
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(controller.state == .recording ? SettingsAppearance.error : SettingsAppearance.secondary))
                    .hudPulse(active: controller.state == .recording)
                    .padding(10)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
        .frame(width: 168)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(SettingsAppearance.color(SettingsAppearance.sidebar)
            .opacity(glassBackgroundActive ? 0.62 : 1))
    }

    /// 玻璃背板生效时侧栏保留半透明层次；经典模式或降低透明度时保持实色。
    private var glassBackgroundActive: Bool {
        !reduceTransparency && settings.interfaceMaterial.usesGlass
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(selected.label).font(SettingsAppearance.titleFont)
            Spacer()
            if controller.state == .recording {
                Text(StatusItemController.mmss(controller.elapsed))
                    .font(SettingsAppearance.bodyFont.weight(.medium))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.error))
            }
        }
        .frame(minHeight: 24)
    }

    private var statusText: String {
        switch controller.state {
        case .ready: return L("准备就绪")
        case .preparing: return L("准备中…")
        case .countdown: return L("即将开始…")
        case .finalizing: return L("正在保存…")
        default: return ""
        }
    }

    @ViewBuilder
    private var content: some View {
        switch selected {
        case .record: recordSection
        case .assist: assistSection
        case .hotkeys: hotkeysSection
        case .translate: translateSection
        case .tts: ttsSection
        case .imageHost: imageHostSection
        case .permissions: permissionsSection
        case .general: generalSection
        case .about: aboutSection
        }
    }

    // MARK: - 录制

    /// 下拉框统一收窄宽度，避免被 settingRow 的撑满布局拉成整行长条
    let pickerWidth: CGFloat = 190

    /// 成对控件自适应排版：宽度够时并排（省纵向空间），不够时自动竖排——
    /// 任何窗口宽度下都不裁切内容
    @ViewBuilder
    private func settingPair<A: View, B: View>(_ first: A, _ second: B) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 24) {
                first.frame(maxWidth: .infinity, alignment: .leading)
                second.frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 12) {
                first
                second
            }
        }
    }

    private var recordSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            group("音频") {
                settingPair(
                    Toggle("系统声音", isOn: $settings.recordSystemAudio)
                        .help(L("系统声音与麦克风分开录制，可在播放器中切换。")),
                    Toggle("麦克风", isOn: $settings.recordMicrophone)
                        .onChange(of: settings.recordMicrophone) { enabled in
                            if enabled { viewModel.ensureMicrophonePermission() }
                        })
                if settings.recordMicrophone {
                    settingRow("麦克风设备") {
                        Picker("麦克风设备", selection: $settings.microphoneDeviceID) {
                            Text(L("系统默认")).tag("")
                            ForEach(CaptureDevices.microphones(), id: \.uniqueID) { device in
                                Text(device.localizedName).tag(device.uniqueID)
                            }
                        }.labelsHidden().frame(width: pickerWidth)
                    }
                }
            }
            group("视频") {
                settingPair(
                    settingRow("画质") {
                        Picker("画质", selection: $settings.quality) {
                            ForEach(VideoQuality.allCases) { q in Text(q.label).tag(q) }
                        }.labelsHidden().frame(width: pickerWidth)
                    },
                    settingRow("帧率") {
                        Picker("帧率", selection: $settings.fps) {
                            ForEach(FPSOption.allCases) { f in Text(f.label).tag(f) }
                        }.labelsHidden().frame(width: pickerWidth)
                    })
                settingPair(
                    settingRow("输出分辨率") {
                        Picker("输出分辨率", selection: $settings.outputResolution) {
                            ForEach(OutputResolution.allCases) { r in Text(r.label).tag(r) }
                        }.labelsHidden().frame(width: pickerWidth)
                    },
                    settingRow("色彩空间") {
                        Picker("色彩空间", selection: $settings.colorSpace) {
                            ForEach(ColorSpaceOption.allCases) { cs in Text(cs.label).tag(cs) }
                        }.labelsHidden().frame(width: pickerWidth)
                    })
                settingRow("视频编码") {
                    Picker("视频编码", selection: $settings.codec) {
                        ForEach(VideoCodec.allCases) { c in Text(c.label).tag(c) }
                    }.pickerStyle(.segmented).labelsHidden()
                        .help(L("HEVC 文件更小，H.264 兼容性更广。"))
                }
                if settings.quality == .custom {
                    sliderRow("码率", value: $settings.customBitrateMbps, range: 2...80, step: 2,
                              text: "\(Int(settings.customBitrateMbps)) Mbps", width: 72)
                }
            }
            group("录制选项") {
                settingPair(
                    Toggle("开始前倒计时 3 秒", isOn: $settings.countdownEnabled),
                    Toggle("显示鼠标指针", isOn: $settings.showCursor))
                settingPair(
                    Toggle("显示录制帧率", isOn: $settings.showFPSOverlay),
                    Toggle("录制提示音", isOn: $settings.soundEnabled))
                Toggle("所有显示器并行录制（每屏各存一份）", isOn: $settings.allDisplaysParallel)
                    .help(L("开启后「全屏录制」不再点选屏幕，直接同时录制所有显示器，每块屏各存一个文件；系统声音与麦克风只写进主屏文件。想只录某一块屏时，请先关闭本开关再点选。"))
            }
        }
    }

    // MARK: - 辅助

    private var assistSection: some View {
        let _ = viewModel.permissionRefreshToken
        return VStack(alignment: .leading, spacing: 24) {
            group("划词翻译") {
                Toggle("选中文字后显示悬浮译标", isOn: $settings.selectionTranslateEnabled)
                footnote("选中文字后在光标旁浮出译标，点击即可用当前翻译服务翻译并在窗口内回填；快捷键可在「快捷键」页绑定。")
                if settings.selectionTranslateEnabled && !PermissionCenter.axAccessibilityGranted() {
                    HStack(alignment: .center, spacing: 8) {
                        Label(L("划词翻译需要「辅助功能」权限"), lucideIcon: .shieldCheck, iconSize: 13)
                            .font(SettingsAppearance.detailFont)
                            .foregroundStyle(SettingsAppearance.color(SettingsAppearance.warning))
                        Spacer(minLength: 0)
                        Button(L("授权…")) { PermissionCenter.authorizeAccessibility() }
                    }
                }
            }
            group("文字识别") {
                settingRow("结果展示") {
                    Picker("结果展示", selection: $settings.ocrPresentation) {
                        ForEach(OCRPresentationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: pickerWidth)
                }
                settingRow("文字排版") {
                    Picker("文字排版", selection: $settings.ocrLayout) {
                        ForEach(OCR.LayoutMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: pickerWidth)
                }
                footnote("自动：小图静默复制，多行、大图或表格打开双栏窗口；按住 Option 触发可临时切换；静默等待时可点「改看双栏」。结果窗口左侧可直接选中图片文字，右侧可编辑、复制、翻译并按表格复制 Markdown/TSV。")
            }
            group("鼠标点击标记") {
                Toggle("显示点击标记", isOn: $settings.clickIndicatorEnabled)
                if settings.clickIndicatorEnabled {
                    settingRow("颜色") {
                        ColorPickerControl(color: Binding(
                            get: { NSColor(settings.indicatorColor) },
                            set: { settings.indicatorColor = Color(nsColor: $0) }
                        )).frame(width: 34, height: 26)
                    }
                    sliderRow("大小", value: $settings.indicatorSize, range: 36...100, step: 4,
                              text: "\(Int(settings.indicatorSize))", width: 30)
                    sliderRow("时长", value: $settings.indicatorDuration, range: 0.3...1.5, step: 0.1,
                              text: String(format: "%.1fs", settings.indicatorDuration), width: 36)
                    Toggle("包含右键点击", isOn: $settings.indicatorIncludeRightClick)
                }
            }
            group("键盘按键显示") {
                Toggle("显示按键", isOn: $settings.keyDisplayEnabled)
                    .help(L("在画面左下角显示按键，约 1 秒后淡出。"))
            }
            group("摄像头画中画") {
                Toggle("显示摄像头", isOn: $settings.cameraPiPEnabled)
                    .onChange(of: settings.cameraPiPEnabled) { enabled in
                        CameraPiP.shared.setEnabled(enabled)
                    }
                if settings.cameraPiPEnabled {
                    settingRow("摄像头") {
                        Picker("摄像头", selection: $settings.cameraPiPDeviceID) {
                            Text(L("系统默认")).tag("")
                            ForEach(camera.devices, id: \.uniqueID) { device in
                                Text(device.localizedName).tag(device.uniqueID)
                            }
                        }.labelsHidden().frame(width: pickerWidth)
                            .onChange(of: settings.cameraPiPDeviceID) { _ in CameraPiP.shared.refreshConfiguration() }
                    }
                    sliderRow("大小", value: $settings.cameraPiPSize, range: 10...40, step: 2,
                              text: "\(Int(settings.cameraPiPSize))%", width: 40)
                    settingRow("位置") {
                        Picker("位置", selection: $settings.cameraPiPCorner) {
                            ForEach(PiPCorner.allCases) { corner in Text(corner.label).tag(corner) }
                        }.pickerStyle(.segmented).labelsHidden()
                            .onChange(of: settings.cameraPiPCorner) { _ in CameraPiP.shared.refreshConfiguration() }
                    }
                    Toggle("镜像画面", isOn: $settings.cameraPiPMirror)
                        .onChange(of: settings.cameraPiPMirror) { _ in CameraPiP.shared.refreshConfiguration() }
                }
            }
        }
    }

    // MARK: - 快捷键

    private var hotkeysSection: some View {
        group("全局快捷键") {
            ForEach(hotkeyActions) { action in
                HStack(spacing: 12) {
                    Text(action.label)
                        .frame(width: 148, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    HotKeyRecorderView(action: action)
                        .frame(minWidth: 120, maxWidth: .infinity)
                        .frame(height: SettingsAppearance.rowHeight)
                        .accessibilityLabel(action.label)
                }
            }
            footnote("点击输入组合键，按 Delete 清除。")
            if settings.screenshotAnnotationMode == .inline {
                footnote("原地标注模式下截图会先框选；双击或 ⌘A 可选中整屏。")
            }
        }
    }

    /// 快捷键列表覆盖全部动作，包括单独的「全屏截图」入口。
    private var hotkeyActions: [HotKeyAction] {
        HotKeyAction.allCases
    }

    // MARK: - 图床

    private var imageHostSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            group("服务") {
                settingRow("图床类型") {
                    Picker("图床类型", selection: $settings.imageHostProvider) {
                        ForEach(ImageHostProvider.allCases) { p in Text(p.label).tag(p) }
                    }.labelsHidden().frame(width: pickerWidth)
                }
                switch settings.imageHostProvider {
                case .s3:
                    fieldRow("Endpoint") {
                        TextField("https://xxx.r2.cloudflarestorage.com", text: $settings.imageHostS3Endpoint)
                    }
                    settingPair(
                        fieldRow("Region") {
                            TextField("auto", text: $settings.imageHostS3Region)
                        },
                        fieldRow("存储桶") {
                            TextField("my-bucket", text: $settings.imageHostS3Bucket)
                        })
                    fieldRow("Access Key ID") {
                        TextField("", text: $settings.imageHostS3AccessKeyID)
                    }
                    fieldRow("Secret Access Key") {
                        SecureField("", text: $settings.imageHostS3SecretKey)
                    }
                    fieldRow("公开 URL 前缀") {
                        TextField("https://cdn.example.com", text: $settings.imageHostS3PublicPrefix)
                    }
                    footnote("适用于 Cloudflare R2 / MinIO / 各云厂商的 S3 兼容接口（路径风格）。Region 填 auto 或实际区域。公开 URL 前缀是拼接访问链接用的地址（如绑定的 CDN 或桶的公开域名），不是上传接口。")
                case .minio:
                    fieldRow("Endpoint") {
                        TextField("http://192.168.1.10:9000", text: $settings.imageHostMinioEndpoint)
                    }
                    settingPair(
                        fieldRow("Region") {
                            TextField("us-east-1", text: $settings.imageHostMinioRegion)
                        },
                        fieldRow("存储桶") {
                            TextField("my-bucket", text: $settings.imageHostMinioBucket)
                        })
                    fieldRow("Access Key ID") {
                        TextField("", text: $settings.imageHostMinioAccessKeyID)
                    }
                    fieldRow("Secret Access Key") {
                        SecureField("", text: $settings.imageHostMinioSecretKey)
                    }
                    fieldRow("公开 URL 前缀") {
                        TextField("http://192.168.1.10:9000/my-bucket", text: $settings.imageHostMinioPublicPrefix)
                    }
                    footnote("适用于自建 MinIO（S3 路径风格）。Endpoint 支持 http:// 和内网地址，Region 默认 us-east-1；公开 URL 前缀填桶的公开访问地址或绑定的 CDN 域名，不是上传接口。")
                case .oss:
                    fieldRow("Endpoint") {
                        TextField("https://oss-cn-hangzhou.aliyuncs.com", text: $settings.imageHostOSSEndpoint)
                    }
                    settingPair(
                        fieldRow("存储桶") {
                            TextField("my-bucket", text: $settings.imageHostOSSBucket)
                        },
                        fieldRow("安全令牌（STS，可选）") {
                            SecureField("", text: $settings.imageHostOSSSecurityToken)
                        })
                    fieldRow("Access Key ID") {
                        TextField("", text: $settings.imageHostOSSAccessKeyID)
                    }
                    fieldRow("Secret Access Key") {
                        SecureField("", text: $settings.imageHostOSSSecretKey)
                    }
                    fieldRow("公开 URL 前缀") {
                        TextField("https://cdn.example.com", text: $settings.imageHostOSSPublicPrefix)
                    }
                    footnote("适用于阿里云 OSS，使用原生 OSS 签名上传（PUT）。Endpoint 填 OSS 地域地址，使用 STS 临时凭证时再填安全令牌；公开 URL 前缀填桶的公开域名或绑定的 CDN 地址。")
                case .github:
                    fieldRow("仓库") {
                        TextField("owner/repo", text: $settings.imageHostGitHubRepo)
                    }
                    settingPair(
                        fieldRow("分支") {
                            TextField("main", text: $settings.imageHostGitHubBranch)
                        },
                        fieldRow("Token") {
                            SecureField("ghp_…", text: $settings.imageHostGitHubToken)
                        })
                    footnote("图片以 PNG 提交到仓库，链接使用 raw.githubusercontent.com 直连地址；Token 需要仓库写权限，仓库需公开可访问。")
                case .custom:
                    fieldRow("上传接口") {
                        TextField("https://api.example.com/upload", text: $settings.imageHostCustomURL)
                    }
                    fieldRow("请求头") {
                        TextField("Authorization: Bearer xxx", text: $settings.imageHostCustomHeaders)
                    }
                    settingPair(
                        fieldRow("文件字段名") {
                            TextField("file", text: $settings.imageHostCustomFileField)
                        },
                        fieldRow("URL JSON 路径") {
                            TextField("data.url", text: $settings.imageHostCustomURLPath)
                        })
                    fieldRow("URL 正则（可选）") {
                        TextField("https://\\S+", text: $settings.imageHostCustomURLRegex)
                    }
                    footnote("POST multipart 上传；请求头多个用分号分隔，格式 Key: Value。链接先按 JSON 路径取（如 data.url），取不到再按正则匹配响应文本。")
                }
            }
            group("上传") {
                fieldRow("存储路径") {
                    TextField("sakura-cap/{date}/{time}-{rand}", text: $settings.imageHostPathPattern)
                }
                footnote("占位符：{date} 日期、{time} 时间、{rand} 5 位随机数；扩展名 .png 自动追加。")
                settingRow("剪贴板格式") {
                    Picker("剪贴板格式", selection: $settings.imageHostLinkFormat) {
                        ForEach(ImageLinkFormat.allCases) { f in Text(f.label).tag(f) }
                    }.labelsHidden().frame(width: pickerWidth)
                }
                footnote("在标注编辑器右侧点「上传图床」，成功后按此格式复制到剪贴板。")
            }
        }
    }

    // MARK: - 权限

    private var permissionsSection: some View {
        Group {
            let _ = viewModel.permissionRefreshToken
            VStack(spacing: 0) {
                permissionRow(name: L("屏幕录制"), granted: PermissionCenter.screenCaptureGranted(),
                              detail: L("录制与截图"), action: { PermissionCenter.openScreenCaptureSettings() })
                rule
                permissionRow(name: L("麦克风"), state: PermissionCenter.microphoneAccess,
                              detail: L("录制麦克风声音"), action: requestMicrophonePermission)
                rule
                permissionRow(name: L("输入监控"), granted: PermissionCenter.inputMonitoringGranted(),
                              detail: L("点击标记与按键显示"), action: { PermissionCenter.openInputMonitoringSettings() })
                rule
                permissionRow(name: L("辅助功能"), granted: PermissionCenter.accessibilityGranted(),
                              detail: L("长截图自动滚动、划词翻译"), requestsAccess: true,
                              action: { PermissionCenter.authorizeAccessibility() })
                rule
                permissionRow(name: L("摄像头"), state: PermissionCenter.cameraAccess,
                              detail: camera.devices.isEmpty ? L("未检测到摄像头") : L("摄像头画中画"),
                              action: requestCameraPermission)
            }
        }
    }

    private func requestMicrophonePermission() {
        if PermissionCenter.microphoneAccess == .notDetermined {
            PermissionCenter.requestMicrophone { _ in
                Task { @MainActor in
                    viewModel.refreshPermissions()
                }
            }
        } else {
            PermissionCenter.openMicrophoneSettings()
        }
    }

    private func requestCameraPermission() {
        camera.requestPermission {
            viewModel.refreshPermissions()
            if PermissionCenter.cameraAccess != .authorized {
                PermissionCenter.openCameraSettings()
            }
        }
    }

    private func permissionRow(name: String, state: PermissionCenter.AccessState? = nil,
                               granted: Bool? = nil, detail: String, requestsAccess: Bool = false,
                               action: @escaping () -> Void) -> some View {
        let isGranted = state?.isAuthorized ?? (granted ?? false)
        let isPending = state == .notDetermined
        let statusText = isGranted ? L("已授权") : (isPending ? L("未请求") : L("未授权"))
        let statusColor = isGranted ? SettingsAppearance.success : (isPending ? SettingsAppearance.warning : SettingsAppearance.error)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name).fontWeight(.medium)
                Spacer(minLength: 8)
                Label(statusText, lucideIcon: isGranted ? .circleCheck : .circleAlert)
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(statusColor))
                    .symbolReplaceTransition(reduceMotion: reduceMotion)
                    .animation(Motion.quick(reduceMotion), value: isGranted)
            }
            HStack(alignment: .center, spacing: 12) {
                Text(detail)
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(isPending || (requestsAccess && !isGranted) ? L("授权…") : L("打开系统设置"), action: action)
            }
        }
        .padding(.vertical, 14)
    }

    // MARK: - 通用

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            group("输出目录") {
                Text(settings.outputDirectory?.path ?? L("未选择文件夹"))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Button(settings.outputDirectory == nil ? L("选择文件夹…") : L("更改…")) {
                        viewModel.chooseOutputDirectory()
                    }
                    Button("打开文件夹") {
                        if let directory = settings.outputDirectory { NSWorkspace.shared.open(directory) }
                    }.disabled(settings.outputDirectory == nil)
                }
                Text(L("录屏、截图、录音和导出的文件均保存到此文件夹。"))
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            group("语言") {
                settingRow("界面语言") {
                    Picker("界面语言", selection: $settings.appLanguage) {
                        ForEach(AppLanguage.allCases) { language in
                            Text(language.label).tag(language)
                        }
                    }
                    .labelsHidden()
                    .frame(width: pickerWidth)
                }
                Text("更改后请重启 Sakura-Cap，界面语言才会完全生效。")
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            group("界面材质") {
                settingRow("界面材质") {
                    Picker("界面材质", selection: $settings.interfaceMaterial) {
                        ForEach(InterfaceMaterial.allCases) { material in
                            Text(material.label).tag(material)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                footnote("玻璃材质用于悬浮条、设置与翻译窗口；系统开启「降低透明度」时自动回退为经典实色。")
            }
            group("文件命名") {
                settingRow("文件名格式") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            TextField("{date}-{time}-{rand}", text: $settings.fileNamePattern)
                                .accessibilityLabel(L("文件名格式"))
                            helpButton("文件名占位符", isPresented: $help.showsFileName) {
                                Text(L("占位符：{date} 日期、{time} 时间、{datetime} 日期时间、{rand} 5 位随机数。"))
                            }
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(FileName.make(ext: "png"))
                                .font(SettingsAppearance.detailFont)
                                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                                .lineLimit(1).truncationMode(.middle)
                                .help(L("文件名示例"))
                            Spacer(minLength: 0)
                            Button("恢复默认") { settings.fileNamePattern = FileName.defaultPattern }
                        }
                    }
                }
            }
            group("启动与行为") {
                Toggle("登录时启动", isOn: $settings.launchAtLogin)
                Toggle("录制结束后打开工作台", isOn: $settings.autoTrimAfterRecording)
            }
            group("截图标注") {
                settingRow("截图标注方式") {
                    Picker("截图标注方式", selection: $settings.screenshotAnnotationMode) {
                        ForEach(ScreenshotAnnotationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }.labelsHidden().frame(width: pickerWidth)
                }
                Text("独立窗口保留现有流程；原地标注会先冻结屏幕，框选范围后再在冻结画面上标注、复制或保存；双击或 ⌘A 可选中整屏。")
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            }
            if #available(macOS 14.0, *) {
                group("外部截图工具") {
                    Toggle("启用外部 MCP 工具", isOn: $settings.screenshotMCPEnabled)
                    if settings.screenshotMCPEnabled {
                        Toggle("允许返回截图预览", isOn: $settings.screenshotMCPPreviews)
                        MCPInstallGuide()
                    }
                    Text(L("启用后，同一用户的本机工具可以截图、录屏和剪辑。录屏默认关闭系统声音和麦克风，工具可以在请求中开启。允许预览时，外部工具可能将截图缩略图发送给模型。"))
                        .font(SettingsAppearance.detailFont)
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            group("录制勿扰") {
                Toggle("录制时开启勿扰模式", isOn: $settings.dndDuringRecording)
                if settings.dndDuringRecording {
                    fieldRow("开启快捷指令") {
                        TextField("", text: $settings.dndOnShortcut).accessibilityLabel(L("开启快捷指令"))
                    }
                    fieldRow("关闭快捷指令") {
                        TextField("", text: $settings.dndOffShortcut).accessibilityLabel(L("关闭快捷指令"))
                    }
                    HStack(spacing: 8) {
                        Button("打开快捷指令…") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Shortcuts.app"))
                        }
                        helpButton("快捷指令设置教程", isPresented: $help.showsShortcuts) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L("1. 在「快捷指令」中新建快捷指令，添加「设置专注模式」动作。"))
                                Text(L("2. 选择「勿扰模式」并设为「打开」，名称与「开启快捷指令」一致。"))
                                Text(L("3. 再创建一个设为「关闭」的快捷指令，名称与「关闭快捷指令」一致。"))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 关于

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Sakura-Cap").font(SettingsAppearance.titleFont)
                    Text("\(L("版本")) \(AppInfo.version)")
                        .font(SettingsAppearance.detailFont)
                        .monospacedDigit()
                        .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                }
            }
            HStack(spacing: 8) {
                Button("检查更新") { UpdateChecker.check(manual: true) }
                Button("欢迎使用…") { OnboardingWindowController.shared.show() }
            }
            group("项目链接") {
                linkRow(L("GitHub 仓库"), AppInfo.repository)
                linkRow(L("发布版本"), AppInfo.repository.appendingPathComponent("releases"))
                linkRow(L("开发文档"), AppInfo.repository.appendingPathComponent("blob/main/docs/DEVELOPMENT.md"))
            }
            Text("© 2026 Sakura · Sakura最可爱了")
                .font(SettingsAppearance.detailFont)
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
        }
    }

    private func linkRow(_ title: String, _ url: URL) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button { NSWorkspace.shared.open(url) } label: {
                LucideImage(.arrowUpRight)
            }
            .accessibilityLabel(String(format: L("打开%@"), title))
            .help(url.absoluteString)
        }
    }

    // MARK: - 通用组件

    private var footer: some View { EmptyView() }

    private var rule: some View {
        Rectangle()
            .fill(SettingsAppearance.color(SettingsAppearance.separator))
            .frame(height: SettingsAppearance.borderWidth)
            .accessibilityHidden(true)
    }

    func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(SettingsAppearance.bodyFont.weight(.semibold))
            rule
            VStack(alignment: .leading, spacing: 12, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func settingRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .frame(width: labelWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: SettingsAppearance.rowHeight)
    }

    func fieldRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        settingRow(title, content: content)
    }

    private func sliderRow(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, step: Double, text: String, width: CGFloat) -> some View {
        settingRow(title) {
            HStack(spacing: 8) {
                Slider(value: value, in: range, step: step).accessibilityLabel(Text(title))
                Text(text)
                    .monospacedDigit()
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .frame(width: width, alignment: .trailing)
            }
        }
    }

    func footnote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(SettingsAppearance.detailFont)
            .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func helpButton<Content: View>(_ title: String, isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        Button { isPresented.wrappedValue.toggle() } label: {
            LucideImage(.circleHelp)
        }
        .accessibilityLabel(L(title))
        .help(L(title))
        .popover(isPresented: isPresented) {
            content()
                .font(SettingsAppearance.detailFont)
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.text))
                .padding(16)
                .frame(width: 320, alignment: .leading)
                .background(SettingsAppearance.color(SettingsAppearance.canvas))
        }
    }
}
