// [INPUT]: 依赖AVPlayerView、标注画布与 LucideImage。
// [OUTPUT]: 提供媒体预览桥接与特效、标注工具栏。
// [POS]: 工作台预览组件，连接播放器和画布编辑。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVKit
import SwiftUI

/// AppKit 的 AVPlayerView（SwiftUI 的 VideoPlayer 在 CLT 构建下会崩）
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var prepareForFullscreen: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(prepareForFullscreen: prepareForFullscreen) }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = player
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        context.coordinator.prepareForFullscreen = prepareForFullscreen
        if nsView.player !== player { nsView.player = player }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: Coordinator) {
        nsView.delegate = nil
        coordinator.restoreEditorWindow()
    }

    final class Coordinator: NSObject, AVPlayerViewDelegate {
        var prepareForFullscreen: () -> Void
        private weak var editorWindow: NSWindow?
        private var savedPresentation: (level: NSWindow.Level, behavior: NSWindow.CollectionBehavior, visible: Bool)?

        init(prepareForFullscreen: @escaping () -> Void) {
            self.prepareForFullscreen = prepareForFullscreen
        }

        func playerViewWillEnterFullScreen(_ playerView: AVPlayerView) {
            guard savedPresentation == nil, let window = playerView.window else { return }
            prepareForFullscreen()
            editorWindow = window
            savedPresentation = (window.level, window.collectionBehavior, window.isVisible)
            // AVKit creates its own fullscreen window. A floating auxiliary editor
            // would follow it into that Space and cover the movie.
            window.level = .normal
            MainActor.assumeIsolated { WindowPresentation.setFullScreen(true, for: window) }
            window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        }

        func playerViewDidEnterFullScreen(_ playerView: AVPlayerView) {
            editorWindow?.orderOut(nil)
        }

        func playerView(_ playerView: AVPlayerView,
                        restoreUserInterfaceForFullScreenExitWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            guard let window = editorWindow else { completionHandler(false); return }
            if savedPresentation?.visible == true { window.makeKeyAndOrderFront(nil) }
            completionHandler(true)
        }

        func playerViewDidExitFullScreen(_ playerView: AVPlayerView) {
            restoreEditorWindow(show: true)
        }

        func restoreEditorWindow(show: Bool = false) {
            if let window = editorWindow, let saved = savedPresentation {
                window.collectionBehavior = saved.behavior
                window.level = saved.level
                MainActor.assumeIsolated { WindowPresentation.setFullScreen(false, for: window) }
                if show && saved.visible { window.makeKeyAndOrderFront(nil) }
            }
            savedPresentation = nil
            editorWindow = nil
        }
    }
}

// MARK: - 聚焦自由框选编辑（NSView：拖拽画框 / 移动 / 四角缩放）

/// 像框选录屏区域一样，直接在画面上拖出聚焦范围。
final class FocusRectEditorView: NSView {
    var videoAspect: CGFloat = 16 / 9
    var normalizedRect: CGRect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    var onChange: ((CGRect) -> Void)?
    var onBeginEdit: (() -> Void)?
    var onDone: (() -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private enum Mode { case none, move, resize(corner: Int), draw }
    private var mode: Mode = .none
    private var dragStartRect = CGRect.zero
    private var dragStartPoint = CGPoint.zero
    private let handleSize: CGFloat = 11
    private lazy var doneButton: NSButton = {
        let button = NSButton(title: L("完成聚焦"), target: self, action: #selector(doneTapped))
        button.bezelStyle = .recessed
        button.controlSize = .regular
        button.keyEquivalent = "\r"
        return button
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(doneButton)
    }

    required init?(coder: NSCoder) {
        fatalError("unsupported")
    }

    override func layout() {
        super.layout()
        doneButton.sizeToFit()
        doneButton.frame.origin = CGPoint(x: bounds.maxX - doneButton.frame.width - 12, y: 12)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let v = videoRect
        let rect = viewRect(for: normalizedRect)
        addCursorRect(v.intersection(bounds), cursor: .crosshair)
        addCursorRect(rect.intersection(bounds), cursor: .openHand)
        for corner in corners(of: rect) {
            let cornerRect = NSRect(x: corner.x - handleSize / 2, y: corner.y - handleSize / 2,
                                    width: handleSize, height: handleSize).intersection(bounds)
            if !cornerRect.isNull && !cornerRect.isEmpty {
                addCursorRect(cornerRect, cursor: .crosshair)
            }
        }
    }

    private var videoRect: CGRect {
        let aspect = max(0.1, videoAspect)
        var size = bounds.size
        if size.width / aspect <= size.height {
            size.height = size.width / aspect
        } else {
            size.width = size.height * aspect
        }
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    private func viewRect(for normalized: CGRect) -> CGRect {
        let v = videoRect
        return CGRect(x: v.minX + normalized.minX * v.width,
                      y: v.minY + normalized.minY * v.height,
                      width: normalized.width * v.width,
                      height: normalized.height * v.height)
    }

    private func normalizedRect(forView view: CGRect) -> CGRect {
        let v = videoRect
        guard v.width > 1, v.height > 1 else { return normalizedRect }
        return CGRect(x: (view.minX - v.minX) / v.width,
                      y: (view.minY - v.minY) / v.height,
                      width: view.width / v.width,
                      height: view.height / v.height)
    }

    private func corners(of rect: CGRect) -> [CGPoint] {
        [rect.origin, CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
    }

    // MARK: 鼠标

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let rect = viewRect(for: normalizedRect)
        let corners = corners(of: rect)
        if let index = corners.firstIndex(where: { abs(p.x - $0.x) <= handleSize && abs(p.y - $0.y) <= handleSize }) {
            mode = .resize(corner: index)
        } else if rect.contains(p) {
            mode = .move
        } else if videoRect.contains(p) {
            mode = .draw
        } else {
            mode = .none
            return
        }
        dragStartRect = normalizedRect
        dragStartPoint = p
        onBeginEdit?()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let v = videoRect
        // 钳制在画面内
        let clamped = CGPoint(x: max(v.minX, min(v.maxX, p.x)), y: max(v.minY, min(v.maxY, p.y)))
        let normalized = CGPoint(x: (clamped.x - v.minX) / max(v.width, 1),
                                 y: (clamped.y - v.minY) / max(v.height, 1))
        switch mode {
        case .move:
            let dx = (p.x - dragStartPoint.x) / max(v.width, 1)
            let dy = (p.y - dragStartPoint.y) / max(v.height, 1)
            var r = dragStartRect
            r.origin.x = max(0, min(1 - r.width, dragStartRect.minX + dx))
            r.origin.y = max(0, min(1 - r.height, dragStartRect.minY + dy))
            onChange?(r)
        case .resize(let corner):
            let anchor: CGPoint
            switch corner {
            case 0: anchor = CGPoint(x: dragStartRect.maxX, y: dragStartRect.maxY)      // 左上角手柄 → 右下锚点
            case 1: anchor = CGPoint(x: dragStartRect.minX, y: dragStartRect.maxY)
            case 2: anchor = CGPoint(x: dragStartRect.maxX, y: dragStartRect.minY)
            default: anchor = CGPoint(x: dragStartRect.minX, y: dragStartRect.minY)
            }
            var r = CGRect(x: min(anchor.x, normalized.x), y: min(anchor.y, normalized.y),
                           width: abs(normalized.x - anchor.x), height: abs(normalized.y - anchor.y))
            // 最小边长钳制（保持锚点）
            if r.width < WorkbenchFocus.minSide {
                r.size.width = WorkbenchFocus.minSide
                r.origin.x = corner == 0 || corner == 2 ? anchor.x - WorkbenchFocus.minSide : anchor.x
            }
            if r.height < WorkbenchFocus.minSide {
                r.size.height = WorkbenchFocus.minSide
                r.origin.y = corner == 0 || corner == 1 ? anchor.y - WorkbenchFocus.minSide : anchor.y
            }
            onChange?(r)
        case .draw:
            var r = CGRect(x: min(dragStartPoint.x, clamped.x), y: min(dragStartPoint.y, clamped.y),
                           width: abs(clamped.x - dragStartPoint.x), height: abs(clamped.y - dragStartPoint.y))
            r = normalizedRect(forView: r.intersection(videoRect))
            if r.width >= WorkbenchFocus.minSide * 0.5, r.height >= WorkbenchFocus.minSide * 0.5 {
                onChange?(r)
            }
        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) { mode = .none }

    @objc private func doneTapped() { onDone?() }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        let rect = viewRect(for: normalizedRect)
        // 聚焦框外明显压暗、框内轻微压暗，突出框住的内容
        let hole = NSBezierPath(rect: bounds)
        hole.append(NSBezierPath(rect: rect))
        hole.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.35).setFill()
        hole.fill()
        NSColor.black.withAlphaComponent(0.10).setFill()
        rect.fill()

        let border = NSBezierPath(rect: rect)
        border.lineWidth = 2
        NSColor.white.setStroke()
        border.stroke()

        for corner in corners(of: rect) {
            let handle = NSRect(x: corner.x - handleSize / 2, y: corner.y - handleSize / 2,
                                width: handleSize, height: handleSize)
            let handlePath = NSBezierPath(rect: handle)
            NSColor.white.setFill()
            handlePath.fill()
            NSColor.black.withAlphaComponent(0.35).setStroke()
            handlePath.lineWidth = 1
            handlePath.stroke()
        }
    }
}

/// SwiftUI 桥接（值字段驱动刷新，见 WorkbenchTimeline 的说明）
struct FocusRectEditor: NSViewRepresentable {
    let rect: CGRect
    let videoAspect: CGFloat
    var onBeginEdit: (() -> Void)? = nil
    let onChange: (CGRect) -> Void
    let onDone: () -> Void

    func makeNSView(context: Context) -> FocusRectEditorView {
        let view = FocusRectEditorView()
        view.normalizedRect = rect
        view.videoAspect = videoAspect
        view.onBeginEdit = onBeginEdit
        view.onChange = onChange
        view.onDone = onDone
        return view
    }

    func updateNSView(_ view: FocusRectEditorView, context: Context) {
        if view.normalizedRect != rect { view.normalizedRect = rect }
        view.videoAspect = videoAspect
        view.onBeginEdit = onBeginEdit
        view.onChange = onChange
        view.onDone = onDone
        view.needsDisplay = true
        view.window?.invalidateCursorRects(for: view)
    }
}

/// 标注编辑时悬浮在预览画面下方的工具栏：工具 / 颜色粗细 / 马赛克样式 / 撤回 / 完成
struct AnnotationFloatingToolbar: View {
    @ObservedObject var model: WorkbenchViewModel

    private var annotationTools: [AnnotationTool] {
        AnnotationTool.toolbarCases.filter { $0 != .crop && $0 != .magnifier }
    }

    private var activeShapeTool: AnnotationTool {
        model.annotationCanvas.selectedAnnotation?.tool ?? model.annotationTool
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(annotationTools) { tool in
                    Button { model.annotationTool = tool } label: {
                        LucideImage(tool.icon).frame(width: 22, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .tint(model.annotationTool == tool ? SettingsAppearance.color(SettingsAppearance.accent) : nil)
                    .help(tool.label)
                    .accessibilityLabel(tool.label)
                }
                if activeShapeTool == .rectangle || activeShapeTool == .ellipse {
                    Picker("", selection: Binding(
                        get: { model.annotationCanvas.selectedAnnotation?.isFilled ?? model.annotationShapeFilled },
                        set: { model.annotationShapeFilled = $0 }
                    )) {
                        LucideImage(activeShapeTool == .ellipse ? .circle : .rectangleHorizontal)
                            .accessibilityHidden(false)
                            .accessibilityLabel(L(activeShapeTool == .ellipse ? "空心椭圆" : "空心矩形"))
                            .tag(false as Bool)
                        LucideImage(activeShapeTool == .ellipse ? .circleFilled : .rectangleHorizontalFilled)
                            .accessibilityHidden(false)
                            .accessibilityLabel(L(activeShapeTool == .ellipse ? "实心椭圆" : "实心矩形"))
                            .tag(true as Bool)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 72)
                    .help(L(activeShapeTool == .ellipse ? "椭圆填充" : "矩形填充"))
                }
                Divider().frame(height: 18)
                Button(L("撤回")) { model.annotationCanvas.undo() }
                    .buttonStyle(.bordered)
                    .disabled(!model.annotationCanvas.canUndo)
                Button(L("删除选中")) { model.annotationCanvas.deleteSelected() }
                    .buttonStyle(.bordered)
                    .disabled(model.annotationCanvas.selectedAnnotation == nil)
                Button(L("清空")) { model.annotationCanvas.clearAll() }
                    .buttonStyle(.bordered)
                    .disabled(model.annotationCanvas.annotations.isEmpty)
                Divider().frame(height: 18)
                Button { model.annotationCanvas.zoomOut() } label: {
                    LucideImage(.zoomOut)
                }
                .buttonStyle(.bordered)
                .help(L("缩小"))
                .accessibilityLabel(L("缩小"))
                Text("\(Int((model.annotationCanvas.zoom * 100).rounded()))%")
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 44)
                Button { model.annotationCanvas.zoomIn() } label: {
                    LucideImage(.zoomIn)
                }
                .buttonStyle(.bordered)
                .help(L("放大"))
                .accessibilityLabel(L("放大"))
                Button { model.annotationCanvas.resetZoom() } label: {
                    LucideImage(.maximize)
                }
                .buttonStyle(.bordered)
                .help(L("适应"))
                .accessibilityLabel(L("适应"))
                Divider().frame(height: 18)
                Button(L("完成标注")) { model.finishAnnotationSelection(commit: true) }
                    .buttonStyle(.borderedProminent)
            }
            HStack(spacing: 10) {
                if model.annotationTool == .mosaic {
                    Text(L("马赛克样式")).font(SettingsAppearance.detailFont)
                    Picker(L("马赛克样式"), selection: $model.annotationMosaicStyle) {
                        ForEach(MosaicStyle.allCases) { style in Text(style.label).tag(style) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                    Text(L("程度")).font(SettingsAppearance.detailFont)
                    Slider(value: Binding(get: { Double(model.annotationMosaicStrength) },
                                          set: { model.annotationMosaicStrength = CGFloat($0) }), in: 1...10)
                        .frame(width: 90)
                } else {
                    Text(L("颜色")).font(SettingsAppearance.detailFont)
                    ForEach([NSColor.systemRed, .systemYellow, .systemBlue, .systemGreen, .white], id: \.self) { color in
                        Button { model.annotationColor = color } label: {
                            Circle().fill(Color(nsColor: color))
                                .frame(width: 14, height: 14)
                                .padding(3)
                                .overlay(Circle().stroke(model.annotationColor == color ? Color.accentColor : .clear, lineWidth: 2))
                        }.buttonStyle(.plain)
                    }
                    ColorPicker("", selection: Binding(
                        get: { Color(nsColor: model.annotationColor) },
                        set: { model.annotationColor = NSColor($0) }
                    ))
                    .labelsHidden()
                    .frame(width: 24)
                    if model.annotationTool == .text || model.annotationCanvas.selectedAnnotation?.tool == .text {
                        Text(L("字号")).font(SettingsAppearance.detailFont)
                        Picker(L("字号"), selection: Binding(
                            get: { Int(model.annotationCanvas.currentTextFontSize.rounded()) },
                            set: { model.annotationFontSize = CGFloat($0) }
                        )) {
                            ForEach(AnnotationCanvas.textFontSizes, id: \.self) { size in
                                Text("\(Int(size))").tag(Int(size))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    } else {
                        Text(L("粗细")).font(SettingsAppearance.detailFont)
                        Slider(value: Binding(get: { Double(model.annotationLineWidth) },
                                              set: { model.annotationLineWidth = CGFloat($0) }), in: 1...20)
                            .frame(width: 90)
                    }
                }
            }
            .font(SettingsAppearance.detailFont)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// SwiftUI bridge for the shared screenshot/video annotation canvas.
struct WorkbenchAnnotationCanvasView: NSViewRepresentable {
    let canvas: AnnotationCanvas

    func makeNSView(context: Context) -> AnnotationCanvas { canvas }
    func updateNSView(_ view: AnnotationCanvas, context: Context) {
        view.needsDisplay = true
    }
}
