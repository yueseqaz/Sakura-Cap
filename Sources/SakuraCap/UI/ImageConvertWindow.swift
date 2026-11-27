import AppKit
import ImageIO
import UniformTypeIdentifiers

/// 批量图片格式转换：质量滑块、实际编码大小预览；输出保存在原文件旁边，绝不覆盖。
@MainActor
final class ImageConvertToolController: NSObject {
    static let shared = ImageConvertToolController()

    private var window: NSWindow?
    private var items: [ConvertItem] = []
    private var converting = false

    private let formats = ImageOutputFormat.available
    private let worker = ImageConversionWorker()
    private var estimateTask: Task<Void, Never>?
    private var convertTask: Task<Void, Never>?
    private var estimateWaiting = false
    private var isEstimating = false
    private var estimateID = UUID()
    private var estimatedSizes: [URL: Int] = [:]
    private var previewImages: [URL: NSImage] = [:]
    private var estimateFailures = Set<URL>()
    private var format: ImageOutputFormat?
    private var quality = 0.9
    private var skipsCompression = false

    private var tableView: NSTableView!
    private var emptyLabel: NSTextField!
    private var hintLabel: NSTextField!
    private var qualitySlider: NSSlider!
    private var qualityLabel: NSTextField!
    private var qualityTitleLabel: NSTextField!
    private var convertButton: NSButton!
    private var removeButton: NSButton!
    private var progressIndicator: NSProgressIndicator!
    private var formatPopup: NSPopUpButton!
    private var noCompressionButton: NSButton!
    private var estimateLabel: NSTextField!

    private var options: ImageConversionOptions {
        ImageConversionOptions(format: format, quality: skipsCompression ? nil : quality)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            window.makeKeyAndOrderFront(nil)
            refreshUI()
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("图片格式转换")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 400)
        WindowPresentation.configure(window)
        window.sharingType = .readOnly
        window.delegate = self

        // 列表
        tableView = NSTableView()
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

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .windowBackgroundColor

        let dropArea = ImageConvertDropView(frame: .zero)
        dropArea.onDrop = { [weak self] urls in self?.add(urls: urls) }
        dropArea.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        dropArea.addSubview(scroll)

        emptyLabel = NSTextField(labelWithString: L("拖入图片到这里，或点击「添加图片」"))
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        dropArea.addSubview(emptyLabel)

        // 顶栏
        let addButton = NSButton(title: L("添加图片…"), target: self, action: #selector(addTapped))
        addButton.bezelStyle = .rounded
        let removeBtn = NSButton(title: L("移除所选"), target: self, action: #selector(removeSelectedTapped))
        removeBtn.bezelStyle = .rounded
        removeButton = removeBtn

        formatPopup = NSPopUpButton()
        formatPopup.addItem(withTitle: "None")
        for item in formats { formatPopup.addItem(withTitle: item.title) }
        formatPopup.selectItem(at: 0)
        formatPopup.toolTip = L("None：保持每张图片的原始格式，只压缩；若未变小则保留原始数据")
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        let formatLabel = NSTextField(labelWithString: L("输出格式"))

        qualitySlider = NSSlider(value: 90, minValue: 0, maxValue: 100, target: self, action: #selector(qualityChanged))
        qualitySlider.identifier = .init("conversionQuality")
        qualitySlider.controlSize = .small
        qualitySlider.isContinuous = true
        qualityLabel = NSTextField(labelWithString: "90%")
        qualityLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        qualityTitleLabel = NSTextField(labelWithString: L("质量"))
        noCompressionButton = NSButton(checkboxWithTitle: "None", target: self, action: #selector(compressionChanged))
        noCompressionButton.identifier = .init("conversionNoCompression")
        noCompressionButton.toolTip = L("None：不主动降低画质，只转换格式；有损格式使用最高质量，WebP 使用无损编码")
        qualitySlider.toolTip = L("0–100：数值越低压缩越强；PNG/TIFF 通过降低颜色精度压缩，尺寸与透明度保持不变")

        hintLabel = NSTextField(labelWithString: L("拖入图片到这里，或点击「添加图片」"))
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        estimateLabel = NSTextField(labelWithString: L("添加图片以预览输出大小"))
        estimateLabel.identifier = .init("conversionEstimateSummary")
        estimateLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        estimateLabel.textColor = .secondaryLabelColor
        estimateLabel.lineBreakMode = .byTruncatingTail
        estimateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        estimateLabel.translatesAutoresizingMaskIntoConstraints = false

        convertButton = NSButton(title: L("转换"), target: self, action: #selector(convertTapped))
        convertButton.bezelStyle = .rounded
        convertButton.bezelColor = .controlAccentColor
        convertButton.keyEquivalent = "\r"

        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isHidden = true

        let bar = NSVisualEffectView()
        bar.material = .windowBackground
        bar.blendingMode = .withinWindow
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(estimateLabel)
        let fileRow = NSStackView(views: [addButton, removeBtn, hintLabel])
        let qualityRow = NSStackView(views: [qualitySlider, qualityLabel, noCompressionButton])
        qualityRow.spacing = 6
        let formatGroup = NSStackView(views: [formatLabel, formatPopup])
        let qualityGroup = NSStackView(views: [qualityTitleLabel, qualityRow])
        for group in [formatGroup, qualityGroup] {
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 4
        }
        let settingsRow = NSStackView(views: [formatGroup, qualityGroup, NSView(), progressIndicator, convertButton])
        for row in [fileRow, settingsRow] {
            row.orientation = .horizontal
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(row)
        }

        let footnote = NSTextField(labelWithString: L("转换后的图片保存在原文件旁边，不会覆盖已有文件"))
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = .secondaryLabelColor
        footnote.lineBreakMode = .byTruncatingTail
        footnote.toolTip = L("保持原格式时保留动画和多页图片；更改格式时仅转换首帧")
        footnote.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(origin: .zero, size: window.contentLayoutRect.size))
        container.addSubview(dropArea)
        container.addSubview(bar)
        container.addSubview(footnote)
        NSLayoutConstraint.activate([
            dropArea.topAnchor.constraint(equalTo: container.topAnchor),
            dropArea.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dropArea.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dropArea.bottomAnchor.constraint(equalTo: bar.topAnchor),
            scroll.topAnchor.constraint(equalTo: dropArea.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: dropArea.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: dropArea.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: dropArea.bottomAnchor, constant: -8),
            emptyLabel.centerXAnchor.constraint(equalTo: dropArea.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: dropArea.centerYAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: footnote.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 136),
            fileRow.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            fileRow.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            fileRow.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8),
            settingsRow.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            settingsRow.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            settingsRow.bottomAnchor.constraint(equalTo: estimateLabel.topAnchor, constant: -8),
            estimateLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            estimateLabel.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            estimateLabel.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            qualitySlider.widthAnchor.constraint(equalToConstant: 180),
            qualityLabel.widthAnchor.constraint(equalToConstant: 38),
            formatPopup.widthAnchor.constraint(equalToConstant: 120),
            footnote.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            footnote.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            footnote.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])
        window.contentView = container
        self.window = window
        window.center()
        Motion.fadeInWindow(window, finalOrigin: window.frame.origin, duration: Motion.fast, makeKey: true)
        refreshUI()
    }

    // MARK: - 数据

    private func add(urls: [URL]) {
        guard !converting else { return }
        let imageUrls = urls.filter { $0.isFileURL && (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) ?? false) }
        guard !imageUrls.isEmpty else { return }
        for url in imageUrls where !items.contains(where: { $0.url == url }) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int else { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let bytes = (attrs?[.size] as? Int) ?? 0
            items.append(ConvertItem(url: url, pixelWidth: width, pixelHeight: height, fileSize: bytes))
        }
        refreshUI()
    }

    private func refreshUI() {
        tableView?.reloadData()
        emptyLabel?.isHidden = !items.isEmpty
        let adjustable = format?.supportsCompressionQuality ?? true
        qualitySlider.isEnabled = adjustable && !skipsCompression && !converting
        qualityLabel.stringValue = skipsCompression || !adjustable ? "None" : "\(Int((quality * 100).rounded()))%"
        noCompressionButton.isEnabled = !converting
        formatPopup.isEnabled = !converting
        removeButton.isEnabled = !converting && !(tableView?.selectedRowIndexes.isEmpty ?? true)
        convertButton.isEnabled = !items.isEmpty
        convertButton.title = converting ? L("取消") : L("转换")
        convertButton.keyEquivalent = converting ? "" : "\r"
        if converting {
            progressIndicator?.isHidden = false
            progressIndicator?.startAnimation(nil)
        } else {
            progressIndicator?.stopAnimation(nil)
            progressIndicator?.isHidden = true
        }
        if !converting {
            hintLabel.stringValue = items.isEmpty
                ? L("拖入图片到这里，或点击「添加图片」")
                : String(format: L("已添加 %d 张，输出格式 %@"), items.count, format?.title ?? L("原格式"))
            if format == .gif { hintLabel.stringValue += " · " + L("GIF 为静态图片") }
            if !adjustable { hintLabel.stringValue += " · " + L("此格式不支持质量调节") }
            scheduleEstimates()
        }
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
            isEstimating = false
            tableView.reloadData()
            estimateLabel.stringValue = L("添加图片以预览输出大小")
            return
        }
        guard window?.isVisible == true else { return }
        isEstimating = true
        // 拖动滑块时保留上一帧缩略图避免闪烁，同时将输出大小置为计算中（"…"）避免显示过期数值
        if let col = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == "estimated" }) {
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: 0..<items.count),
                                 columnIndexes: IndexSet(integer: col))
        } else {
            tableView.reloadData()
        }
        estimateLabel.stringValue = L("正在计算输出大小…")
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
                        self.estimateFailures.insert(item.url)
                    }
                    completedCount += 1
                    if let row = self.items.firstIndex(where: { $0.url == item.url }) {
                        self.tableView.reloadData(forRowIndexes: IndexSet(integer: row),
                                                  columnIndexes: IndexSet(integersIn: 0..<self.tableView.numberOfColumns))
                    }
                    self.updateEstimateSummary(completed: completedCount, total: snapshot.count)
                }
                self.isEstimating = false
                self.updateEstimateSummary(completed: completedCount, total: snapshot.count)
            } catch { /* A newer slider value or a closed window cancels this preview. */ }
        }
    }

    private func updateEstimateSummary(completed: Int, total: Int) {
        let original = items.reduce(Int64(0)) { $0 + Int64($1.fileSize) }
        let output = estimatedSizes.values.reduce(Int64(0)) { $0 + Int64($1) }
        if completed < total {
            estimateLabel.stringValue = String(format: L("正在计算输出大小… %d / %d"), completed, total)
            return
        }
        guard estimateFailures.isEmpty else {
            estimateLabel.stringValue = L("部分图片无法估算，请检查源文件或更换格式")
            return
        }
        var text = String(format: L("预计合计：%@ → %@"), Self.byteString(original), Self.byteString(output))
        if original > 0 {
            let change = (Double(output) / Double(original) - 1) * 100
            text += " · " + String(format: change > 0 ? L("增加 %.0f%%") : L("减少 %.0f%%"), abs(change))
        }
        estimateLabel.stringValue = text
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - 转换

    @objc private func convertTapped() {
        if converting {
            convertTask?.cancel()
            convertTask = nil
            converting = false
            refreshUI()
            Toast.show(title: L("已取消转换"), detail: nil)
            return
        }
        guard !items.isEmpty else {
            Toast.show(title: L("没有可转换的图片"), detail: nil)
            return
        }
        converting = true
        estimateTask?.cancel()
        estimateWaiting = false
        isEstimating = false
        estimateID = UUID()
        let snapshot = items
        let settings = options
        refreshUI()
        convertTask = Task { await runConversion(items: snapshot, options: settings) }
    }

    private func runConversion(items: [ConvertItem], options: ImageConversionOptions) async {
        let total = items.count
        var outputs: [URL] = []
        var failures = 0
        for (index, item) in items.enumerated() {
            if Task.isCancelled { break }
            await MainActor.run {
                hintLabel.stringValue = String(format: L("转换中 %d / %d…"), index + 1, total)
            }
            do {
                let output = try await worker.convert(source: item.url, options: options)
                outputs.append(output)
            } catch is CancellationError {
                break
            } catch {
                failures += 1
                Log.app.error("图片转换失败 \(item.url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        let cancelled = Task.isCancelled
        await MainActor.run {
            convertTask = nil
            converting = false
            refreshUI()
            guard !cancelled else { return }
            if failures > 0 {
                Toast.showError(title: String(format: L("已转换 %d 张，失败 %d 张"), outputs.count, failures))
            } else {
                Toast.showSuccess(title: String(format: L("已转换 %d 张图片"), outputs.count))
            }
            if !outputs.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(outputs)
            }
        }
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
        items.remove(atOffsets: IndexSet(indexes))
        refreshUI()
    }

    @objc private func formatChanged() {
        guard !converting else { return }
        let index = formatPopup.indexOfSelectedItem
        guard index == 0 || formats.indices.contains(index - 1) else { return }
        format = index == 0 ? nil : formats[index - 1]
        refreshUI()
    }

    @objc private func qualityChanged() {
        guard !converting else { return }
        quality = qualitySlider.doubleValue.rounded() / 100
        qualityLabel.stringValue = "\(Int((quality * 100).rounded()))%"
        scheduleEstimates()
    }

    @objc private func compressionChanged() {
        guard !converting else { return }
        skipsCompression = noCompressionButton.state == .on
        refreshUI()
    }
}

// MARK: - 列表数据源

extension ImageConvertToolController: NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        estimateTask?.cancel()
        convertTask?.cancel()
        convertTask = nil
        converting = false
        estimateWaiting = false
        isEstimating = false
        estimateID = UUID()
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
                cell.stringValue = estimateFailures.contains(item.url) ? L("无法估算") : "…"
            }
            cell.textColor = .secondaryLabelColor
        default:
            cell.stringValue = Self.byteString(Int64(item.fileSize))
            cell.textColor = .secondaryLabelColor
        }
        return cell
    }
}

/// 接收拖入图片文件的容器
final class ImageConvertDropView: NSView {
    var onDrop: (([URL]) -> Void)?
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
        onDrop?(urls)
        return true
    }
}

struct ConvertItem: Sendable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let fileSize: Int
}
