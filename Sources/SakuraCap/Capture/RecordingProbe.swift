// [INPUT]: 依赖 StreamPlanner、StreamSession、DisplayCatalog 与 AppSettings。
// [OUTPUT]: 提供 --record-probe 诊断入口，录制指定秒数并打印首帧亮度。
// [POS]: 录制管线的可重复验证探针，供脚本测量「开头黑屏」回归。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI
import VideoToolbox

/// 录制探针：不经 UI，直接用真实采集管线录 N 秒，再逐帧量输出文件的亮度。
/// 用法：SakuraCap --record-probe <输出目录> <录制秒数> [预热秒数]
enum RecordingProbe {
    static let argument = "--record-probe"
    static let writerArgument = "--writer-probe"

    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: argument), index + 2 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        let seconds = Double(args[index + 2]) ?? 5
        let warmup = index + 3 < args.count ? (Double(args[index + 3]) ?? 3) : 3
        setvbuf(stdout, nil, _IONBF, 0)

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                await record(directory: directory, seconds: seconds, warmup: warmup)
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func record(directory: URL, seconds: Double, warmup: Double) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = AppSettings.shared
        let originalDirectory = settings.outputDirectory
        settings.outputDirectory = directory
        defer { settings.outputDirectory = originalDirectory }

        if !PermissionCenter.screenCaptureGranted() {
            NSApp.activate(ignoringOtherApps: true)
            print("PROBE 需要屏幕录制权限，正在请求系统授权…")
            _ = PermissionCenter.requestScreenCapture()
            guard PermissionCenter.screenCaptureGranted() else {
                PermissionCenter.openScreenCaptureSettings()
                print("PROBE 仍未授权：请在 系统设置 → 隐私与安全性 → 屏幕录制 中勾选 Sakura-Cap 后重新运行")
                return
            }
        }

        do {
            let catalog = DisplayCatalog.shared
            let displays = try await catalog.refresh()
            guard !displays.isEmpty else {
                print("PROBE ERROR: 没有可采集的显示器（可能缺屏幕录制权限）")
                return
            }
            let specs = try StreamPlanner.buildSpecs(settings: settings, catalog: catalog)
            guard let spec = specs.first else {
                print("PROBE ERROR: 没有生成采集计划")
                return
            }
            print("PROBE SPEC \(spec.pixelWidth)x\(spec.pixelHeight) crop=\(String(describing: spec.cropRect)) audio=\(spec.capturesSystemAudio)")

            let session = try StreamSession(spec: spec,
                                            codec: settings.codec.avCodecType,
                                            quality: settings.quality,
                                            frameRate: settings.fps.rawValue,
                                            customBitrateMbps: settings.customBitrateMbps,
                                            systemAudio: spec.capturesSystemAudio,
                                            micAudio: nil)
            try await session.start()
            print("PROBE STREAM STARTED")
            if warmup > 0 {
                try? await Task.sleep(nanoseconds: UInt64(warmup * 1_000_000_000))
            }
            session.armWriter()
            print("PROBE ARMED after \(warmup)s warmup")
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            let counters = (anchor: session.writer.anchorPTS?.seconds ?? -1,
                            first: session.writer.firstAppendedPTS?.seconds ?? -1,
                            notReady: session.writer.droppedNotReady,
                            blank: session.writer.droppedBlank,
                            appended: session.writer.appendedVideos)
            guard let url = await session.finish(discardFiles: false) else {
                print("PROBE ERROR: 没有保存文件（零帧）")
                return
            }
            print(String(format: "PROBE WRITER 锚点=%.4f 首帧写入=%.4f 未就绪丢弃=%d 空白丢弃=%d 写入帧=%d",
                         counters.anchor, counters.first, counters.notReady, counters.blank, counters.appended))
            print("PROBE FILE \(url.path)")
            await analyze(url)
        } catch {
            print("PROBE ERROR: \(error)")
        }
    }

    private static func analyze(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            print("PROBE ANALYZE: 没有视频轨")
            return
        }
        let size = (try? await track.load(.naturalSize)) ?? .zero
        let rate = (try? await track.load(.nominalFrameRate)) ?? 0
        let duration = ((try? await asset.load(.duration))?.seconds) ?? 0
        print("PROBE VIDEO \(Int(size.width))x\(Int(size.height)) fps=\(rate) duration=\(String(format: "%.3f", duration))")
        await reportSync(asset: asset, videoTrack: track)

        // 直接解码前 30 帧：AVAssetImageGenerator 在零容差 + B 帧下会漏帧误报。
        guard let reader = try? AVAssetReader(asset: asset) else { return }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()
        var shown = 0
        while shown < 30, let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let stats = luminance(pixelBuffer)
            print(String(format: "PROBE FRAME t=%.4f mean=%5.1f black=%5.1f%%", pts, stats.mean, stats.black * 100))
            shown += 1
        }
    }

    /// 音视频轨真正开始出内容的时间差（已算入 AAC 预热/编辑列表）。
    /// 音轨为负 = 音频早于画面，就是用户感知的「音画不同步」。
    private static func reportSync(asset: AVAsset, videoTrack: AVAssetTrack) async {
        func playableStart(_ segments: [AVAssetTrackSegment]) -> Double? {
            segments.first { !$0.isEmpty }?.timeMapping.target.start.seconds
        }
        guard let videoStart = playableStart((try? await videoTrack.load(.segments)) ?? []) else { return }
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first,
              let audioStart = playableStart((try? await audioTrack.load(.segments)) ?? []) else { return }
        let delta = (audioStart - videoStart) * 1000
        print(String(format: "PROBE SYNC 视频起=%.4f 音频起=%.4f 偏差=%+.1fms %@",
                     videoStart, audioStart, delta, abs(delta) < 20 ? "通过" : "不同步"))
        await reportComposition(asset: asset)
    }

    /// 复刻工作台的插入方式，确认合成后两条轨仍然对齐（edit list 一旦被摊平，
    /// 文件里被隐藏的起始空档就会暴露成音画不同步，这里就是那道防线）。
    private static func reportComposition(asset: AVAsset) async {
        let seconds = (try? await asset.load(.duration))?.seconds ?? 0
        guard seconds > 0 else { return }
        let comp = AVMutableComposition()
        for media in [AVMediaType.video, .audio] {
            guard let source = try? await asset.loadTracks(withMediaType: media).first else { continue }
            if let track = comp.addMutableTrack(withMediaType: media, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try? track.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600)),
                                           of: source, at: .zero)
            }
        }
        guard let reader = try? AVAssetReader(asset: comp) else { return }
        var outputs: [(AVMediaType, AVAssetReaderTrackOutput)] = []
        for track in comp.tracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            reader.add(output)
            outputs.append((track.mediaType, output))
        }
        reader.startReading()
        var starts: [AVMediaType: Double] = [:]
        for (media, output) in outputs {
            if let sample = output.copyNextSampleBuffer() {
                starts[media] = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            }
        }
        guard let video = starts[.video], let audio = starts[.audio] else { return }
        let delta = (audio - video) * 1000
        print(String(format: "PROBE COMPOSE 合成内 视频起=%.4f 音频起=%.4f 偏差=%+.1fms %@",
                     video, audio, delta, abs(delta) < 20 ? "通过" : "不同步"))
    }

    private static func luminance(_ pixelBuffer: CVPixelBuffer) -> (mean: Double, black: Double) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return (0, 1) }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return (0, 1) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        var sum = 0.0
        var black = 0
        var count = 0
        var y = 0
        while y < height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            var x = 0
            while x < width {
                let luma = 0.114 * Double(row[x * 4]) + 0.587 * Double(row[x * 4 + 1]) + 0.299 * Double(row[x * 4 + 2])
                sum += luma
                if luma < 8 { black += 1 }
                count += 1
                x += 16
            }
            y += 16
        }
        guard count > 0 else { return (0, 1) }
        return (sum / Double(count), Double(black) / Double(count))
    }


    // MARK: - 写入器隔离探针（不依赖屏幕录制权限）

    /// 用合成帧走真实的 FileWriter，验证「首帧是否黑」是否来自编码/写入侧。
    /// 用法：SakuraCap --writer-probe <输出目录> <帧数> [arm 前等待秒数] [宽] [高]
    static func runWriterIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: writerArgument), index + 2 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        let frames = Int(args[index + 2]) ?? 120
        let delay = index + 3 < args.count ? (Double(args[index + 3]) ?? 0) : 0
        let width = index + 4 < args.count ? Int(args[index + 4]) : nil
        let height = index + 5 < args.count ? Int(args[index + 5]) : nil
        setvbuf(stdout, nil, _IONBF, 0)

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                await writerProbe(directory: directory, frames: frames, armDelay: delay,
                                  requestedWidth: width, requestedHeight: height)
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func writerProbe(directory: URL, frames: Int, armDelay: Double,
                                    requestedWidth: Int?, requestedHeight: Int?) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let display = NSScreen.main?.displayID ?? CGMainDisplayID()
        let native = DisplayPixelMetrics.size(display)
        let width = requestedWidth ?? Int(native.width)
        let height = requestedHeight ?? Int(native.height)
        let fps = 30
        let url = directory.appendingPathComponent("writer-probe.mp4")
        try? FileManager.default.removeItem(at: url)

        let writer: FileWriter
        do {
            writer = try FileWriter(fileURL: url, pixelWidth: width, pixelHeight: height,
                                    codec: .h264, quality: .high, frameRate: fps,
                                    customBitrateMbps: 5, audioTracks: [])
        } catch {
            print("PROBE ERROR: writer init \(error)")
            return
        }
        if armDelay > 0 {
            print("PROBE WRITER waiting \(armDelay)s before arm")
            try? await Task.sleep(nanoseconds: UInt64(armDelay * 1_000_000_000))
        }
        writer.arm()
        print("PROBE WRITER armed")

        for index in 0..<frames {
            guard let buffer = syntheticFrame(width: width, height: height, index: index) else { continue }
            writer.appendVideo(buffer)
            try? await Task.sleep(nanoseconds: UInt64(1_000_000_000 / UInt64(fps)))
        }
        guard let saved = await writer.finish(discard: false) else {
            print("PROBE ERROR: 写入器没有产出文件")
            return
        }
        print(String(format: "PROBE WRITER 锚点=%.4f 首帧写入=%.4f 未就绪丢弃=%d 空白丢弃=%d 写入帧=%d",
                     writer.anchorPTS?.seconds ?? -1, writer.firstAppendedPTS?.seconds ?? -1,
                     writer.droppedNotReady, writer.droppedBlank, writer.appendedVideos))
        print("PROBE FILE \(saved.path)")
        await analyze(saved)
    }

    /// 纯色 + 移动色条：既能量亮度，也能看出帧序是否错乱
    private static func syntheticFrame(width: Int, height: Int, index: Int) -> CMSampleBuffer? {
        let fps = 30
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let barStart = (index * 8) % max(1, width)
            for y in 0..<height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    let inBar = x >= barStart && x < barStart + 80
                    let value: UInt8 = inBar ? 240 : 200
                    row[x * 4 + 0] = inBar ? 0 : value
                    row[x * 4 + 1] = inBar ? value : 140
                    row[x * 4 + 2] = inBar ? 40 : 60
                    row[x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                            imageBuffer: pixelBuffer,
                                                            formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(1000 + index), timescale: CMTimeScale(fps)),
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                       imageBuffer: pixelBuffer,
                                                       formatDescription: format,
                                                       sampleTiming: &timing,
                                                       sampleBufferOut: &sampleBuffer) == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: - 区域录制探针（验证 sourceRect 裁切）

    static let regionArgument = "--region-probe"

    static func runRegionIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: regionArgument), index + 2 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        let seconds = Double(args[index + 2]) ?? 4
        setvbuf(stdout, nil, _IONBF, 0)

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                await regionProbe(directory: directory, seconds: seconds)
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func regionProbe(directory: URL, seconds: Double) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard ensureScreenCapture() else { return }

        let settings = AppSettings.shared
        let originalMode = settings.captureMode
        let originalRegion = settings.lastRegion
        let originalDirectory = settings.outputDirectory
        defer {
            settings.captureMode = originalMode
            settings.updateRegion(originalRegion)
            settings.outputDirectory = originalDirectory
        }

        do {
            let catalog = DisplayCatalog.shared
            let displays = try await catalog.refresh()
            guard let main = displays.first(where: { $0.isMain }) ?? displays.first else {
                print("PROBE ERROR: 没有可采集的显示器")
                return
            }
            let screen = NSScreen.screens.first { $0.displayID == main.id }
            let (scaleX, scaleY) = DisplayPixelMetrics.scale(main.id)
            let fullWidth = screen?.frame.width ?? main.widthPt
            let fullHeight = screen?.frame.height ?? main.heightPt
            let regionWidth = (fullWidth * 0.6).rounded()
            let regionHeight = (fullHeight * 0.6).rounded()
            let region = RegionSelection(
                displayID: main.id,
                sckRect: CGRect(x: ((fullWidth - regionWidth) / 2).rounded(),
                                y: ((fullHeight - regionHeight) / 2).rounded(),
                                width: regionWidth, height: regionHeight),
                pixelWidth: Int((regionWidth * scaleX).rounded()),
                pixelHeight: Int((regionHeight * scaleY).rounded()))

            settings.captureMode = .region
            settings.updateRegion(region)
            settings.outputDirectory = directory

            let specs = try StreamPlanner.buildSpecs(settings: settings, catalog: catalog)
            guard let spec = specs.first else {
                print("PROBE ERROR: 没有生成采集计划")
                return
            }
            print("PROBE SPEC \(spec.pixelWidth)x\(spec.pixelHeight) crop=\(String(describing: spec.cropRect)) sourceRect=\(spec.config.sourceRect)")

            let session = try StreamSession(spec: spec,
                                            codec: settings.codec.avCodecType,
                                            quality: settings.quality,
                                            frameRate: settings.fps.rawValue,
                                            customBitrateMbps: settings.customBitrateMbps,
                                            systemAudio: false,
                                            micAudio: nil)
            try await session.start()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            session.armWriter()
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let url = await session.finish(discardFiles: false) else {
                print("PROBE ERROR: 没有保存文件")
                return
            }
            print("PROBE FILE \(url.path)")

            if #available(macOS 14.0, *) {
                let reference = try await referenceImage(filter: spec.filter, region: region,
                                                         width: spec.pixelWidth, height: spec.pixelHeight)
                guard let frame = firstVideoFrame(of: url) else {
                    print("PROBE ERROR: 取不到首帧")
                    return
                }
                print(String(format: "PROBE REGION 视频=%dx%d 参考=%dx%d", frame.width, frame.height,
                             reference.width, reference.height))
                let diff = meanDifference(frame, reference)
                print(String(format: "PROBE REGION diff=%.2f%% %@", diff, diff < 6 ? "通过" : "异常：裁切区域可能不对"))
            }
        } catch {
            print("PROBE ERROR: \(error)")
        }
    }

    private static func ensureScreenCapture() -> Bool {
        if PermissionCenter.screenCaptureGranted() { return true }
        NSApp.activate(ignoringOtherApps: true)
        print("PROBE 需要屏幕录制权限，正在请求系统授权…")
        _ = PermissionCenter.requestScreenCapture()
        guard PermissionCenter.screenCaptureGranted() else {
            PermissionCenter.openScreenCaptureSettings()
            print("PROBE 仍未授权：请在 系统设置 → 隐私与安全性 → 屏幕录制 中勾选 Sakura-Cap 后重新运行")
            return false
        }
        return true
    }

    @available(macOS 14.0, *)
    private static func referenceImage(filter: SCContentFilter, region: RegionSelection,
                                       width: Int, height: Int) async throws -> CGImage {
        let config = SCStreamConfiguration()
        config.sourceRect = region.sckRect
        config.width = width
        config.height = height
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private static func firstVideoFrame(of url: URL) -> CGImage? {
        guard let asset = try? AVAsset(url: url),
              let track = asset.tracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()
        guard let sample = output.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    /// 两张图都缩到 64×40 再比较：抵消编码噪声，同时能暴露「裁错区域」这种大偏差
    private static func meanDifference(_ a: CGImage, _ b: CGImage) -> Double {
        let left = expanded(a), right = expanded(b)
        guard !left.isEmpty, left.count == right.count else { return 100 }
        var sum = 0.0
        var count = 0
        for index in stride(from: 0, to: left.count, by: 4) {
            for channel in 0..<3 {
                sum += abs(Double(left[index + channel]) - Double(right[index + channel]))
                count += 1
            }
        }
        return sum / Double(max(count, 1)) / 255 * 100
    }

    private static func expanded(_ image: CGImage) -> [UInt8] {
        let width = 64, height = 40
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        _ = bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return bytes
    }

    // MARK: - HUD 居中探针（不依赖屏幕录制权限）

    static let hudArgument = "--hud-probe"

    static func runHUDIfRequested() -> Bool {
        guard CommandLine.arguments.contains(hudArgument) else { return false }
        setvbuf(stdout, nil, _IONBF, 0)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                await hudProbe()
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func hudProbe() async {
        let controller = RecordingController()
        let hud = RecordingHUDController(controller: controller)
        defer { _ = hud }
        for round in 1...3 {
            controller.arm()
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .screenSaver }) else {
                print("PROBE HUD 第 \(round) 轮：没有可见 HUD")
                return
            }
            let center = (NSScreen.screens.first { $0.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)) }
                          ?? NSScreen.main)?.visibleFrame.midX ?? 0
            let delta = abs(window.frame.midX - center)
            print(String(format: "PROBE HUD 第 %d 轮 midX=%.1f 屏幕中心=%.1f 偏差=%.1f %@",
                         round, window.frame.midX, center, delta, delta < 1 ? "通过" : "偏移"))
            controller.cancelArmed()
            try? await Task.sleep(nanoseconds: 450_000_000)
        }

        // 走一遍真实录制会经历的状态序列：宽度反复变化，最容易暴露定位漂移
        for state in [RecordingController.State.ready, .preparing, .countdown, .recording, .finalizing, .ready, .recording] {
            controller.setStateForProbe(state)
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .screenSaver }) else {
                print("PROBE HUD \(state)：没有可见 HUD")
                continue
            }
            let center = (NSScreen.screens.first { $0.frame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)) }
                          ?? NSScreen.main)?.visibleFrame.midX ?? 0
            let delta = abs(window.frame.midX - center)
            print(String(format: "PROBE HUD 状态 %@ 宽=%.0f midX=%.1f 中心=%.1f 偏差=%.1f %@",
                         String(describing: state), window.frame.width, window.frame.midX, center, delta,
                         delta < 1 ? "通过" : "偏移"))
        }
    }

    // MARK: - 长截图 HUD 离屏渲染（不依赖屏幕录制权限）

    static let scrollingHUDShotArgument = "--scrolling-hud-shot"

    static func runScrollingHUDShotIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: scrollingHUDShotArgument), index + 1 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        setvbuf(stdout, nil, _IONBF, 0)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let window = ScrollingHUDWindow(onFinish: {}, onCancel: {}, onToggleScroll: {},
                                                 onChooseAuto: {}, onChooseManual: {}, onUndo: {})
                try? await Task.sleep(nanoseconds: 400_000_000)
                snapshot(window, to: directory.appendingPathComponent("hud-choose.png"))
                window.setRunningMode()
                window.setHeight(1234)
                window.setScrollState("自动滚动中", running: true)
                try? await Task.sleep(nanoseconds: 400_000_000)
                snapshot(window, to: directory.appendingPathComponent("hud-auto.png"))
                window.setManualMode()
                window.setManualProgress(shift: 300, target: 340, min: 260, max: 420, state: "再向下滚动约 40 px")
                try? await Task.sleep(nanoseconds: 400_000_000)
                snapshot(window, to: directory.appendingPathComponent("hud-manual.png"))
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func snapshot(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize.width > 1 ? view.fittingSize : view.bounds.size
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // 深色胶囊在白底上不透明；垫一层灰底以便看清胶囊边界
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
        print("PROBE HUD \(url.lastPathComponent) \(Int(size.width))x\(Int(size.height))")
    }

    // MARK: - 录屏 HUD 离屏渲染（不依赖屏幕录制权限）

    static let recordingHUDShotArgument = "--recording-hud-shot"

    static func runRecordingHUDShotIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: recordingHUDShotArgument), index + 1 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        setvbuf(stdout, nil, _IONBF, 0)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let controller = RecordingController()
                let hud = RecordingHUDController(controller: controller)
                defer { _ = hud }
                let states: [(String, RecordingController.State)] = [
                    ("ready", .ready), ("preparing", .preparing),
                    ("recording", .recording), ("finalizing", .finalizing),
                ]
                for (name, state) in states {
                    controller.setStateForProbe(state)
                    try? await Task.sleep(nanoseconds: 550_000_000)
                    guard let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .screenSaver }) else {
                        print("PROBE REC-HUD \(name) 无窗口")
                        continue
                    }
                    snapshot(window, to: directory.appendingPathComponent("rec-hud-\(name).png"))
                }
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }

    @MainActor
    private static func snapshotView(_ view: NSView, to url: URL) {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            print("PROBE ONBOARDING \(url.lastPathComponent) \(Int(view.bounds.width))x\(Int(view.bounds.height))")
        }
    }

    // MARK: - 开屏/权限页离屏渲染（不依赖屏幕录制权限）

    static let onboardingShotArgument = "--onboarding-shot"

    static func runOnboardingShotIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: onboardingShotArgument), index + 1 < args.count else { return false }
        let directory = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        setvbuf(stdout, nil, _IONBF, 0)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let model = OnboardingFlowModel()
                let host = NSHostingView(rootView: OnboardingRootView(model: model).frame(width: 1080, height: 700))
                let size = NSSize(width: 1080, height: 700)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.titled, .fullSizeContentView],
                                      backing: .buffered, defer: false)
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.contentView = host
                window.orderFront(nil)
                try? await Task.sleep(nanoseconds: 2_100_000_000)
                snapshotView(host, to: directory.appendingPathComponent("onboarding-splash.png"))
                model.go(.permissions)
                try? await Task.sleep(nanoseconds: 900_000_000)
                snapshotView(host, to: directory.appendingPathComponent("onboarding-permissions.png"))
                model.go(.tips)
                try? await Task.sleep(nanoseconds: 800_000_000)
                snapshotView(host, to: directory.appendingPathComponent("onboarding-tips.png"))
                NSApp.terminate(nil)
            }
            app.run()
        }
        return true
    }
}
