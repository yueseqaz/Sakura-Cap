import Foundation
import ScreenCaptureKit
import CoreGraphics
import CoreVideo

/// 由设置 + 当前可采集内容，生成一或多个 StreamSpec：
/// 单屏 / 全部屏幕并行 / 自定义区域（不跨屏）。
///
/// 坐标与缩放约定（画质专项）：
/// - 输出缓冲尺寸一律以「物理像素」表达；点→像素换算统一走
///   DisplayPixelMetrics（CGDisplayMode.pixelWidth，唯一可靠的像素来源）
/// - 区域录制把裁剪交给 SCK 的 sourceRect（点单位，屏本地左上原点），
///   与 ScreenshotController 的区域截图同一套约定，不再整屏采集后逐帧裁剪
/// - 每路流独立换算，多屏混合 DPI 互不影响
/// - 输出分辨率 = 捕获分辨率，1:1 无中间缩放；宽高强制偶数（4:2:0 编码要求）
@MainActor
enum StreamPlanner {
    static func buildSpecs(settings: AppSettings, catalog: DisplayCatalog,
                           automation: AutomationRecordingConfiguration? = nil,
                           outputFormat: RecordingOutputFormat = .video) throws -> [StreamSpec] {
        guard let directory = automation?.outputDirectory ?? settings.outputDirectory else { throw RecordingError.noOutputDirectory }
        let stamp = FileName.base(pattern: automation?.fileNamePattern)
        let format: RecordingOutputFormat = automation == nil ? outputFormat : .video
        let systemAudio = format == .gif ? false : (automation?.systemAudio ?? settings.recordSystemAudio)
        let resolution = automation?.outputResolution ?? settings.outputResolution
        var specs: [StreamSpec] = []
        var window: (filter: SCContentFilter, name: String)?
        let target = automation?.target
        if case .window(let filter, let name, _) = target {
            window = (filter, name)
        } else if automation == nil, #available(macOS 14.0, *), let pending = WindowCaptureStore.shared.consume() {
            window = (pending.filter, pending.name)
        }

        if #available(macOS 14.0, *), let pending = window {
            let filter = pending.filter
            let scale = CGFloat(filter.pointPixelScale)
            let (w, h) = evenDimensions(Int((filter.contentRect.width * scale).rounded()),
                                        Int((filter.contentRect.height * scale).rounded()))
            let urls = outputURLs(in: directory, stamp: stamp, suffix: " - \(pending.name)", format: format)
            specs.append(StreamSpec(displayID: nil,
                                    filter: filter,
                                    config: baseConfig(settings: settings, automation: automation, width: w, height: h, source: .zero,
                                                       capturesAudio: systemAudio),
                                    fileURL: urls.output,
                                    pixelWidth: w,
                                    pixelHeight: h,
                                    cropRect: nil,
                                    capturesSystemAudio: systemAudio,
                                    displayName: pending.name,
                                    captureBounds: filter.contentRect,
                                    recordingFormat: format,
                                    temporaryCaptureURL: urls.capture))
            return specs
        }

        let mode: CaptureMode
        let region: RegionSelection?
        let chosen: [DisplayInfo]
        switch target {
        case .window:
            throw RecordingError.noSpecs
        case .display(let id):
            guard let info = catalog.displays.first(where: { $0.id == id }), CGDisplayIsActive(id) != 0 else {
                throw RecordingError.displayMissing
            }
            mode = .display
            chosen = [info]
            region = nil
        case .allDisplays:
            mode = .display
            chosen = catalog.displays
            region = nil
        case .region(let id, let rect):
            guard let info = catalog.displays.first(where: { $0.id == id }), CGDisplayIsActive(id) != 0 else {
                throw RecordingError.displayMissing
            }
            // Revalidate against the latest display geometry before planning a crop.
            guard rect.maxX <= info.widthPt, rect.maxY <= info.heightPt else { throw RecordingError.noRegion }
            region = RegionSelection(displayID: id, sckRect: rect,
                                     pixelWidth: Int((rect.width * info.scaleFactor).rounded()),
                                     pixelHeight: Int((rect.height * info.scaleFactor).rounded()))
            mode = .region
            chosen = []
        case nil:
            mode = settings.captureMode
            region = settings.lastRegion
            if settings.allDisplaysParallel {
                chosen = catalog.displays
            } else if let info = catalog.displays.first(where: { $0.id == settings.selectedDisplayID }) ?? catalog.displays.first {
                chosen = [info]
            } else {
                chosen = []
            }
        }

        switch mode {
        case .display:
            guard !chosen.isEmpty else { throw RecordingError.noDisplays }
            for info in chosen {
                guard let display = catalog.scDisplay(for: info.id), automation == nil || CGDisplayIsActive(info.id) != 0 else {
                    if automation != nil { throw RecordingError.displayMissing }
                    continue
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                // DisplayCatalog.widthPx/heightPx 来自 CGDisplayMode 的真实像素。
                // 千万不要用 SCDisplay.width/height：现代 macOS 上它返回逻辑点，
                // 按 1x 采集会让 Retina 录屏整体发糊。
                let native = evenDimensions(info.widthPx, info.heightPx)
                // 输出分辨率：需要缩小就直接让 SCK 输出目标尺寸（原生采样、无中间缩放）
                let (w, h) = outputSize(native, resolution: resolution)
                // 全屏过滤器已经限定了显示器范围；不传 sourceRect，避免不同 macOS 版本
                // 对 sourceRect 单位（pt/px）解释不一致，导致 Retina 画面被二次缩放。
                let source = CGRect.zero
                // 并行模式下系统音频只写进主屏文件，避免 N 份重复音轨
                let capturesAudio = systemAudio && (chosen.count == 1 || info.isMain)
                let suffix = chosen.count > 1 ? " - \(FileName.sanitize(info.name))" : ""
                let urls = outputURLs(in: directory, stamp: stamp, suffix: suffix, format: format,
                                      excluding: Set(specs.map(\.fileURL)))
                specs.append(StreamSpec(displayID: info.id,
                                        filter: filter,
                                        config: baseConfig(settings: settings, automation: automation, width: w, height: h, source: source,
                                                           capturesAudio: capturesAudio),
                                        fileURL: urls.output,
                                        pixelWidth: w,
                                        pixelHeight: h,
                                        cropRect: nil,
                                        capturesSystemAudio: capturesAudio,
                                        displayName: info.name,
                                        captureBounds: CGDisplayBounds(info.id),
                                        recordingFormat: format,
                                        temporaryCaptureURL: urls.capture))
            }
        case .region:
            guard let region else { throw RecordingError.noRegion }
            guard let info = catalog.displays.first(where: { $0.id == region.displayID }),
                  let display = catalog.scDisplay(for: region.displayID) else {
                throw RecordingError.displayMissing
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            // 区域：SCK 的 sourceRect 在 Retina 上会按逻辑点采样再放大到区域像素，
            // 导致区域录制发糊；这里改为整屏原生像素采集，再在 StreamSession 按像素裁剪。
            let (scaleX, scaleY) = DisplayPixelMetrics.scale(region.displayID)
            let native = evenDimensions(Int((region.sckRect.width * scaleX).rounded()),
                                        Int((region.sckRect.height * scaleY).rounded()))
            let crop = CGRect(x: region.sckRect.minX * scaleX,
                              y: region.sckRect.minY * scaleY,
                              width: CGFloat(native.0),
                              height: CGFloat(native.1))
            let (w, h) = outputSize(native, resolution: resolution)
            let (fullWidth, fullHeight) = evenDimensions(info.widthPx, info.heightPx)
            // sckRect 是该屏本地（左上原点）坐标，映射全局点击位置时补上显示器原点
            let displayOrigin = CGDisplayBounds(region.displayID).origin
            let regionBounds = CGRect(origin: CGPoint(x: displayOrigin.x + region.sckRect.minX,
                                                      y: displayOrigin.y + region.sckRect.minY),
                                      size: region.sckRect.size)
            let urls = outputURLs(in: directory, stamp: stamp, suffix: L(" - 区域"), format: format)
            specs.append(StreamSpec(displayID: region.displayID,
                                    filter: filter,
                                    config: baseConfig(settings: settings, automation: automation,
                                                       width: fullWidth, height: fullHeight, source: .zero,
                                                       capturesAudio: systemAudio),
                                    fileURL: urls.output,
                                    pixelWidth: w,
                                    pixelHeight: h,
                                    cropRect: crop,
                                    capturesSystemAudio: systemAudio,
                                    displayName: "区域",
                                    captureBounds: regionBounds,
                                    recordingFormat: format,
                                    temporaryCaptureURL: urls.capture))
        }

        guard !specs.isEmpty else { throw RecordingError.noSpecs }
        return specs
    }

    /// 4:2:0 编码要求宽高为偶数
    private static func evenDimensions(_ w: Int, _ h: Int) -> (Int, Int) {
        (max(2, w & ~1), max(2, h & ~1))
    }

    /// 按输出分辨率等比缩小（不放大）：结果落在档位的包围盒内，尺寸取偶。
    private static func outputSize(_ size: (Int, Int), resolution: OutputResolution) -> (Int, Int) {
        let (w, h) = evenDimensions(size.0, size.1)
        guard let box = resolution.box else { return (w, h) }
        let factor = min(1.0, Double(box.width) / Double(w), Double(box.height) / Double(h))
        guard factor < 1.0 else { return (w, h) }
        return evenDimensions(Int((Double(w) * factor).rounded()), Int((Double(h) * factor).rounded()))
    }

    private static func baseConfig(settings: AppSettings, automation: AutomationRecordingConfiguration?, width: Int, height: Int, source: CGRect,
                                   capturesAudio: Bool) -> SCStreamConfiguration {
        var config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.sourceRect = source
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, (automation?.fps ?? settings.fps).rawValue)))
        config.queueDepth = 6
        config.showsCursor = automation?.showCursor ?? settings.showCursor
        config.capturesAudio = capturesAudio
        // 不把本进程（提示音等）的声音采集进去；其他 App 的系统声音不受影响
        config.excludesCurrentProcessAudio = true
        if #available(macOS 14.0, *) {
            // BGRA 全范围 RGB 直采；实测不显式指定色彩空间会录出全黑
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = (automation?.colorSpace ?? settings.colorSpace) == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
            // 关键：默认 .automatic 会按「逻辑点」分辨率采样再放大到 width/height，
            // Retina 下必然模糊。.best 让 SCK 以显示器原生像素分辨率采样。
            config.captureResolution = .best
        }
        return config
    }

    private static func outputURLs(in directory: URL, stamp: String, suffix: String,
                                   format: RecordingOutputFormat,
                                   excluding: Set<URL> = []) -> (output: URL, capture: URL?) {
        let base = "\(stamp)\(FileName.sanitize(suffix))"
        let preferred = directory.appendingPathComponent("\(base).\(format.fileExtension)")
        let output = FileName.availableURL(for: preferred, excluding: excluding)
        guard format == .gif else { return (output, nil) }
        // GIF 先由现有采集管线写入隐藏的临时 MP4，停止后再逐帧取帧编码为 GIF。
        let temporary = directory.appendingPathComponent(".sakuracap-gif-\(UUID().uuidString).mp4")
        return (output, temporary)
    }
}
