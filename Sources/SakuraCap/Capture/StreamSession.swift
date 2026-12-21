import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import CoreImage
import AppKit

/// 一路输出的完整描述（一个 SCStream + 一个 FileWriter）
struct StreamSpec {
    let displayID: CGDirectDisplayID?      // 窗口模式为 nil（SCK 自动跨屏跟随）
    let filter: SCContentFilter
    let config: SCStreamConfiguration
    let fileURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let cropRect: CGRect?            // 全屏采集后的像素裁剪区域；区域录制使用
    let capturesSystemAudio: Bool
    let displayName: String
    /// 画面在全局屏幕坐标（点，左上原点）中的范围；点击位置 → 画面归一化坐标用
    let captureBounds: CGRect
    var recordingFormat: RecordingOutputFormat = .video
    /// GIF 模式下 writer 先写入的隐藏 MP4，完成后转换为 GIF 并删除。
    var temporaryCaptureURL: URL? = nil
}

/// 单路 SCStream 会话：帧回调 → FileWriter 直通写入。
/// idle/不完整帧跳过；系统音频（若启用）走同一回调的 .audio 通道。
final class StreamSession: NSObject, SCStreamOutput {
    let spec: StreamSpec
    let writer: FileWriter

    /// 录制期间落在这一路画面内的点击（自动聚焦用；主线程写入）
    private(set) var recordedClicks: [RecordedClick] = []

    func recordClick(_ click: RecordedClick) {
        recordedClicks.append(click)
    }

    private let stream: SCStream
    private let frameQueue: DispatchQueue
    private let cropContext = CIContext(options: [.cacheIntermediates: false])
    private var streamStarted = false
    private var loggedFirstFrame = false
    var onFrameRate: ((Int) -> Void)?
    private var frameCount = 0
    private var frameWindowStart = ProcessInfo.processInfo.systemUptime

    init(spec: StreamSpec, codec: AVVideoCodecType,
         quality: VideoQuality, frameRate: Int, customBitrateMbps: Double,
         systemAudio: Bool, micAudio: (sampleRate: Double, channels: Int)?) throws {
        self.spec = spec
        self.frameQueue = DispatchQueue(label: "com.sakura.sakuracap.frames", qos: .userInitiated)
        // 音轨必须在 writer.startWriting() 前确定并全部添加（懒建轨道会闪退）
        let usesGIF = spec.recordingFormat == .gif
        var audioTracks: [AudioTrackSetup] = []
        if systemAudio, !usesGIF {
            audioTracks.append(AudioTrackSetup(kind: .system, sampleRate: 48000, channels: 2))
        }
        if let micAudio, !usesGIF {
            audioTracks.append(AudioTrackSetup(kind: .microphone, sampleRate: micAudio.sampleRate, channels: micAudio.channels))
        }
        self.writer = try FileWriter(fileURL: spec.temporaryCaptureURL ?? spec.fileURL,
                                     pixelWidth: spec.pixelWidth,
                                     pixelHeight: spec.pixelHeight,
                                     codec: codec,
                                     quality: quality,
                                     frameRate: frameRate,
                                     customBitrateMbps: customBitrateMbps,
                                     audioTracks: audioTracks)
        self.stream = SCStream(filter: spec.filter, configuration: spec.config, delegate: nil)
        super.init()
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: frameQueue)
        if spec.capturesSystemAudio, !usesGIF {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: frameQueue)
        }
    }

    func start() async throws {
        try await stream.startCapture()
        streamStarted = true
        Log.capture.info("SCStream 已启动: \(self.spec.displayName, privacy: .public)")
    }

    /// 停流并收尾。discard=true 时直接删除半成品。
    func finish(discardFiles: Bool) async -> URL? {
        if streamStarted {
            try? await stream.stopCapture()
            streamStarted = false
        }
        return await writer.finish(discard: discardFiles)
    }

    /// 应用退出时的同步兜底
    func finishSyncBestEffort() -> URL? {
        writer.finishSyncBestEffort()
    }

    func armWriter() {
        writer.arm()
    }

    func pause() { writer.pause() }
    func resume() { writer.resume() }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard isCompleteFrame(sampleBuffer) else { return }
            if onFrameRate != nil {
                frameCount += 1
                let now = ProcessInfo.processInfo.systemUptime
                if now - frameWindowStart >= 1 {
                    onFrameRate?(Int((Double(frameCount) / (now - frameWindowStart)).rounded()))
                    frameCount = 0
                    frameWindowStart = now
                }
            }
            if !loggedFirstFrame {
                loggedFirstFrame = true
                if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                    Log.capture.info("首帧 \(CVPixelBufferGetWidth(pixelBuffer))×\(CVPixelBufferGetHeight(pixelBuffer))，期望 \(self.spec.pixelWidth)×\(self.spec.pixelHeight)（\(self.spec.displayName, privacy: .public)）")
                }
            }
            writer.appendVideo(transformedSampleBufferIfNeeded(sampleBuffer))
        case .audio:
            writer.appendAudio(sampleBuffer, track: .system)
        default:
            break
        }
    }

    /// 需要时裁剪（区域）并按输出分辨率缩小；1:1 且无需裁剪时原样返回（零拷贝）。
    private func transformedSampleBufferIfNeeded(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
        guard let sourceBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return sampleBuffer
        }
        let sourceWidth = CVPixelBufferGetWidth(sourceBuffer)
        let sourceHeight = CVPixelBufferGetHeight(sourceBuffer)

        var image = CIImage(cvPixelBuffer: sourceBuffer)
        var contentWidth = CGFloat(sourceWidth)
        var contentHeight = CGFloat(sourceHeight)

        if let crop = spec.cropRect {
            let top = max(0, min(sourceHeight - 2, Int(crop.minY.rounded(.down))))
            let left = max(0, min(sourceWidth - 2, Int(crop.minX.rounded(.down))))
            let width = max(2, min(sourceWidth - left, Int(crop.width.rounded()))) & ~1
            let height = max(2, min(sourceHeight - top, Int(crop.height.rounded()))) & ~1
            let y = CGFloat(sourceHeight - top - height)
            let cropRect = CGRect(x: CGFloat(left), y: y, width: CGFloat(width), height: CGFloat(height))
            // 关键：CIContext.render(_:to:) 按图像自身坐标空间渲染。cropped(to:) 后 extent
            // 原点非 (0,0)，不平移回原点则整帧落在目标缓冲区之外，录出来全黑。
            image = image.cropped(to: cropRect)
                .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            contentWidth = CGFloat(width)
            contentHeight = CGFloat(height)
        }

        let outWidth = spec.pixelWidth
        let outHeight = spec.pixelHeight
        let needsScale = Int(contentWidth.rounded()) != outWidth || Int(contentHeight.rounded()) != outHeight
        guard spec.cropRect != nil || needsScale else {
            return sampleBuffer
        }
        // CIContext.render(_:to:) 不会缩放，只会 1:1 渲染并裁掉超出部分；
        // 因此先把图像显式缩放到输出尺寸，再 1:1 渲染进等尺寸缓冲区。
        if needsScale {
            image = image.transformed(by: CGAffineTransform(scaleX: CGFloat(outWidth) / contentWidth,
                                                            y: CGFloat(outHeight) / contentHeight))
        }

        var output: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: outWidth,
            kCVPixelBufferHeightKey: outHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, outWidth, outHeight,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary, &output) == kCVReturnSuccess,
              let output else { return sampleBuffer }
        cropContext.render(image, to: output)
        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                            imageBuffer: output,
                                                            formatDescriptionOut: &formatDescription) == noErr,
              let formatDescription else { return sampleBuffer }
        var timing = CMSampleTimingInfo()
        CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &timing)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                       imageBuffer: output,
                                                       formatDescription: formatDescription,
                                                       sampleTiming: &timing,
                                                       sampleBufferOut: &result) == noErr,
              let result else { return sampleBuffer }
        return result
    }

    /// SCFrameStatus == .complete 才写入；idle 帧（画面无变化）跳过，避免重复编码
    private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachmentsArray.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else { return false }
        return status == .complete
    }
}
