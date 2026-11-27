import AppKit

/// 顶部居中的小提示条（toast），自动消失（loading 除外）；带状态图标、入场/退场动效与可选操作按钮。
@MainActor
final class Toast {
    enum Style {
        case info
        case success
        case error
        case loading
    }

    private static var window: NSWindow?
    private static var timer: Timer?
    private static var actionTarget: ToastAction?
    private static var generation: UInt64 = 0
    static var reservedTopInset: CGFloat = 0

    private static let maxWidth: CGFloat = 360

    /// 仅提示（默认中性提示；保留原有签名兼容全部调用方）
    static func show(title: String, detail: String?, level: NSWindow.Level? = nil, style: Style = .info) {
        present(title: title, detail: detail, actionTitle: nil, action: nil, level: level, style: style)
    }

    static func showSuccess(title: String, detail: String? = nil, level: NSWindow.Level? = nil) {
        present(title: title, detail: detail, actionTitle: nil, action: nil, level: level, style: .success)
    }

    static func showError(title: String, detail: String? = nil, level: NSWindow.Level? = nil) {
        present(title: title, detail: detail, actionTitle: nil, action: nil, level: level, style: .error)
    }

    static func showLoading(title: String, detail: String? = nil, level: NSWindow.Level? = nil) {
        present(title: title, detail: detail, actionTitle: nil, action: nil, level: level, style: .loading)
    }

    /// 带操作按钮（如「打开」）
    static func show(title: String, detail: String?, actionTitle: String, style: Style = .info, action: @escaping () -> Void) {
        present(title: title, detail: detail, actionTitle: actionTitle, action: action, style: style)
    }

    private static func present(title: String,
                                detail: String?,
                                actionTitle: String?,
                                action: (() -> Void)?,
                                level: NSWindow.Level? = nil,
                                style: Style = .info) {
        generation &+= 1
        let activeGen = generation
        timer?.invalidate()
        timer = nil
        actionTarget = nil
        if let previous = window {
            previous.orderOut(nil)
            window = nil
        }

        let container = NSView()
        SettingsAppearance.applySurface(to: container, fill: SettingsAppearance.sidebar,
                                        border: SettingsAppearance.separator, radius: 10)

        let leadingBadge: NSView
        if style == .loading {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            spinner.setContentHuggingPriority(.required, for: .horizontal)
            leadingBadge = spinner
        } else {
            let symbolName: String
            let tintColor: NSColor
            switch style {
            case .info:
                symbolName = "info.circle.fill"
                tintColor = SettingsAppearance.focus
            case .success:
                symbolName = "checkmark.circle.fill"
                tintColor = SettingsAppearance.success
            case .error:
                symbolName = "exclamationmark.triangle.fill"
                tintColor = SettingsAppearance.error
            case .loading:
                symbolName = "info.circle.fill"
                tintColor = SettingsAppearance.focus
            }
            let iconView = NSImageView()
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
            iconView.contentTintColor = tintColor
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            iconView.setContentHuggingPriority(.required, for: .horizontal)
            leadingBadge = iconView
        }

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let infoStack = NSStackView()
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 2
        infoStack.addArrangedSubview(titleLabel)
        infoStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        if let detail, !detail.isEmpty {
            let shown = detail.count > 72 ? String(detail.prefix(72)) + "…" : detail
            let detailLabel = NSTextField(labelWithString: shown)
            detailLabel.font = .systemFont(ofSize: 11.5)
            detailLabel.textColor = .secondaryLabelColor
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            infoStack.addArrangedSubview(detailLabel)
        }

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        row.addArrangedSubview(leadingBadge)
        row.addArrangedSubview(infoStack)

        let hasAction = actionTitle != nil && action != nil
        if let actionTitle, let action {
            let target = ToastAction(action)
            actionTarget = target
            let button = NSButton(title: actionTitle, target: target, action: #selector(ToastAction.fire))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(button)
        }

        row.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 13),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        ])

        var size = container.fittingSize
        size.width = min(max(size.width, 170), maxWidth)
        let toastWindow = ToastWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: .borderless, backing: .buffered, defer: false)
        toastWindow.isOpaque = false
        toastWindow.backgroundColor = .clear
        toastWindow.hasShadow = true
        toastWindow.level = level ?? NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 5)
        toastWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        toastWindow.ignoresMouseEvents = !hasAction
        toastWindow.sharingType = .readOnly
        container.frame = NSRect(origin: .zero, size: size)
        toastWindow.contentView = container

        var finalOrigin = NSPoint.zero
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let topOffset = max(24, reservedTopInset)
            finalOrigin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - topOffset)
        }

        Self.window = toastWindow
        Motion.fadeInWindow(toastWindow, finalOrigin: finalOrigin, slideY: Motion.reduceMotion ? 0 : 8, duration: Motion.fast)

        guard style != .loading else { return }
        let duration: TimeInterval = hasAction ? 6.0 : (style == .error ? 4.2 : 2.6)
        timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { _ in
            Task { @MainActor in
                guard generation == activeGen else { return }
                dismiss()
            }
        }
    }

    static func dismiss() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        actionTarget = nil
        guard let current = window else { return }
        window = nil
        Motion.fadeOutWindow(current, slideY: Motion.reduceMotion ? 0 : 6, duration: Motion.fast)
    }
}

/// 让无边框 toast 能接收按钮点击
private final class ToastWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ToastAction: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() {
        handler()
        Toast.dismiss()
    }
}
