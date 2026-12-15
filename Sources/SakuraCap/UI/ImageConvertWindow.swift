import AppKit
import ImageIO
import UniformTypeIdentifiers

/// 批量图片格式转换：质量滑块、实际编码大小预览；使用共享输出目录，保留原文件。
@MainActor
final class ImageConvertToolController: NSObject {
    static let shared = ImageConvertToolController()

    private var window: NSWindow?
    private var items: [ConvertItem] = []
    private var isCancelling = false
    private var lastExport: ExportResult?
    private let queueHistory = UndoManager()

    private let formats = ImageOutputFormat.available
    private let worker = ImageConversionWorker()
    private var estimateTask: Task<Void, Never>?
    private var convertTask: Task<Void, Never>?
    private var estimateWaiting = false
    private var estimateID = UUID()
    private var estimatedSizes: [URL: Int] = [:]
    private var previewImages: [URL: NSImage] = [:]
    private var estimateFailures: [URL: String] = [:]
    private var format: ImageOutputFormat?
    private var quality = 0.9
    private var preservesQuality = false

    private var tableView: ImageConvertTableView!
    private var emptyState: NSStackView!
    private var scrollView: NSScrollView!
    private var hintLabel: NSTextField!
    private var contextLabel: NSTextField!
    private var qualitySlider: NSSlider!
    private var qualityLabel: NSTextField!
    private var convertButton: NSButton!
    private var addButton: NSButton!
    private var removeButton: NSButton!
    private var undoButton: NSButton!
    private var revealButton: NSButton!
    private var progressIndicator: NSProgressIndicator!
    private var formatPopup: NSPopUpButton!
    private var preserveQualityButton: NSButton!
    private var estimateLabel: NSTextField!

    private var converting: Bool { convertTask != nil }

    private var canAdjustQuality: Bool {
        if items.isEmpty { return format?.supportsCompressionQuality ?? true }
        return items.contains { $0.canAdjustQuality(for: format) }
    }

    private var options: ImageConversionOptions {
        ImageConversionOptions(format: format, quality: preservesQuality || !canAdjustQuality ? nil : quality)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            WindowPresentation.clampToVisibleScreen(window)
            window.makeKeyAndOrderFront(nil)
            refreshUI()
            return
        }
        let window = ImageConvertWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("图片格式转换")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 400)
        WindowPresentation.configure(window)
        window.sharingType = .readOnly
        window.delegate = self
        queueHistory.groupsByEvent = false

        // 列表
        tableView = ImageConvertTableView()
        tableView.onDelete = { [weak self] in self?.removeSelectedTapped() }
        let previewColumn = NSTableColumn(identifier: .init("preview"))
        previewColumn.title = L("预览")
        previewColumn.width = 64
        previewColumn.minWidth = 64
        previewColumn.maxWidth = 64
        let nameColumn = NSTableColumn(identifier: .init("name"))
        nameColumn.title = L("文件")
        nameColumn.width = 196
        nameColumn.minWidth = 120
        let sizeColumn = NSTableColumn(identifier: .init("size"))
        sizeColumn.title = L("尺寸")
        sizeColumn.width = 100
        let bytesColumn = NSTableColumn(identifier: .init("bytes"))
        bytesColumn.title = L("原始大小")
        bytesColumn.width = 100
        let estimatedColumn = NSTableColumn(identifier: .init("estimated"))
        estimatedColumn.title = L("预计输出大小")
        estimatedColumn.width = 120
        for column in [previewColumn, nameColumn, sizeColumn, bytesColumn, estimatedColumn] {
            tableView.addTableColumn(column)
        }
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.rowHeight = 60
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.style = .inset
        tableView.dataSource = self
        tableView.delegate = self

        scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor

        let dropArea = ImageConvertDropView(frame: .zero)
        dropArea.onDrop = { [weak self] urls in self?.add(urls: urls) ?? false }
        dropArea.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        dropArea.addSubview(scrollView)

        let emptyTitle = NSTextField(labelWithString: L("将图片拖到这里"))
        emptyTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        let emptyHint = NSTextField(labelWithString: L("或按 ⌘O 选择图片"))
        emptyHint.textColor = .secondaryLabelColor
        emptyState = NSStackView(views: [emptyTitle, emptyHint])
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 6
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        dropArea.addSubview(emptyState)

        addButton = NSButton(title: L("添加图片…"), target: self, action: #selector(addTapped))
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "o"
        addButton.keyEquivalentModifierMask = .command
        addButton.toolTip = L("添加图片…") + " ⌘O"
        removeButton = NSButton(title: L("移除所选"), target: self, action: #selector(removeSelectedTapped))
        removeButton.bezelStyle = .rounded
        removeButton.toolTip = L("移除所选") + " ⌫"
        undoButton = NSButton(title: L("撤销"), target: self, action: #selector(undoTapped))
        undoButton.bezelStyle = .rounded
        undoButton.toolTip = L("撤销 ⌘Z")

        formatPopup = NSPopUpButton()
        formatPopup.addItem(withTitle: L("保留原格式"))
        for item in formats { formatPopup.addItem(withTitle: item.title) }
        formatPopup.selectItem(at: 0)
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        formatPopup.setAccessibilityLabel(L("输出格式"))
        let formatLabel = NSTextField(labelWithString: L("输出格式"))

        qualitySlider = NSSlider(value: 90, minValue: 0, maxValue: 100, target: self, action: #selector(qualityChanged))
        qualitySlider.identifier = .init("conversionQuality")
        qualitySlider.controlSize = .small
        qualitySlider.isContinuous = true
        qualitySlider.setAccessibilityLabel(L("质量"))
        qualitySlider.toolTip = L("质量越低，压缩越强。图片尺寸保持不变。")
        qualityLabel = NSTextField(labelWithString: "90%")
        qualityLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let qualityTitleLabel = NSTextField(labelWithString: L("质量"))
        preserveQualityButton = NSButton(checkboxWithTitle: L("保留画质"), target: self, action: #selector(compressionChanged))
        preserveQualityButton.identifier = .init("conversionNoCompression")
        preserveQualityButton.toolTip = L("不主动降低画质。有损格式使用最高质量，WebP 使用无损编码。")

        hintLabel = Self.secondaryLabel()
        contextLabel = Self.secondaryLabel()
        contextLabel.identifier = .init("conversionContext")
        estimateLabel = Self.secondaryLabel()
        estimateLabel.identifier = .init("conversionEstimateSummary")
        estimateLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)

        convertButton = NSButton(title: L("压缩图片"), target: self, action: #selector(convertTapped))
        convertButton.bezelStyle = .rounded
        convertButton.bezelColor = .controlAccentColor
        convertButton.keyEquivalentModifierMask = []
        revealButton = NSButton(title: L("在 Finder 中显示"), target: self, action: #selector(revealOutputs))
        revealButton.bezelStyle = .rounded

        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isHidden = true

        let bar = NSVisualEffectView()
        bar.material = .windowBackground
        bar.blendingMode = .withinWindow
        bar.translatesAutoresizingMaskIntoConstraints = false
        let fileRow = NSStackView(views: [addButton, removeButton, undoButton, hintLabel])
        let qualityRow = NSStackView(views: [qualitySlider, qualityLabel, preserveQualityButton])
        let formatGroup = NSStackView(views: [formatLabel, formatPopup])
        let qualityGroup = NSStackView(views: [qualityTitleLabel, qualityRow])
        for group in [formatGroup, qualityGroup] {
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 4
        }
        let settingsRow = NSStackView(views: [formatGroup, qualityGroup])
        let resultRow = NSStackView(views: [progressIndicator, estimateLabel, revealButton, convertButton])
        resultRow.distribution = .fill
        for button in [revealButton, convertButton] {
            button?.setContentHuggingPriority(.required, for: .horizontal)
        }
        let settings = NSStackView(views: [settingsRow, contextLabel, resultRow])
        settings.orientation = .vertical
        settings.alignment = .leading
        settings.spacing = 8
        for row in [fileRow, qualityRow, settingsRow, resultRow] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
        }
        settingsRow.alignment = .top
        settingsRow.setCustomSpacing(20, after: formatGroup)
        fileRow.translatesAutoresizingMaskIntoConstraints = false
        settings.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(settings)
        resultRow.widthAnchor.constraint(equalTo: settings.widthAnchor).isActive = true
        settingsRow.widthAnchor.constraint(lessThanOrEqualTo: settings.widthAnchor).isActive = true
        contextLabel.widthAnchor.constraint(equalTo: settings.widthAnchor).isActive = true

        let container = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        let header = NSVisualEffectView()
        header.material = .windowBackground
        header.blendingMode = .withinWindow
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(fileRow)
        container.addSubview(dropArea)
        container.addSubview(bar)
        container.addSubview(header)
        let preferredSliderWidth = qualitySlider.widthAnchor.constraint(equalToConstant: 150)
        preferredSliderWidth.priority = .init(rawValue: 740)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            header.topAnchor.constraint(equalTo: container.topAnchor),
            fileRow.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            fileRow.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            fileRow.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            fileRow.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4),
            dropArea.topAnchor.constraint(equalTo: header.bottomAnchor),
            dropArea.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dropArea.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dropArea.bottomAnchor.constraint(equalTo: bar.topAnchor),
            scrollView.topAnchor.constraint(equalTo: dropArea.topAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: dropArea.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: dropArea.trailingAnchor, constant: -8),
            scrollView.bottomAnchor.constraint(equalTo: dropArea.bottomAnchor, constant: -4),
            emptyState.centerXAnchor.constraint(equalTo: dropArea.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: dropArea.centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 110),
            settings.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            settings.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
            settings.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            qualitySlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 96),
            preferredSliderWidth,
            qualityLabel.widthAnchor.constraint(equalToConstant: 42),
            formatPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 132),
        ])
        window.contentView = container
        window.initialFirstResponder = addButton
        window.onUndo = { [weak self] redo in self?.applyHistory(redo: redo) ?? false }
        window.onCancel = { [weak self] in self?.cancelConversion() ?? false }
        self.window = window
        window.center()
        Motion.fadeInWindow(window, finalOrigin: window.frame.origin, duration: Motion.fast, makeKey: true)
        refreshUI()
    }

    // MARK: - 数据

    @discardableResult
    private func add(urls: [URL]) -> Bool {
        guard !converting else { return false }
        var knownURLs = Set(items.map(\.url))
        var added: [ConvertItem] = []
        var duplicates = 0
        var unreadable: [String] = []
        for url in urls {
            if knownURLs.contains(url) {
                duplicates += 1
                continue
            }
            guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let type = CGImageSourceGetType(source),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int else {
                unreadable.append(url.lastPathComponent)
                continue
            }
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            added.append(ConvertItem(url: url, pixelWidth: width, pixelHeight: height, fileSize: bytes,
                                     sourceType: type as String, hasMultipleFrames: CGImageSourceGetCount(source) > 1))
            knownURLs.insert(url)
        }
        if !added.isEmpty {
            replaceQueue(with: items + added, selection: selectedURLs, actionName: L("添加图片"))
            if tableView.selectedRowIndexes.isEmpty {
                tableView.selectRowIndexes(IndexSet(integer: items.count - added.count), byExtendingSelection: false)
            }
            window?.makeFirstResponder(tableView)
        }
        var messages = [String(format: L("%d 张图片"), items.count)]
        if duplicates > 0 { messages.append(String(format: L("%d 张已在列表中"), duplicates)) }
        if !unreadable.isEmpty { messages.append(String(format: L("%d 个文件无法读取"), unreadable.count)) }
        if duplicates > 0 || !unreadable.isEmpty {
            hintLabel.stringValue = messages.joined(separator: " · ")
            hintLabel.toolTip = (messages + unreadable).joined(separator: "\n")
        }
        return !added.isEmpty
    }

    private var selectedURLs: Set<URL> {
        Set(tableView.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].url : nil })
    }

    private func replaceQueue(with updated: [ConvertItem], selection: Set<URL>, actionName: String) {
        let previous = items
        let previousSelection = selectedURLs
        let isNewAction = !queueHistory.isUndoing && !queueHistory.isRedoing
        if isNewAction { queueHistory.beginUndoGrouping() }
        queueHistory.registerUndo(withTarget: self) { target in
            target.replaceQueue(with: previous, selection: previousSelection, actionName: actionName)
        }
        queueHistory.setActionName(actionName)
        if isNewAction { queueHistory.endUndoGrouping() }
        items = updated
        lastExport = nil
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(items.indices.filter { selection.contains(items[$0].url) }), byExtendingSelection: false)
        updateQueueSummary()
        refreshUI()
    }

    private func updateQueueSummary() {
        hintLabel.stringValue = items.isEmpty ? "" : String(format: L("%d 张图片"), items.count)
        hintLabel.toolTip = nil
    }

    private func refreshUI() {
        emptyState.isHidden = !items.isEmpty
        scrollView.isHidden = items.isEmpty
        let adjustable = canAdjustQuality
        qualitySlider.isEnabled = adjustable && !preservesQuality && !converting
        qualityLabel.stringValue = adjustable && !preservesQuality ? "\(Int((quality * 100).rounded()))%" : "—"
        preserveQualityButton.state = preservesQuality ? .on : .off
        preserveQualityButton.isEnabled = adjustable && !converting
        formatPopup.isEnabled = !converting
        addButton.isEnabled = !converting
        removeButton.isEnabled = !converting && !tableView.selectedRowIndexes.isEmpty
        undoButton.isEnabled = !converting && queueHistory.canUndo
        convertButton.isEnabled = !items.isEmpty && !isCancelling
        convertButton.keyEquivalent = converting ? "" : "\r"
        revealButton.isHidden = converting || (lastExport?.outputs.isEmpty ?? true)
        progressIndicator.isHidden = !converting
        if converting {
            progressIndicator.startAnimation(nil)
            convertButton.title = isCancelling ? L("正在取消…") : L("取消")
            convertButton.toolTip = L("取消") + " Esc"
            if isCancelling { showStatus(L("正在取消…")) }
            return
        }
        progressIndicator.stopAnimation(nil)
        convertButton.title = actionTitle
        convertButton.toolTip = actionTitle + " ↩"
        updateContext(adjustable: adjustable)
        scheduleEstimates()
    }

    private var changesFormat: Bool {
        guard let format else { return false }
        return items.isEmpty || items.contains { $0.sourceType != format.rawValue }
    }

    private var actionTitle: String {
        if changesFormat { return L("转换图片") }
        return options.quality == nil ? L("复制原始文件") : L("压缩图片")
    }

    private func updateContext(adjustable: Bool) {
        let message: String
        if let format, items.contains(where: { $0.hasMultipleFrames && $0.sourceType != format.rawValue }) {
            message = L("更改格式时，动态图或多页图片仅输出第一帧。")
        } else if !adjustable {
            message = L("当前没有可调节质量的图片。")
        } else if preservesQuality && !changesFormat {
            message = L("保留原格式和画质，直接复制原始文件。")
        } else if preservesQuality, let format, format.supportsQuality {
            message = format == .webp ? L("WebP 将使用无损编码。") : L("将以最高质量编码。")
        } else if format == .png || (format == nil && items.contains { $0.sourceType == ImageOutputFormat.png.rawValue }) {
            message = L("PNG 通过降低颜色精度来缩小文件。")
        } else {
            message = L("新文件保存到设置中的输出目录。")
        }
        contextLabel.stringValue = message
        contextLabel.toolTip = message + "\n" + L("新文件保存到设置中的输出目录。")
    }

    private static func secondaryLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func showStatus(_ message: String, detail: String? = nil) {
        estimateLabel.stringValue = message
        estimateLabel.toolTip = detail.map { message + "\n" + $0 } ?? message
    }

    // MARK: - 编码大小预览

    private func scheduleEstimates() {
        estimateID = UUID()
        let activeURLs = Set(items.map(\.url))
        previewImages = previewImages.filter { activeURLs.contains($0.key) }
        estimatedSizes.removeAll()
        estimateFailures.removeAll()
        guard !items.isEmpty else {
            estimateTask?.cancel()
            estimateWaiting = false
            showStatus(L("添加图片以预览输出大小"))
            return
        }
        guard window?.isVisible == true else { return }
        // 拖动滑块时保留上一帧缩略图避免闪烁，同时将输出大小置为计算中（"…"）避免显示过期数值
        if let col = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == "estimated" }) {
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: 0..<items.count),
                                 columnIndexes: IndexSet(integer: col))
        } else {
            tableView.reloadData()
        }
        if let lastExport {
            showExportResult(lastExport)
        } else {
            showStatus(L("正在计算输出大小…"))
        }
        // Throttle rather than debounce: a continuous drag must not postpone the
        // first encode forever. Read the newest controls when this short wait ends.
        guard !estimateWaiting else { return }
        estimateTask?.cancel()
        estimateWaiting = true
        estimateTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 80_000_000)
                try Task.checkCancellation()
                self.estimateWaiting = false
                let snapshot = self.items
                let settings = self.options
                let id = self.estimateID
                var completedCount = 0
                self.estimateFailures.removeAll()
                for item in snapshot {
                    do {
                        let preview = try await worker.preview(source: item.url, options: settings)
                        guard !Task.isCancelled, self.estimateID == id else { return }
                        self.estimatedSizes[item.url] = preview.byteCount
                        self.previewImages[item.url] = preview.thumbnail.flatMap { NSImage(data: $0) }
                    } catch is CancellationError { return }
                    catch {
                        guard !Task.isCancelled, self.estimateID == id else { return }
                        self.estimateFailures[item.url] = error.localizedDescription
                        self.previewImages[item.url] = nil
                    }
                    completedCount += 1
                    if let row = self.items.firstIndex(where: { $0.url == item.url }) {
                        self.tableView.reloadData(forRowIndexes: IndexSet(integer: row),
                                                  columnIndexes: IndexSet(integersIn: 0..<self.tableView.numberOfColumns))
                    }
                    self.updateEstimateSummary(completed: completedCount, total: snapshot.count)
                }
            } catch { /* A newer slider value or a closed window cancels this preview. */ }
        }
    }

    private func updateEstimateSummary(completed: Int, total: Int) {
        guard lastExport == nil else { return }
        if completed < total {
            showStatus(String(format: L("正在计算输出大小… %d / %d"), completed, total))
            return
        }
        guard estimateFailures.isEmpty else {
            let details = items.compactMap { item in
                estimateFailures[item.url].map { "\(item.url.lastPathComponent): \($0)" }
            }
            showStatus(L("部分图片无法估算，请检查源文件或更换格式"), detail: details.joined(separator: "\n"))
            return
        }
        let original = items.reduce(Int64(0)) { $0 + Int64($1.fileSize) }
        let output = estimatedSizes.values.reduce(Int64(0)) { $0 + Int64($1) }
        var text = String(format: L("预计合计：%@ → %@"), Self.byteString(original), Self.byteString(output))
        if original > 0 {
            let change = ((Double(output) / Double(original) - 1) * 100).rounded()
            if change != 0 {
                text += " · " + String(format: change > 0 ? L("增加 %.0f%%") : L("减少 %.0f%%"), abs(change))
            }
        }
        showStatus(text)
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 转换

    @objc private func convertTapped() {
        guard !cancelConversion(), !items.isEmpty, let directory = OutputDirectoryPicker.ensureDirectory() else { return }
        estimateTask?.cancel()
        estimateWaiting = false
        estimateID = UUID()
        lastExport = nil
        let snapshot = items
        let settings = options
        convertTask = Task { await runConversion(items: snapshot, options: settings, directory: directory) }
        refreshUI()
        showStatus(String(format: L("正在处理 %d / %d…"), 0, snapshot.count))
    }

    @discardableResult
    private func cancelConversion() -> Bool {
        guard let convertTask else { return false }
        if !isCancelling {
            isCancelling = true
            convertTask.cancel()
            refreshUI()
        }
        return true
    }

    private struct ExportResult {
        var outputs: [URL] = []
        var failures: [String] = []
        var cancelled = false
    }

    private func runConversion(items: [ConvertItem], options: ImageConversionOptions, directory: URL) async {
        var result = ExportResult()
        for (index, item) in items.enumerated() {
            if Task.isCancelled { break }
            showStatus(String(format: L("正在处理 %d / %d…"), index + 1, items.count))
            do {
                let output = try await worker.convert(source: item.url, options: options, directory: directory)
                result.outputs.append(output)
            } catch is CancellationError {
                break
            } catch {
                result.failures.append("\(item.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        result.cancelled = Task.isCancelled
        convertTask = nil
        isCancelling = false
        lastExport = result
        showExportResult(result)
        refreshUI()
    }

    private func showExportResult(_ result: ExportResult) {
        var messages: [String] = []
        if result.cancelled { messages.append(L("已取消处理")) }
        if !result.outputs.isEmpty { messages.append(String(format: L("已保存 %d 张图片"), result.outputs.count)) }
        if !result.failures.isEmpty { messages.append(String(format: L("%d 张图片处理失败"), result.failures.count)) }
        showStatus(messages.joined(separator: " · "), detail: result.failures.isEmpty ? nil : result.failures.joined(separator: "\n"))
    }

    @objc private func revealOutputs() {
        guard let outputs = lastExport?.outputs, !outputs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(outputs)
    }

    // MARK: - 交互

    @objc private func addTapped() {
        guard !converting else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.message = L("选择要转换的图片")
        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK { self?.add(urls: panel.urls) }
            }
        } else if panel.runModal() == .OK {
            add(urls: panel.urls)
        }
    }

    @objc private func removeSelectedTapped() {
        guard !converting else { return }
        let indexes = tableView.selectedRowIndexes
        guard !indexes.isEmpty else { return }
        let remaining = items.enumerated().compactMap { indexes.contains($0.offset) ? nil : $0.element }
        let next = min(indexes.first ?? 0, remaining.count - 1)
        let selection: Set<URL> = next >= 0 ? [remaining[next].url] : []
        replaceQueue(with: remaining, selection: selection, actionName: L("移除所选"))
        if remaining.isEmpty { window?.makeFirstResponder(addButton) }
    }

    @objc private func undoTapped() { _ = applyHistory(redo: false) }

    private func applyHistory(redo: Bool) -> Bool {
        guard !converting, redo ? queueHistory.canRedo : queueHistory.canUndo else { return false }
        if redo { queueHistory.redo() } else { queueHistory.undo() }
        undoButton.isEnabled = queueHistory.canUndo
        window?.makeFirstResponder(items.isEmpty ? addButton : tableView)
        return true
    }

    @objc private func formatChanged() {
        guard !converting else { return }
        let index = formatPopup.indexOfSelectedItem
        guard index == 0 || formats.indices.contains(index - 1) else { return }
        format = index == 0 ? nil : formats[index - 1]
        lastExport = nil
        refreshUI()
    }

    @objc private func qualityChanged() {
        guard qualitySlider.isEnabled else { return }
        quality = qualitySlider.doubleValue.rounded() / 100
        lastExport = nil
        refreshUI()
    }

    @objc private func compressionChanged() {
        guard preserveQualityButton.isEnabled else { return }
        preservesQuality = preserveQualityButton.state == .on
        lastExport = nil
        refreshUI()
    }
}

// MARK: - 列表数据源

extension ImageConvertToolController: NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        estimateTask?.cancel()
        estimateWaiting = false
        estimateID = UUID()
        cancelConversion()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton?.isEnabled = !converting && !(tableView?.selectedRowIndexes.isEmpty ?? true)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count else { return nil }
        let item = items[row]
        let identifier = tableColumn?.identifier ?? .init("name")
        if identifier.rawValue == "preview" {
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyUpOrDown
            view.image = previewImages[item.url]
            view.toolTip = L("当前设置的实际输出预览")
            return view
        }
        let cell = NSTextField(labelWithString: "")
        cell.lineBreakMode = .byTruncatingMiddle
        cell.font = .systemFont(ofSize: 12)
        switch identifier.rawValue {
        case "name":
            cell.stringValue = item.url.lastPathComponent
        case "size":
            cell.stringValue = "\(item.pixelWidth) × \(item.pixelHeight)"
            cell.textColor = .secondaryLabelColor
        case "estimated":
            if let size = estimatedSizes[item.url] {
                cell.stringValue = Self.byteString(Int64(size))
            } else {
                cell.stringValue = estimateFailures[item.url] == nil ? "…" : L("无法估算")
                cell.toolTip = estimateFailures[item.url]
            }
            cell.textColor = .secondaryLabelColor
        default:
            cell.stringValue = Self.byteString(Int64(item.fileSize))
            cell.textColor = .secondaryLabelColor
        }
        return cell
    }
}

private final class ImageConvertWindow: NSWindow {
    var onUndo: ((Bool) -> Bool)?
    var onCancel: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if event.charactersIgnoringModifiers?.lowercased() == "z",
           modifiers == .command || modifiers == [.command, .shift],
           onUndo?(modifiers.contains(.shift)) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if onCancel?() != true { super.cancelOperation(sender) }
    }
}

private final class ImageConvertTableView: NSTableView {
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty, let key = event.charactersIgnoringModifiers, key == "\u{7f}" || key == "\u{f728}" {
            onDelete?()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 接收拖入图片文件的容器
final class ImageConvertDropView: NSView {
    var onDrop: (([URL]) -> Bool)?
    private var isDragTargeted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isDragTargeted else { return }
        SettingsAppearance.accent.withAlphaComponent(0.08).setFill()
        bounds.fill()
        SettingsAppearance.accent.setStroke()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 8, yRadius: 8)
        path.lineWidth = 2
        path.stroke()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepts = sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        isDragTargeted = accepts
        return accepts ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragTargeted = false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        isDragTargeted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragTargeted = false
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                               options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        return onDrop?(urls) ?? false
    }
}

private struct ConvertItem: Sendable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let fileSize: Int
    let sourceType: String
    let hasMultipleFrames: Bool

    func canAdjustQuality(for format: ImageOutputFormat?) -> Bool {
        if hasMultipleFrames && (format == nil || format?.rawValue == sourceType) { return false }
        return (format ?? ImageOutputFormat(rawValue: sourceType))?.supportsCompressionQuality ?? false
    }
}
