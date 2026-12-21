// [INPUT]: 依赖TranslationService、应用设置、LucideImage、玻璃背板与划词回填。
// [OUTPUT]: 提供翻译视图模型、玻璃翻译窗口、原文编辑视图与译文回填动作。
// [POS]: UI 的翻译交互入口，承接选区识别、划词翻译和手动输入。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

/// 翻译窗口的视图模型：原文可编辑（输入翻译 / OCR 结果回填共用），
/// 翻译执行统一走 translate()，调用方不再各自内联服务逻辑。
@MainActor
final class TranslationViewModel: ObservableObject {
    @Published var original = "" {
        didSet {
            guard original != oldValue else { return }
            translateTask?.cancel()
            translateTask = nil
            isLoading = false
            translation = ""
            error = nil
        }
    }
    @Published var translation = ""
    @Published var isLoading = false
    @Published var error: String?
    /// 划词翻译呼出时的原应用；有值时显示「回填」按钮。
    @Published var sourceApp: NSRunningApplication?
    var onClose: (() -> Void)?
    private var translateTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0

    /// 预填原文并可选立即翻译（OCR / 划词流程用）
    convenience init(original: String, autoTranslate: Bool, sourceApp: NSRunningApplication? = nil) {
        self.init()
        self.sourceApp = sourceApp
        self.original = original
        if autoTranslate, !original.isEmpty {
            translate()
        }
    }

    init() {}

    /// 窗口内切换语言/风格后：已有原文且不在加载中时自动重译
    func retranslateIfPossible() {
        if !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isLoading {
            translate()
        }
    }

    func cancelTranslation() {
        translateTask?.cancel()
        translateTask = nil
        isLoading = false
    }

    /// 将译文回填到划词来源应用；失败时退回剪贴板并提示手动粘贴。
    func pasteBackToSourceApp() {
        let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let app = sourceApp, !app.isTerminated,
           SelectionTextGrabber.pasteBack(text: text, to: app) {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Toast.show(title: L("译文已复制"), detail: L("这里不能自动贴回，请手动粘贴"))
    }

    /// 统一的翻译执行入口：设置里的服务商 / 模型 / 语言 / 风格
    func translate() {
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        translateTask?.cancel()
        requestGeneration &+= 1
        let gen = requestGeneration
        let config = AppSettings.shared.translationConfig
        isLoading = true
        error = nil
        translation = ""
        translateTask = Task { @MainActor [weak self] in
            defer {
                if self?.requestGeneration == gen {
                    self?.isLoading = false
                    self?.translateTask = nil
                }
            }
            do {
                let output = try await TranslationService.translate(text, config: config)
                guard !Task.isCancelled, self?.requestGeneration == gen else { return }
                self?.translation = output
            } catch is CancellationError {
                return
            } catch {
                guard self?.requestGeneration == gen else { return }
                self?.error = error.localizedDescription
            }
        }
    }
}

/// 翻译窗口：顶部原文输入（可键入 / 粘贴），下方译文。
/// OCR 翻译、划词翻译与手动输入翻译共用这一个窗口。
@MainActor
final class TranslationPresenter {
    static let shared = TranslationPresenter()
    private var entries: [(window: NSWindow, model: TranslationViewModel)] = []
    /// 每扇窗口的 willClose token，关窗时一并移除，避免 NotificationCenter 累积注册
    private var closeObservers: [NSWindow: NSObjectProtocol] = [:]

    /// 打开翻译窗口；original 非空则回填并（autoTranslate 时）立即翻译。
    /// sourceApp 用于划词回填；anchor 为 Cocoa 屏幕坐标，给出时窗口贴近选区位置。
    @discardableResult
    func present(original: String = "", autoTranslate: Bool = false,
                 sourceApp: NSRunningApplication? = nil,
                 anchor: NSPoint? = nil) -> TranslationViewModel {
        // 已有窗口则复用：回填原文并翻译，避免开一堆窗口
        if let entry = reuseExistingEntry() {
            entry.model.sourceApp = sourceApp
            entry.model.original = original
            if autoTranslate, !original.isEmpty { entry.model.translate() }
            if let anchor { position(entry.window, near: anchor) }
            WindowPresentation.present(entry.window)
            return entry.model
        }
        let model = TranslationViewModel(original: original, autoTranslate: autoTranslate, sourceApp: sourceApp)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("翻译")
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly
        WindowPresentation.configure(window)
        window.minSize = NSSize(width: 380, height: 360)
        window.isOpaque = false
        window.backgroundColor = .clear
        let hosting = NSHostingView(rootView: TranslationView(model: model))
        hosting.wantsLayer = true
        window.contentView = GlassContainerView(content: hosting, role: .window, cornerRadius: 0)
        model.onClose = { [weak window] in window?.close() }
        if let anchor {
            position(window, near: anchor)
        } else {
            window.center()
        }
        WindowPresentation.present(window)
        entries.append((window, model))
        let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                           object: window, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let closed = note.object as? NSWindow else { return }
                self?.entries.removeAll { $0.window === closed }
                if let token = self?.closeObservers.removeValue(forKey: closed) {
                    NotificationCenter.default.removeObserver(token)
                }
            }
        }
        closeObservers[window] = token
        return model
    }

    private func reuseExistingEntry() -> (window: NSWindow, model: TranslationViewModel)? {
        guard let entry = entries.last else { return nil }
        return entry
    }

    /// 把翻译窗口放在选区附近，并夹回当前屏幕可见区域。
    private func position(_ window: NSWindow, near anchor: NSPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) }
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = window.frame.size
        let gap: CGFloat = 12
        var x = anchor.x + gap
        var y = anchor.y - size.height - gap
        if x + size.width > visible.maxX - 8 { x = anchor.x - size.width - gap }
        if y < visible.minY + 8 { y = anchor.y + gap }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        y = min(max(y, visible.minY + 8), visible.maxY - size.height - 8)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class TranslationUIState: ObservableObject {
    @Published var copiedRecently = false
}

struct TranslationView: View {
    @ObservedObject var model: TranslationViewModel
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var ui = TranslationUIState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 语言 / 风格就地可调（写入设置，OCR / 划词翻译同样生效）；改动后自动重译
            HStack(spacing: 10) {
                Text(L("译成")).font(.caption).foregroundStyle(.secondary)
                Picker(L("译成"), selection: Binding(
                    get: { settings.translateTargetLang },
                    set: { settings.translateTargetLang = $0; model.retranslateIfPossible() })) {
                    ForEach(TranslateLanguage.allCases.filter { $0 != .auto }) { l in Text(l.label).tag(l.rawValue) }
                }.pickerStyle(.menu).labelsHidden().frame(width: 118)
                Spacer(minLength: 4)
                Text(L("风格")).font(.caption).foregroundStyle(.secondary)
                Picker(L("风格"), selection: Binding(
                    get: { settings.translateStyle },
                    set: { settings.translateStyle = $0; model.retranslateIfPossible() })) {
                    ForEach(TranslateStyle.allCases) { st in Text(st.label).tag(st.rawValue) }
                }.pickerStyle(.menu).labelsHidden().frame(width: 88)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(cardFill(stronger: false))
            .overlay(cardBorder)

            HStack(spacing: 8) {
                Label(L("原文"), lucideIcon: .languages, iconSize: 12)
                    .font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
                Spacer()
                if model.isLoading {
                    Button { model.cancelTranslation() } label: {
                        Label(L("取消"), lucideIcon: .x, iconSize: 11)
                    }
                } else {
                    Button { model.translate() } label: {
                        Label(L("翻译"), lucideIcon: .sparkles, iconSize: 11)
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(L("翻译") + " (⌘↩)")
                    .disabled(model.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            box(height: 120) {
                // AppKit 文本视图：键入 / 粘贴 / ⌘A 全选（SwiftUI TextEditor 在
                // CLT 工具链下行为不稳，且 NSTextView 换行与选中行为更可靠）
                EditableText(text: $model.original, font: NSFont.systemFont(ofSize: 13), autoFocus: model.original.isEmpty)
            }

            Label(L("译文"), lucideIcon: .sparkles, iconSize: 12)
                .font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            box(height: nil) {
                ScrollView {
                    Group {
                        if model.isLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L("翻译中…")).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.opacity)
                        } else if let error = model.error {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(error).foregroundStyle(.red).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                HStack(spacing: 12) {
                                    Button(L("重试")) { model.translate() }
                                    Button(L("服务设置")) { StatusItemController.showSettings(section: "translate") }
                                }
                                .font(SettingsAppearance.detailFont)
                            }
                            .transition(.opacity)
                        } else if model.translation.isEmpty {
                            Text(L("译文将显示在这里"))
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(model.translation).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.opacity)
                        }
                    }
                    .padding(2)
                    .animation(Motion.quick(reduceMotion), value: model.isLoading)
                    .animation(Motion.quick(reduceMotion), value: model.error)
                    .animation(Motion.quick(reduceMotion), value: model.translation)
                }
            }
            .frame(minHeight: 140)

            HStack(spacing: 8) {
                Text(providerStatus)
                    .font(SettingsAppearance.detailFont)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(0)
                Spacer(minLength: 8)
                if canPasteBack {
                    Button { model.pasteBackToSourceApp() } label: {
                        Label(L("回填"), lucideIcon: .arrowUpRight, iconSize: 12)
                    }
                    .keyboardShortcut(.return, modifiers: .option)
                    .help(L("回填到原应用") + " (⌥↩)")
                    .disabled(model.translation.isEmpty || model.isLoading)
                    .fixedSize()
                    .transition(.opacity)
                }
                Button { copy() } label: {
                    if ui.copiedRecently {
                        Label(L("已复制"), lucideIcon: .check, iconSize: 12)
                    } else {
                        Label(L("复制译文"), lucideIcon: .copy, iconSize: 12)
                    }
                }
                .disabled(model.translation.isEmpty)
                .fixedSize()
                Button { model.onClose?() } label: { Text(L("关闭窗口")) }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
            }
            .animation(Motion.quick(reduceMotion), value: canPasteBack)
        }
        .padding(16)
        .frame(minWidth: 380, minHeight: 360)
    }

    private var canPasteBack: Bool {
        guard let app = model.sourceApp else { return false }
        return !app.isTerminated
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
    }

    private func cardFill(stronger: Bool) -> some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.primary.opacity(stronger ? 0.075 : 0.055))
    }

    private func box<Content: View>(height: CGFloat?, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height, alignment: .topLeading)
            .background(cardFill(stronger: true))
            .overlay(cardBorder)
    }

    /// 底部状态：当前翻译实际使用的服务
    private var providerStatus: String {
        if settings.translateProvider == .deepSeek {
            return "DeepSeek · \(settings.activeTranslateModel)"
        }
        let format = CustomAPIFormat(rawValue: settings.translateCustomFormat) ?? .openAIChat
        return String(format: L("自定义 · %@ · %@"), format.label, settings.activeTranslateModel)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.translation, forType: .string)
        Toast.showSuccess(title: L("已复制译文"))
        withAnimation(Motion.quick(reduceMotion)) { ui.copiedRecently = true }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(Motion.quick(reduceMotion)) { ui.copiedRecently = false }
        }
    }
}

/// NSTextView 包装（可编辑、多行）。用 NSTextView.scrollableTextView() 工厂：
/// 手工 new 出的 NSTextView 初始尺寸为零，点不中也无法输入。
struct EditableText: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont = .systemFont(ofSize: 13)
    var autoFocus: Bool = false
    /// 非空时 ⏎ 直接提交（Shift+⏎ 换行）；nil 保持 ⏎ 换行的原行为
    var onCommit: (() -> Void)? = nil
    var onHeightChange: ((CGFloat) -> Void)? = nil
    /// 输入法正在组合文字时回调（例如中文拼音尚未上屏）
    var onCompositionChange: ((Bool) -> Void)? = nil

    /// 可拦截回车的文本视图
    final class CommitTextView: NSTextView {
        var onCommit: (() -> Void)?
        var onHeightChange: ((CGFloat) -> Void)?
        var onCompositionChange: ((Bool) -> Void)?
        private var reportedHeight: CGFloat = 0

        func reportHeight() {
            guard let onHeightChange, let layoutManager, let textContainer else { return }
            layoutManager.ensureLayout(for: textContainer)
            let height = min(150, max(52, ceil(layoutManager.usedRect(for: textContainer).height + textContainerInset.height * 2)))
            guard abs(height - reportedHeight) > 1 else { return }
            reportedHeight = height
            DispatchQueue.main.async { onHeightChange(height) }
        }

        override func layout() {
            super.layout()
            reportHeight()
        }

        func reportCompositionState() {
            let composing = hasMarkedText()
            DispatchQueue.main.async { [weak self] in
                self?.onCompositionChange?(composing)
            }
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            reportCompositionState()
        }

        override func unmarkText() {
            super.unmarkText()
            reportCompositionState()
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36, !hasMarkedText(), let onCommit {   // Return
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if !flags.contains(.shift) {
                    onCommit()
                    return
                }
            }
            super.keyDown(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditableText
        init(_ parent: EditableText) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            (view as? CommitTextView)?.reportHeight()
            (view as? CommitTextView)?.reportCompositionState()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // 手工构建（scrollableTextView 工厂给的是通用类，无法挂回车拦截）
        let textView = CommitTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = font
        textView.textColor = .labelColor
        textView.delegate = context.coordinator
        textView.string = text
        textView.onCommit = onCommit
        textView.onHeightChange = onHeightChange
        textView.onCompositionChange = onCompositionChange
        textView.textContainerInset = NSSize(width: 0, height: 8)
        // 手工构建必须配齐的自动布局参数（对齐工厂行为）
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        if autoFocus {
            DispatchQueue.main.async { [weak textView] in
                textView?.window?.makeFirstResponder(textView)
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? CommitTextView else { return }
        context.coordinator.parent = self
        textView.onCommit = onCommit
        textView.onHeightChange = onHeightChange
        textView.onCompositionChange = onCompositionChange
        // Do not replace the backing string while an IME owns marked text.
        // SwiftUI may re-render when composition state changes; replacing the
        // string here would cancel the active Chinese/Japanese composition.
        if !textView.hasMarkedText(), textView.string != text {
            let selectedRanges = textView.selectedRanges
            textView.string = text
            textView.selectedRanges = selectedRanges
        }
        // 空内容时文本视图高度会被压到 0，点不中输入框；撑到可视高度
        let visibleHeight = scroll.contentView.bounds.height
        if textView.frame.height < visibleHeight {
            textView.frame.size.height = visibleHeight
        }
        textView.reportHeight()
    }
}
