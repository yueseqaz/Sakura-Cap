// [INPUT]: 依赖 OCR 核心、条码解析、翻译入口、玻璃背板与 VisionKit Live Text。
// [OUTPUT]: 提供 OCR 展示策略、等待提示、可复用置顶双栏结果窗口、二维码气泡与图片文字选择视图。
// [POS]: OCR 的统一结果呈现层，所有文字与二维码识别入口都汇入这里。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI
import VisionKit

extension OCR.LayoutMode {
    var label: String {
        switch self {
        case .mergeParagraphs: return L("合并段落")
        case .preserveLines: return L("保留换行")
        case .exactCode: return L("精确/代码")
        }
    }
}

enum OCRPresentationDecision {
    case silentCopy
    case dualPane
}

/// 展示策略对齐 MSnip：自动模式对小图静默复制（完成后提示条仍可「双栏查看」），
/// 表格、超过 15 行、非空白字符超过 300、逻辑高度超过 400pt 或占屏面积超过 1/3 时打开双栏窗口；
/// Option 临时切换相反结果；静默等待期间可点「改看双栏」。
enum OCRDefaultPresentation {
    static func decide(mode: OCRPresentationMode, lineCount: Int, hasTable: Bool,
                       imageSize: CGSize, charCount: Int = 0,
                       logicalSize: CGSize? = nil, screenSize: CGSize? = nil,
                       alternate: Bool) -> OCRPresentationDecision {
        func automatic() -> OCRPresentationDecision {
            if hasTable || lineCount > 15 || charCount > 300 { return .dualPane }
            if let logicalSize {
                if logicalSize.height > 400 { return .dualPane }
                if let screenSize, screenSize.width > 0, screenSize.height > 0,
                   logicalSize.width * logicalSize.height > screenSize.width * screenSize.height / 3 {
                    return .dualPane
                }
                return .silentCopy
            }
            let maxSide = max(imageSize.width, imageSize.height)
            let area = imageSize.width * imageSize.height
            if maxSide > 1600 || area > 2_000_000 { return .dualPane }
            return .silentCopy
        }
        func invert(_ decision: OCRPresentationDecision) -> OCRPresentationDecision {
            decision == .silentCopy ? .dualPane : .silentCopy
        }
        switch mode {
        case .auto:
            let normal = automatic()
            return alternate ? invert(normal) : normal
        case .silentCopy:
            return alternate ? .dualPane : .silentCopy
        case .dualPane:
            return alternate ? .silentCopy : .dualPane
        }
    }
}

enum OCRResultMode {
    case text
    case barcodes
}

@MainActor
final class OCRResultModel: ObservableObject {
    let mode: OCRResultMode
    let image: CGImage
    let lines: [OCR.Line]
    let table: OCR.Table?
    let imageSize: CGSize
    @Published var layoutMode: OCR.LayoutMode
    @Published var text: String
    @Published var barcodes: [Barcode.Code]

    init(mode: OCRResultMode, image: CGImage, lines: [OCR.Line] = [],
         layoutMode: OCR.LayoutMode = AppSettings.shared.ocrLayout,
         barcodes: [Barcode.Code]? = nil) {
        self.mode = mode
        self.image = image
        self.lines = lines
        self.table = OCRTextFormatter.table(lines: lines)
        self.imageSize = CGSize(width: image.width, height: image.height)
        self.layoutMode = layoutMode
        self.text = mode == .text ? OCRTextFormatter.format(lines: lines, mode: layoutMode) : ""
        self.barcodes = barcodes ?? []
        if mode == .text, barcodes == nil {
            Task { @MainActor [weak self] in
                let found = await Barcode.detectDetailed(image)
                guard let self, !Task.isCancelled else { return }
                self.barcodes = found
            }
        }
    }

    func updateLayout(_ mode: OCR.LayoutMode) {
        guard mode != layoutMode else { return }
        layoutMode = mode
        text = OCRTextFormatter.format(lines: lines, mode: mode)
    }
}

@MainActor
final class OCRResultPresenter {
    static let shared = OCRResultPresenter()

    private var window: NSWindow?
    private var frameObservers: [NSObjectProtocol] = []
    private var keyMonitor: Any?
    private let frameDefaultsKey = "ocrResultWindowFrame"
    private var activeGeneration: UInt64 = 134
    private var waitingTimer: Timer?
    private var waitingActive = false
    private var forceDualPane = false

    /// 统一文字识别入口：显示带秒数与「改看双栏」的等待提示，再按策略静默复制或打开双栏窗口。
    func recognizeAndPresent(image: CGImage,
                             level: NSWindow.Level? = nil,
                             alternate: Bool? = nil,
                             logicalSize: CGSize? = nil,
                             screenSize: CGSize? = nil,
                             isValid: @escaping () -> Bool = { true },
                             notifyCopy: Bool = false,
                             beforePresent: (() -> Void)? = nil,
                             onEmpty: (() -> Void)? = nil,
                             onFailure: ((Error) -> Void)? = nil,
                             onComplete: (() -> Void)? = nil) {
        activeGeneration &+= 1
        let generation = activeGeneration
        let optionAlternate = alternate ?? NSEvent.modifierFlags.contains(.option)
        forceDualPane = false
        waitingActive = true
        waitingTimer?.invalidate()
        let started = Date()

        Toast.show(title: L("正在识别文字…"),
                   detail: String(format: L("已等待 %d 秒"), 0),
                   actionTitle: L("改看双栏"),
                   style: .loading,
                   level: level) { [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            self.forceDualPane = true
            // Toast 点击后会自行收起；等它消失后再恢复等待提示，避免结果提示被覆盖。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeGeneration == generation, self.waitingActive else { return }
                let elapsed = Int(Date().timeIntervalSince(started))
                Toast.showLoading(title: L("正在识别文字…"),
                                  detail: String(format: L("已等待 %d 秒"), elapsed),
                                  level: level)
            }
        }

        waitingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeGeneration == generation, self.waitingActive else { return }
                let elapsed = Int(Date().timeIntervalSince(started))
                Toast.updateLoadingDetail(String(format: L("已等待 %d 秒"), elapsed))
            }
        }

        Task { @MainActor [weak self] in
            let outcome = await OCR.recognizeLines(image)
            guard let self, self.activeGeneration == generation else { return }
            defer { onComplete?() }
            guard isValid() else {
                self.waitingActive = false
                self.waitingTimer?.invalidate()
                self.waitingTimer = nil
                Toast.dismiss()
                return
            }
            self.waitingActive = false
            self.waitingTimer?.invalidate()
            self.waitingTimer = nil

            switch outcome {
            case .failed(let error):
                Toast.dismiss()
                if let onFailure {
                    onFailure(error)
                } else {
                    Toast.showError(title: L("识别失败"), detail: error.localizedDescription, level: level)
                }
            case .lines(let lines):
                guard !lines.isEmpty else {
                    Toast.dismiss()
                    if let onEmpty {
                        onEmpty()
                    } else {
                        Toast.show(title: L("未识别到文字"), detail: nil, level: level)
                    }
                    return
                }
                let table = OCRTextFormatter.table(lines: lines)
                let size = CGSize(width: image.width, height: image.height)
                let layout = AppSettings.shared.ocrLayout
                let formatted = OCRTextFormatter.format(lines: lines, mode: layout)
                let charCount = formatted.reduce(into: 0) { count, character in
                    if !character.isWhitespace { count += 1 }
                }
                let decision = OCRDefaultPresentation.decide(mode: AppSettings.shared.ocrPresentation,
                                                              lineCount: lines.count,
                                                              hasTable: table != nil,
                                                              imageSize: size,
                                                              charCount: charCount,
                                                              logicalSize: logicalSize,
                                                              screenSize: screenSize,
                                                              alternate: optionAlternate)
                if decision == .silentCopy {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formatted, forType: .string)
                    if notifyCopy { CompletionNotifier.shared.postCopiedText(count: formatted.count) }
                    if self.forceDualPane {
                        Toast.dismiss()
                        self.presentText(image: image, lines: lines, layoutMode: layout,
                                         beforePresent: beforePresent)
                    } else {
                        let preview = formatted.count > 15 ? String(formatted.prefix(15)) + "…" : formatted
                        Toast.show(title: L("识别成功，已复制到剪贴板"), detail: preview,
                                   actionTitle: L("双栏查看"), style: .success, level: level) { [weak self] in
                            guard let self, self.activeGeneration == generation else { return }
                            Toast.dismiss()
                            self.presentText(image: image, lines: lines, layoutMode: layout,
                                             beforePresent: beforePresent)
                        }
                    }
                } else {
                    Toast.dismiss()
                    self.presentText(image: image, lines: lines, layoutMode: layout,
                                     beforePresent: beforePresent)
                }
            }
        }
    }

    func presentText(image: CGImage, lines: [OCR.Line], layoutMode: OCR.LayoutMode,
                     beforePresent: (() -> Void)? = nil) {
        let model = OCRResultModel(mode: .text, image: image, lines: lines, layoutMode: layoutMode)
        presentWindow(model: model, title: L("文字识别"), beforePresent: beforePresent)
    }

    func presentBarcodes(image: CGImage, codes: [Barcode.Code],
                         beforePresent: (() -> Void)? = nil) {
        let model = OCRResultModel(mode: .barcodes, image: image, lines: [],
                                   layoutMode: AppSettings.shared.ocrLayout, barcodes: codes)
        presentWindow(model: model, title: L("二维码识别"), beforePresent: beforePresent)
    }

    private func presentWindow(model: OCRResultModel, title: String,
                               beforePresent: (() -> Void)?) {
        beforePresent?()
        let hosting = NSHostingView(rootView: OCRResultView(model: model))
        hosting.wantsLayer = true
        if let window {
            window.title = title
            window.contentView = GlassContainerView(content: hosting, role: .window, cornerRadius: 0)
            show(window)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly
        WindowPresentation.configure(window)
        // 结果窗口与 MSnip 一致：默认置顶、记住上次位置与大小，关闭后再次识别复用同一窗口。
        WindowPresentation.setPinned(true, for: window)
        window.minSize = NSSize(width: 620, height: 380)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = GlassContainerView(content: hosting, role: .window, cornerRadius: 0)
        restoreFrame(for: window)
        self.window = window
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.saveFrame(window)
                }
            }
            frameObservers.append(token)
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
                else { return event }
                window.performClose(nil)
                return nil
            }
        }
        show(window)
    }

    private func show(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        WindowPresentation.clampToVisibleScreen(window)
        WindowPresentation.present(window)
        window.orderFrontRegardless()
    }

    private func restoreFrame(for window: NSWindow) {
        if let saved = UserDefaults.standard.string(forKey: frameDefaultsKey) {
            let frame = NSRectFromString(saved)
            if frame.width >= 320, frame.height >= 240 {
                window.setFrame(frame, display: false)
                WindowPresentation.clampToVisibleScreen(window)
                return
            }
        }
        window.center()
    }

    private func saveFrame(_ window: NSWindow) {
        guard window.styleMask.contains(.titled), !window.isMiniaturized else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: frameDefaultsKey)
    }
}

private final class OCRResultUIState: ObservableObject {
    @Published var copiedText = false
    @Published var copiedCodes = false
}

struct OCRResultView: View {
    @ObservedObject var model: OCRResultModel
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var ui = OCRResultUIState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            header
            HSplitView {
                imagePane
                if model.mode == .text {
                    textPane
                } else {
                    barcodePane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(14)
        .frame(minWidth: 620, minHeight: 380)
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                LucideImage(.scanText).frame(width: 13, height: 13)
                Text(L("本机 Vision"))
            }
            .font(.caption)
            .fontWeight(.medium)
            .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

            Spacer(minLength: 6)

            if model.mode == .text {
                Picker(L("排版"), selection: Binding(
                    get: { model.layoutMode },
                    set: { model.updateLayout($0) })) {
                    ForEach(OCR.LayoutMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 116)
                .help(L("文字排版方式"))

                if model.table != nil {
                    Button { copyTable() } label: {
                        Label(L("复制表格"), lucideIcon: .copy, iconSize: 11)
                    }
                    .help(L("点击复制 Markdown 表格，按住 Option 复制 TSV"))
                }
                Button { copyText() } label: {
                    Label(ui.copiedText ? L("已复制") : L("复制全文"),
                          lucideIcon: ui.copiedText ? .check : .copy, iconSize: 11)
                }
                Button {
                    let text = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    TranslationPresenter.shared.present(original: text, autoTranslate: true)
                } label: {
                    Label(L("翻译"), lucideIcon: .languages, iconSize: 11)
                }
                .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button { copyAllCodes() } label: {
                    Label(ui.copiedCodes ? L("已复制") : L("复制全部二维码内容"),
                          lucideIcon: ui.copiedCodes ? .check : .copy, iconSize: 11)
                }
                .disabled(model.barcodes.isEmpty)
            }
        }
    }

    private var imagePane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.055))
            ZStack {
                OCRImageView(image: model.image, enableLiveText: model.mode == .text)
                    .padding(8)
                if model.mode == .barcodes && !model.barcodes.isEmpty {
                    BarcodeBubbleOverlay(codes: model.barcodes, imageSize: model.imageSize)
                        .padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .overlay(cardBorder)
        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var textPane: some View {
        VStack(spacing: 8) {
            if !model.barcodes.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(Array(model.barcodes.enumerated()), id: \.offset) { _, code in
                            QRCodeBubbleCard(code: code)
                        }
                    }
                }
                .frame(maxHeight: 150)
            }
            HStack(spacing: 6) {
                Label(L("识别文字"), lucideIcon: .alignLeft, iconSize: 12)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                Spacer(minLength: 4)
                Text(String(format: L("共 %d 行"), model.lines.count))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            EditableText(text: $model.text, font: .systemFont(ofSize: 12.5))
                .padding(4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(cardFill(stronger: true))
                .overlay(cardBorder)
        }
        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var barcodePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(L("二维码内容"), lucideIcon: .scanQrCode, iconSize: 12)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                Spacer(minLength: 4)
                Text("\(model.barcodes.count)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            ScrollView {
                VStack(spacing: 8) {
                    if model.barcodes.isEmpty {
                        Text(L("未识别到二维码或条形码"))
                            .font(SettingsAppearance.detailFont)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(model.barcodes.enumerated()), id: \.offset) { index, code in
                            QRCodeBubbleCard(code: code, index: index)
                        }
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
    }

    private func cardFill(stronger: Bool) -> some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.primary.opacity(stronger ? 0.075 : 0.055))
    }

    private func copyText() {
        let text = model.text
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.showSuccess(title: L("已复制"))
        withAnimation(Motion.quick(reduceMotion)) { ui.copiedText = true }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(Motion.quick(reduceMotion)) { ui.copiedText = false }
        }
    }

    private func copyTable() {
        guard let table = model.table else { return }
        let tsv = NSEvent.modifierFlags.contains(.option)
        let text = tsv ? table.tsv : table.markdown
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.showSuccess(title: tsv ? L("已复制 TSV 表格") : L("已复制 Markdown 表格"))
    }

    private func copyAllCodes() {
        let text = model.barcodes.map(\.payload).joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.showSuccess(title: L("已复制二维码内容"))
        withAnimation(Motion.quick(reduceMotion)) { ui.copiedCodes = true }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(Motion.quick(reduceMotion)) { ui.copiedCodes = false }
        }
    }
}

struct QRCodeBubbleCard: View {
    let code: Barcode.Code
    var index: Int? = nil

    var body: some View {
        let wifi = Barcode.parseWiFi(code.payload)
        let url = Barcode.webURL(from: code.payload)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let index {
                    Text("\(index + 1)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.accentColor.opacity(0.9)))
                        .foregroundStyle(.white)
                }
                Label(wifi != nil ? L("Wi-Fi 网络") : (url != nil ? L("链接") : L("二维码内容")),
                      lucideIcon: .scanQrCode, iconSize: 12)
                    .font(.caption)
                    .fontWeight(.semibold)
                Spacer(minLength: 4)
                if wifi == nil {
                    Button(L("复制")) { copy(code.payload) }
                    if let url {
                        Button(L("打开")) { NSWorkspace.shared.open(url) }
                    }
                }
            }
            if let wifi {
                VStack(alignment: .leading, spacing: 4) {
                    if !wifi.ssid.isEmpty {
                        HStack(spacing: 6) {
                            Text(verbatim: "SSID")
                                .foregroundStyle(.secondary)
                                .frame(width: 42, alignment: .leading)
                            Text(wifi.ssid).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Button(L("复制")) { copy(wifi.ssid) }
                        }
                    }
                    if !wifi.password.isEmpty {
                        HStack(spacing: 6) {
                            Text(L("密码"))
                                .foregroundStyle(.secondary)
                                .frame(width: 42, alignment: .leading)
                            Text(wifi.password)
                                .textSelection(.enabled)
                                .font(.system(.caption, design: .monospaced))
                            Spacer(minLength: 4)
                            Button(L("复制密码")) { copy(wifi.password) }
                        }
                    } else {
                        Text(L("无密码"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        if !wifi.security.isEmpty {
                            Text(wifi.security)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                        if wifi.hidden {
                            Text(L("隐藏网络"))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                    }
                }
                .font(SettingsAppearance.detailFont)
            } else {
                Text(code.payload)
                    .font(SettingsAppearance.detailFont)
                    .textSelection(.enabled)
                    .lineLimit(3)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.055)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.showSuccess(title: L("已复制"))
    }
}

/// 同屏多码时贴在原图二维码位置上的气泡标记；点击可复制对应内容。
struct BarcodeBubbleOverlay: View {
    let codes: [Barcode.Code]
    let imageSize: CGSize

    var body: some View {
        GeometryReader { proxy in
            let fitted = fitRect(in: proxy.size)
            ForEach(Array(codes.enumerated()), id: \.offset) { index, code in
                let rect = CGRect(x: fitted.minX + code.bounds.minX * fitted.width,
                                  y: fitted.minY + code.bounds.minY * fitted.height,
                                  width: code.bounds.width * fitted.width,
                                  height: code.bounds.height * fitted.height)
                let x = min(max(rect.midX, 44), max(44, proxy.size.width - 44))
                let y = max(16, rect.minY - 12)
                HStack(spacing: 4) {
                    Text("\(index + 1)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.22)))
                    Text(bubbleLabel(code))
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 110)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.72)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.5))
                .shadow(radius: 3, y: 1)
                .position(x: x, y: y)
                .onTapGesture {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code.payload, forType: .string)
                    Toast.showSuccess(title: L("已复制"))
                }
            }
        }
    }

    private func fitRect(in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2,
                      y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    private func bubbleLabel(_ code: Barcode.Code) -> String {
        if let wifi = Barcode.parseWiFi(code.payload) { return wifi.ssid }
        if let url = Barcode.webURL(from: code.payload) { return url.host ?? code.payload }
        let trimmed = code.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 20 ? String(trimmed.prefix(20)) + "…" : trimmed
    }
}

struct OCRImageView: NSViewRepresentable {
    let image: CGImage
    var enableLiveText: Bool = true

    final class Coordinator {
        var analysisTask: Task<Void, Never>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LiveTextImageView {
        let view = LiveTextImageView()
        view.display(image: image, enableLiveText: enableLiveText, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: LiveTextImageView, context: Context) {
        nsView.display(image: image, enableLiveText: enableLiveText, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: LiveTextImageView, coordinator: Coordinator) {
        coordinator.analysisTask?.cancel()
        coordinator.analysisTask = nil
        nsView.releaseAnalysis()
    }
}

@MainActor
final class LiveTextImageView: NSView, ImageAnalysisOverlayViewDelegate {
    private let imageView = NSImageView()
    private let overlay = ImageAnalysisOverlayView(frame: .zero)
    private var currentImageID: ObjectIdentifier?
    private var liveTextEnabled = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.imageFrameStyle = .none
        addSubview(imageView)
        overlay.delegate = self
        overlay.preferredInteractionTypes = .textSelection
        overlay.trackingImageView = imageView
        overlay.isHidden = true
        addSubview(overlay)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        overlay.frame = bounds
        overlay.setContentsRectNeedsUpdate()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func display(image: CGImage, enableLiveText: Bool, coordinator: OCRImageView.Coordinator) {
        let newID = ObjectIdentifier(image)
        let changed = newID != currentImageID || enableLiveText != liveTextEnabled
        guard changed else { return }
        currentImageID = newID
        liveTextEnabled = enableLiveText
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        coordinator.analysisTask?.cancel()
        coordinator.analysisTask = nil
        overlay.analysis = nil
        overlay.isHidden = !enableLiveText
        guard enableLiveText, ImageAnalyzer.isSupported else { return }
        coordinator.analysisTask = Task { [weak self] in
            do {
                let analyzer = ImageAnalyzer()
                var configuration = ImageAnalyzer.Configuration(.text)
                configuration.locales = ["zh-Hans", "zh-Hant", "en-US"]
                let analysis = try await analyzer.analyze(image, orientation: .up, configuration: configuration)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.currentImageID == newID else { return }
                    self.overlay.analysis = analysis
                    self.overlay.setContentsRectNeedsUpdate()
                }
            } catch {
                Log.app.error("Live Text 图片分析失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func releaseAnalysis() {
        currentImageID = nil
        overlay.analysis = nil
        imageView.image = nil
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard let image = imageView.image,
              image.size.width > 0, image.size.height > 0 else { return overlayView.bounds }
        let bounds = overlayView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2,
                      y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}
