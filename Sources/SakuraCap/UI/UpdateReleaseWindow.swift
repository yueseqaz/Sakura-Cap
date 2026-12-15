import AppKit

@MainActor
final class UpdateReleaseWindow: NSWindowController {
    private static var current: UpdateReleaseWindow?
    private var pageURL: URL?
    private var onInstall: () -> Void

    static func show(version: String, notes: String, isNewer: Bool, pageURL: URL?,
                     activate: Bool = true, onInstall: @escaping () -> Void) {
        // 复用已有窗口时必须原地刷新内容——否则再次检查更新只会把
        // 上一次的旧版本信息原样顶到前面（窗口没关时尤为明显）
        if let current {
            current.pageURL = pageURL
            current.onInstall = onInstall
            current.buildPage(version: version, notes: notes, isNewer: isNewer)
            current.present(activate: activate)
            return
        }
        let controller = UpdateReleaseWindow(version: version, notes: notes, isNewer: isNewer,
                                             pageURL: pageURL, onInstall: onInstall)
        current = controller
        controller.window?.center()
        controller.present(activate: activate)
    }

    private func present(activate: Bool) {
        guard let window else { return }
        WindowPresentation.clampToVisibleScreen(window)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
        Motion.fadeInWindow(window, finalOrigin: window.frame.origin, duration: Motion.fast, makeKey: activate)
    }

    private init(version: String, notes: String, isNewer: Bool, pageURL: URL?, onInstall: @escaping () -> Void) {
        self.pageURL = pageURL
        self.onInstall = onInstall
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 520, height: 420)
        window.isReleasedWhenClosed = false
        window.title = L("Sakura-Cap 更新")
        WindowPresentation.configure(window)
        super.init(window: window)
        buildPage(version: version, notes: notes, isNewer: isNewer)
    }

    required init?(coder: NSCoder) { nil }

    private func buildPage(version: String, notes: String, isNewer: Bool) {
        let size = window?.contentView?.bounds.size ?? NSSize(width: 620, height: 540)
        let canvas = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        canvas.material = .windowBackground
        canvas.state = .active
        canvas.autoresizingMask = [.width, .height]
        window?.contentView = canvas

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(icon)

        let badge = makeLabel(isNewer ? L("发现新版本") : L("已是最新版本"),
                              font: .systemFont(ofSize: 12, weight: .semibold), color: .secondaryLabelColor)
        let titleLabel = makeLabel("Sakura-Cap \(version)",
                                   font: .systemFont(ofSize: 28, weight: .bold), color: .labelColor)
        let subLabel = makeLabel(isNewer ? String(format: L("当前版本 v%@，已发布新版本。"), AppInfo.version)
                                         : L("看看这个版本有哪些变化。"),
                                 font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        let sectionLabel = makeLabel(L("版本更新内容"),
                                     font: .systemFont(ofSize: 16, weight: .semibold), color: .labelColor)
        let topSep = makeSeparator()
        let bottomSep = makeSeparator()

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: max(300, size.width - 78), height: 240))
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.textContainerInset = NSSize(width: 0, height: 8)
        text.textStorage?.setAttributedString(Self.renderNotes(notes))
        scroll.documentView = text

        for v in [badge, titleLabel, subLabel, sectionLabel, topSep, scroll, bottomSep] {
            canvas.addSubview(v)
        }

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10
        footer.translatesAutoresizingMaskIntoConstraints = false
        if pageURL != nil {
            let link = ReleaseLinkButton(title: L("查看发布页"), target: self, action: #selector(openRelease))
            link.bezelStyle = .inline
            link.isBordered = false
            link.contentTintColor = .controlAccentColor
            link.font = .systemFont(ofSize: 13, weight: .medium)
            footer.addArrangedSubview(link)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footer.addArrangedSubview(spacer)

        let close = NSButton(title: isNewer ? L("稍后") : L("完成"), target: self, action: #selector(hide))
        close.bezelStyle = .rounded
        footer.addArrangedSubview(close)
        if isNewer {
            let install = NSButton(title: L("下载并安装"), target: self, action: #selector(installUpdate))
            install.bezelStyle = .rounded
            install.bezelColor = .controlAccentColor
            install.keyEquivalent = "\r"
            footer.addArrangedSubview(install)
        }
        canvas.addSubview(footer)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 32),
            icon.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 32),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),

            badge.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 18),
            badge.topAnchor.constraint(equalTo: icon.topAnchor, constant: 2),
            badge.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -32),

            titleLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            titleLabel.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 2),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -32),

            subLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            subLabel.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -32),

            sectionLabel.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
            sectionLabel.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 24),

            topSep.leadingAnchor.constraint(equalTo: canvas.leadingAnchor, constant: 32),
            topSep.trailingAnchor.constraint(equalTo: canvas.trailingAnchor, constant: -32),
            topSep.topAnchor.constraint(equalTo: sectionLabel.bottomAnchor, constant: 8),

            scroll.leadingAnchor.constraint(equalTo: topSep.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: topSep.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topSep.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottomSep.topAnchor, constant: -10),

            bottomSep.leadingAnchor.constraint(equalTo: topSep.leadingAnchor),
            bottomSep.trailingAnchor.constraint(equalTo: topSep.trailingAnchor),
            bottomSep.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -14),

            footer.leadingAnchor.constraint(equalTo: topSep.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: topSep.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: canvas.bottomAnchor, constant: -18),
        ])
    }

    private func makeLabel(_ value: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.font = font
        label.textColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeSeparator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }

    private static func renderNotes(_ markdown: String) -> NSAttributedString {
        let output = NSMutableAttributedString(string: "")
        var inCode = false
        for line in markdown.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); continue }
            if trimmed.isEmpty { continue }
            let heading = trimmed.prefix(while: { $0 == "#" }).count
            let isHeading = !inCode && (1...6).contains(heading) && trimmed.dropFirst(heading).hasPrefix(" ")
            if output.length == 0, isHeading { continue }
            let bullet = !inCode && (trimmed.hasPrefix("- ") || trimmed.hasPrefix("* "))
            let quote = !inCode && trimmed.hasPrefix("> ")
            let content = isHeading ? String(trimmed.dropFirst(heading + 1))
                        : bullet || quote ? String(trimmed.dropFirst(2)) : trimmed
            let prefix = bullet ? "•  " : quote ? "▏  " : ""
            let font: NSFont = inCode ? .monospacedSystemFont(ofSize: 12, weight: .regular)
                : isHeading ? .systemFont(ofSize: heading <= 2 ? 17 : 15, weight: .semibold)
                : .systemFont(ofSize: 13)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            style.paragraphSpacing = isHeading ? 13 : 9
            if bullet { style.headIndent = 22 }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: isHeading ? NSColor.labelColor : NSColor.secondaryLabelColor,
                .paragraphStyle: style
            ]
            let rendered = NSMutableAttributedString(string: prefix, attributes: attributes)
            if let inline = try? AttributedString(markdown: content,
                                                  options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                let decorated = NSMutableAttributedString(attributedString: NSAttributedString(inline))
                decorated.addAttributes(attributes, range: NSRange(location: 0, length: decorated.length))
                var fontRuns: [(NSRange, NSFont)] = []
                decorated.enumerateAttribute(NSAttributedString.Key("NSInlinePresentationIntent"),
                                             in: NSRange(location: 0, length: decorated.length)) { value, range, _ in
                    let intent = (value as? NSNumber)?.intValue ?? 0
                    if intent & 2 != 0 {
                        fontRuns.append((range, .systemFont(ofSize: font.pointSize, weight: .semibold)))
                    } else if intent & 4 != 0 {
                        fontRuns.append((range, .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)))
                    } else if intent & 1 != 0 {
                        fontRuns.append((range, NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)))
                    }
                }
                for (range, font) in fontRuns { decorated.addAttribute(.font, value: font, range: range) }
                rendered.append(decorated)
            } else {
                rendered.append(NSAttributedString(string: content, attributes: attributes))
            }
            rendered.append(NSAttributedString(string: "\n", attributes: attributes))
            output.append(rendered)
        }
        if output.length == 0 {
            output.append(NSAttributedString(string: L("暂时无法获取更新说明，可在发布页查看。"),
                                             attributes: [.font: NSFont.systemFont(ofSize: 13),
                                                          .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return output
    }

    @objc private func hide() {
        guard let window else { return }
        Motion.fadeOutWindow(window, duration: Motion.fast)
    }
    @objc private func openRelease() { if let pageURL { NSWorkspace.shared.open(pageURL) } }
    @objc private func installUpdate() {
        window?.orderOut(nil)
        onInstall()
    }
}

private final class ReleaseLinkButton: NSButton {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
