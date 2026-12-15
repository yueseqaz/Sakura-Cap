// Derived from Rockshot (BSD-3-Clause), see ThirdParty/rockshot/LICENSE.
// [INPUT]: 依赖 ScreenCaptureKit 的 SCStream、CoreImage 与 CoreMedia。
// [OUTPUT]: 提供 ScrollingCaptureFrameSource：所选区域 60fps 实时帧流。
// [POS]: 长截图采集层，把区域帧送入 FrameRing 供手动/自动提交使用。
import AppKit
import CoreImage
import CoreMedia
import ScreenCaptureKit

final class ScrollingCaptureFrameSource: NSObject {
    private final class StreamReference: @unchecked Sendable {
        let stream: SCStream
        init(_ stream: SCStream) { self.stream = stream }
    }

    private let sampleQueue = DispatchQueue(label: "com.sakuracap.scrolling-capture.stream", qos: .userInteractive)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var lastDisplayTime: UInt64 = 0
    private var nextSequenceNumber = 0
    private var onFrame: ((ScrollingCaptureFrame) -> Void)?
    private var onFailure: ((String) -> Void)?

    @MainActor
    func start(
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        frameHandler: @escaping (ScrollingCaptureFrame) -> Void,
        failureHandler: @escaping (String) -> Void
    ) async throws {
        stop()
        onFrame = frameHandler
        onFailure = failureHandler
        sampleQueue.sync {
            lastDisplayTime = 0
            nextSequenceNumber = 0
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        self.stream = stream
        try await stream.startCapture()
    }

    @MainActor
    func stop() {
        let activeStream = stream
        stream = nil
        onFrame = nil
        onFailure = nil
        guard let activeStream else { return }
        do {
            try activeStream.removeStreamOutput(self, type: .screen)
        } catch {
            // Best-effort teardown.
        }
        let reference = StreamReference(activeStream)
        Task.detached(priority: .userInitiated) {
            try? await reference.stream.stopCapture()
        }
    }
}

extension ScrollingCaptureFrameSource: SCStreamOutput {
    nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        autoreleasepool {
            guard type == .screen, sampleBuffer.isValid else { return }
            guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]]
            if let statusRaw = attachments?.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard let displayTime = attachments?.first?[.displayTime] as? UInt64, displayTime > 0 else { return }
            let capturedAt = CMClockMakeHostTimeFromSystemUnits(displayTime).seconds
            guard capturedAt.isFinite, capturedAt > 0 else { return }
            guard displayTime > lastDisplayTime else { return }
            let imageRect = CGRect(
                x: 0, y: 0,
                width: CVPixelBufferGetWidth(pixelBuffer),
                height: CVPixelBufferGetHeight(pixelBuffer)
            )
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(ciImage, from: imageRect) else { return }
            lastDisplayTime = displayTime
            nextSequenceNumber += 1
            let frame = ScrollingCaptureFrame(
                sequenceNumber: nextSequenceNumber,
                image: cgImage,
                capturedAt: capturedAt,
                motionScore: nil
            )
            let streamID = ObjectIdentifier(stream)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stream.map({ ObjectIdentifier($0) }) == streamID else { return }
                self.onFrame?(frame)
            }
        }
    }
}

extension ScrollingCaptureFrameSource: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let streamID = ObjectIdentifier(stream)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream.map({ ObjectIdentifier($0) }) == streamID else { return }
            self.onFailure?(error.localizedDescription)
        }
    }
}
