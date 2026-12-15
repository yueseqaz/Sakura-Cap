// [INPUT]: 依赖TranslationService、应用设置与 LucideImage。
// [OUTPUT]: 提供翻译视图模型、窗口和原文编辑视图。
// [POS]: UI 的翻译交互入口，承接选区识别和手动输入。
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
    var onClose: (() -> Void)?
    private var translateTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0

    /// 预填原文并可选立即翻译（OCR 流程用）
    convenience init(original: String, autoTranslate: Bool) {
        self.init()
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
/// OCR 翻译与手动输入翻译共用这一个窗口。
@MainActor
final class TranslationPresenter {
    static let shared = TranslationPresenter()
    private var windows: [NSWindow] = []
    /// 每扇窗口的 willClose token，关窗时一并移除，避免 NotificationCenter 累积注册
    private var closeObservers: [NSWindow: NSObjectProtocol] = [:]

    /// 打开翻译窗口；original 非空则回填并（autoTranslate 时）立即翻译
    @discardableResult
    func present(original: String = "", autoTranslate: Bool = false) -> TranslationViewModel {
        NSApp.activate(ignoringOtherApps: true)
        // 已有窗口则复用：回填原文并翻译，避免开一堆窗口
        if let model = reuseExisting() {
            model.original = original
            if autoTranslate, !original.isEmpty { model.translate() }
            return model
        }
        let model = TranslationViewModel(original: original, autoTranslate: autoTranslate)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("翻译")
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly
        WindowPresentation.configure(window)
        window.minSize = NSSize(width: 360, height: 340)
        window.contentView = NSHostingView(rootView: TranslationView(model: model))
        model.onClose = { [weak window] in window?.close() }
        window.center()
        WindowPresentation.clampToVisibleScreen(window)
        window.makeKeyAndOrderFront(nil)
        windows.append(window)
        let token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                           object: window, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let closed = note.object as? NSWindow else { return }
                self?.windows.removeAll { $0 === closed }
                if let token = self?.closeObservers.removeValue(forKey: closed) {
                    NotificationCenter.default.removeObserver(token)
                }
            }
        }
        closeObservers[window] = token
        return model
    }

    private func reuseExisting() -> TranslationViewModel? {
        guard let window = windows.last,
              let hosting = window.contentView as? NSHostingView<TranslationView> else { return nil }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return hosting.rootView.model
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
        VStack(alignment: .leading, spacing: 8) {
            // 语言 / 风格就地可调（写入设置，OCR 翻译同样生效）；改动后自动重译
            HStack(spacing: 12) {
                Text(L("译成")).font(.caption).foregroundStyle(.secondary)
                Picker(L("译成"), selection: Binding(
                    get: { settings.translateTargetLang },
                    set: { settings.translateTargetLang = $0; model.retranslateIfPossible() })) {
                    ForEach(TranslateLanguage.allCases.filter { $0 != .auto }) { l in Text(l.label).tag(l.rawValue) }
                }.pickerStyle(.menu).labelsHidden().frame(width: 120)
                Spacer()
                Text(L("风格")).font(.caption).foregroundStyle(.secondary)
                Picker(L("风格"), selection: Binding(
                    get: { settings.translateStyle },
                    set: { settings.translateStyle = $0; model.retranslateIfPossible() })) {
                    ForEach(TranslateStyle.allCases) { st in Text(st.label).tag(st.rawValue) }
                }.pickerStyle(.menu).labelsHidden().frame(width: 90)
            }
            HStack {
                Text(L("原文")).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
                Spacer()
                if model.isLoading {
                    Button { model.cancelTranslation() } label: { Text(L("取消")) }
                } else {
                    Button { model.translate() } label: { Text(L("翻译")) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .help(L("翻译") + " (⌘↩)")
                        .disabled(model.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            box {
                // AppKit 文本视图：键入 / 粘贴 / ⌘A 全选（SwiftUI TextEditor 在
                // CLT 工具链下行为不稳，且 NSTextView 换行与选中行为更可靠）
                EditableText(text: $model.original, font: NSFont.systemFont(ofSize: 13), autoFocus: model.original.isEmpty)
                    .frame(height: 120)
            }

            Text(L("译文")).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            box {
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

            HStack {
                Text(providerStatus)
                    .font(SettingsAppearance.detailFont).foregroundStyle(.tertiary)
                Spacer()
                Button { copy() } label: {
                    if ui.copiedRecently {
                        Label(L("已复制"), lucideIcon: .check)
                    } else {
                        Text(L("复制译文"))
                    }
                }
                .disabled(model.translation.isEmpty)
                Button { model.onClose?() } label: { Text(L("关闭窗口")) }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 360, minHeight: 340)
    }

    private func box<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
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
