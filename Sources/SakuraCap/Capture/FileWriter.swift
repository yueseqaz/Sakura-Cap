import AVFoundation
import CoreMedia
import os

enum AudioTrackKind: Hashable {
    case system
    case microphone
}

/// 预建音轨的格式描述。AVAssetWriter 要求所有输入必须在 startWriting() 之前 add，
/// 因此音频格式必须在创建 FileWriter 前确定（系统音=我们配置的 48k/2ch，麦克风=首样本实测）。
struct AudioTrackSetup {
    let kind: AudioTrackKind
    let sampleRate: Double
    let channels: Int
}

/// 单个输出文件的封装：AVAssetWriter + 视频轨（H.264/HEVC）+ 0..2 条 AAC 音频轨。
/// 所有调用线程安全（内部串行队列）。SCK 帧直通写入，不做任何像素转换。
final class FileWriter {
    private let queue = DispatchQueue(label: "com.sakura.sakuracap.writer", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInputs: [AudioTrackKind: AVAssetWriterInput] = [:]
    private var expectedAudioFormats: [AudioTrackKind: (sampleRate: Double, channels: Int)] = [:]
    private var warnedFormatMismatch = Set<AudioTrackKind>()
    private var warnedAppendFailure = false
    // 诊断计数：--writer-probe / --record-probe 输出，用来核对首帧丢在哪一步
    private(set) var droppedNotReady = 0
    private(set) var droppedBlank = 0
    private(set) var appendedVideos = 0
    private(set) var anchorPTS: CMTime?
    private(set) var firstAppendedPTS: CMTime?
    /// 开录后最多检查多少个首帧是否为空白帧（2 秒 @30fps）；命中后不再检查
    private var leadingBlankFrames = 60

    private let fileURL: URL
    private var started = false
    private var armed = false
    private var finished = false
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var videoFrameCount = 0
    private var audioFrameCount = 0

    // 暂停/继续：暂停期间丢帧，继续时把暂停造成的 PTS 间隔从时间轴上抹掉，输出连续无缝
    private var isPaused = false
    private var needsResumeAdjust = false
    private var ptsOffset = CMTime.zero
    private var frameDuration: CMTime
    private var lastInputVideoPTS: CMTime?

    init(fileURL: URL, pixelWidth: Int, pixelHeight: Int, codec: AVVideoCodecType,
         quality: VideoQuality = .high, frameRate: Int = 30, customBitrateMbps: Double = 20,
         audioTracks: [AudioTrackSetup] = []) throws {
        self.fileURL = fileURL
        self.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate)))
        writer = try AVAssetWriter(outputURL: fileURL, fileType: .mp4)

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: quality.bitrate(width: pixelWidth, height: pixelHeight,
                                                      fps: frameRate,
                                                      isHEVC: codec == AVVideoCodecType.hevc,
                                                      customMbps: customBitrateMbps),
            AVVideoExpectedSourceFrameRateKey: frameRate,
            // 屏幕内容大部分时间静止，长 GOP 显著提升画质；影响 seek 粒度，可接受
            AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
            // 关闭 B 帧重排序：编码器会为此吞掉开头约 2 帧，导致视频轨比音频轨
            // 晚起 60–80ms。播放器靠 edit list 能补回来，但工作台重新插入轨道时
            // 会暴露成音画不同步。屏幕录制本身不依赖 B 帧的压缩收益。
            AVVideoAllowFrameReorderingKey: false,
        ]
        if codec == AVVideoCodecType.h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        } // HEVC 交给 VideoToolbox 自动选择 profile/level

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // 色彩三元组必须显式标注（primaries/transfer/matrix），且是 videoSettings 的【顶层】键
        // （放进修 compression 字典里属于类型错误，曾导致编码会话内存损坏闪退）；
        // 缺失时播放器自行猜测 4:2:0 的范围与矩阵，表现为发灰发雾
        videoSettings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        writer.add(videoInput)

        // 音轨必须在 startWriting() 前全部 add（startWriting 后再 add 会抛 NSException 闪退）
        for setup in audioTracks {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: setup.sampleRate,
                AVNumberOfChannelsKey: setup.channels,
                AVEncoderBitRateKey: setup.channels >= 2 ? 160_000 : 96_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let label = AVMutableMetadataItem()
            label.identifier = .commonIdentifierTitle
            label.value = (setup.kind == .system ? "sakuracap.system" : "sakuracap.microphone") as NSString
            input.metadata = [label]
            writer.add(input)
            audioInputs[setup.kind] = input
            expectedAudioFormats[setup.kind] = (setup.sampleRate, setup.channels)
        }
        writer.startWriting()
    }

    /// 开始真正落盘（倒计时结束、正式开录时调用；之前的帧全部丢弃，保证倒计时不入视频）
    func arm() {
        queue.async { self.armed = true }
    }

    /// 暂停：暂停期间到达的样本全部丢弃（视频与音频都丢）
    func pause() {
        queue.async { self.isPaused = true }
    }

    /// 继续：标记下一次视频样本到达时重新对齐时间轴
    func resume() {
        queue.async {
            self.isPaused = false
            self.needsResumeAdjust = true
        }
    }

    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        queue.async {
            guard self.armed, !self.finished, self.writer.status == .writing, !self.isPaused else { return }
            let inputPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if self.needsResumeAdjust {
                self.applyResumeOffset(inputPTS: inputPTS)
            }
            let buffer = self.ptsOffset == .zero ? sampleBuffer : FileWriter.retimed(sampleBuffer, by: self.ptsOffset)
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            // 先确认这一帧真的能写，再用它锚定会话。反过来的话，锚点帧一旦被
            // 背压丢掉，视频轨就从下一帧才开始，而音频仍从锚点开始 → 音画错位。
            guard self.videoInput.isReadyForMoreMediaData else {
                self.droppedNotReady += 1
                return // 过载丢帧，绝不阻塞采集
            }
            if !self.started {
                // SCK 开流瞬间会交付纯黑帧，拿它 startSession 会让视频第一帧就是黑的
                // （播放器首帧、Finder/工作台缩略图全黑）。只在前若干帧做门控，
                // 全部为黑时仍然照常开写，避免真实黑屏内容把时间轴无限推迟。
                if self.leadingBlankFrames > 0 {
                    self.leadingBlankFrames -= 1
                    if FileWriter.isBlankFrame(buffer) {
                        self.droppedBlank += 1
                        Log.writer.debug("丢弃开流空白帧 pts=\(pts.seconds, privacy: .public)")
                        return
                    }
                }
                self.writer.startSession(atSourceTime: pts)
                self.started = true
                self.firstPTS = pts
                self.anchorPTS = pts
                Log.writer.notice("锚定首帧 pts=\(pts.seconds, privacy: .public)")
            }
            // SCK 交付的 CMSampleBuffer（内含 CVPixelBuffer）直通写入，零转换
            if self.videoInput.append(buffer) {
                if self.firstAppendedPTS == nil { self.firstAppendedPTS = pts }
                self.appendedVideos += 1
                self.videoFrameCount += 1
                self.lastInputVideoPTS = inputPTS
                if self.lastPTS == nil || CMTimeCompare(pts, self.lastPTS!) > 0 { self.lastPTS = pts }
            } else if !self.warnedAppendFailure {
                // append 失败后 writer 进入 failed 状态；记录编码器给出的具体错误
                self.warnedAppendFailure = true
                Log.writer.error("视频帧写入失败: \(self.writer.error?.localizedDescription ?? "未知错误", privacy: .public)")
            }
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, track: AudioTrackKind) {
        queue.async {
            guard self.armed, !self.finished, self.writer.status == .writing, !self.isPaused else { return }
            guard let input = self.audioInputs[track] else { return } // 未启用的轨道直接丢弃
            // 暂停间隙里的音频先丢，等下一帧视频建立新时间基准后再恢复
            if self.needsResumeAdjust { return }
            let buffer = self.ptsOffset == .zero ? sampleBuffer : FileWriter.retimed(sampleBuffer, by: self.ptsOffset)
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            // 视频轨负责定义时间轴起点：音频若抢先 startSession，视频第一帧之前的空档
            // 会在播放器和缩略图里显示成「开头黑屏」。起点之前的音频样本直接丢弃（通常 ≤1 帧）。
            guard self.started else { return }
            if CMTimeCompare(pts, self.firstPTS!) < 0 {
                return // 会话起点之前的样本丢弃（最多零点几秒）
            }
            // 格式与建轨时不符则丢弃（避免编码器报错；正常不应发生）
            if let expected = self.expectedAudioFormats[track] {
                let matches: Bool = {
                    guard let desc = CMSampleBufferGetFormatDescription(buffer),
                          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return false }
                    return abs(asbd.mSampleRate - expected.sampleRate) < 1
                        && Int(asbd.mChannelsPerFrame) == expected.channels
                }()
                if !matches {
                    if !self.warnedFormatMismatch.contains(track) {
                        self.warnedFormatMismatch.insert(track)
                        Log.writer.error("音频格式与预建轨道不符，丢弃（track=\(String(describing: track), privacy: .public)）")
                    }
                    return
                }
            }
            guard input.isReadyForMoreMediaData else { return }
            if input.append(buffer) {
                self.audioFrameCount += 1
                if self.lastPTS == nil || CMTimeCompare(pts, self.lastPTS!) > 0 { self.lastPTS = pts }
            }
        }
    }

    /// 继续录制后，根据暂停前后的视频 PTS 间隔累加时间偏移，使输出时间轴连续（去掉暂停时段）
    private func applyResumeOffset(inputPTS: CMTime) {
        needsResumeAdjust = false
        guard let last = lastInputVideoPTS else { return }
        let gap = CMTimeSubtract(inputPTS, last)
        if CMTimeCompare(gap, frameDuration) > 0 {
            ptsOffset = CMTimeAdd(ptsOffset, CMTimeSubtract(gap, frameDuration))
        }
    }

    /// 稀疏采样判断整帧是否纯黑（开流空白帧特征）。找到一个亮点立即返回，
    /// 只用于最前面几十帧，成本可忽略。
    private static func isBlankFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        var y = 0
        while y < height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            var x = 0
            while x < width {
                let luma = 0.114 * Double(row[x * 4]) + 0.587 * Double(row[x * 4 + 1]) + 0.299 * Double(row[x * 4 + 2])
                if luma >= 8 { return false }
                x += 16
            }
            y += 16
        }
        return true
    }

    /// 把样本的时间戳整体前移 offset（拷贝样本、仅改时间，不动像素/音频数据）
    private static func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer {
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        guard count > 0 else { return sampleBuffer }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        let status = CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count,
                                                            arrayToFill: &timing, entriesNeededOut: nil)
        guard status == noErr else { return sampleBuffer }
        for i in 0..<count {
            timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, offset)
            if timing[i].decodeTimeStamp.isValid && !timing[i].decodeTimeStamp.isIndefinite {
                timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, offset)
            }
        }
        var out: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                                 sampleBuffer: sampleBuffer,
                                                                 sampleTimingEntryCount: count,
                                                                 sampleTimingArray: &timing,
                                                                 sampleBufferOut: &out)
        return createStatus == noErr ? (out ?? sampleBuffer) : sampleBuffer
    }

    /// 停止并落盘。未写入任何帧时返回 nil 并删除半成品文件。
    func finish(discard: Bool) async -> URL? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.finalizeOnQueue(discard: discard) { url in
                    continuation.resume(returning: url)
                }
            }
        }
    }

    /// 应用即将退出时的同步尽力收尾（最多等 2 秒）
    func finishSyncBestEffort() -> URL? {
        var canFinalize = false
        queue.sync {
            guard !finished else { return }
            finished = true
            armed = false
            for input in audioInputs.values { input.markAsFinished() }
            videoInput.markAsFinished()
            if started, let last = lastPTS { writer.endSession(atSourceTime: last) }
            canFinalize = true
        }
        guard canFinalize else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        var result: URL?
        writer.finishWriting { [weak self] in
            guard let self, self.writer.status == .completed, self.videoFrameCount > 0 else {
                semaphore.signal()
                return
            }
            result = self.fileURL
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 2) == .timedOut { return nil }
        return result
    }

    private func finalizeOnQueue(discard: Bool, completion: @escaping (URL?) -> Void) {
        guard !finished else { completion(nil); return }
        finished = true
        armed = false
        for input in audioInputs.values { input.markAsFinished() }
        videoInput.markAsFinished()
        if discard {
            try? FileManager.default.removeItem(at: fileURL)
            completion(nil)
            return
        }
        if started, let last = lastPTS { writer.endSession(atSourceTime: last) }
        writer.finishWriting { [weak self] in
            guard let self, self.writer.status == .completed, self.videoFrameCount > 0 else {
                Log.writer.error("落盘失败: status=\(self?.writer.status.rawValue ?? -1), videoFrames=\(self?.videoFrameCount ?? 0), error=\(self?.writer.error?.localizedDescription ?? "-")")
                try? FileManager.default.removeItem(at: self?.fileURL ?? URL(fileURLWithPath: "/dev/null"))
                completion(nil)
                return
            }
            completion(self.fileURL)
        }
    }
}
