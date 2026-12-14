// [INPUT]: 调用方已登记的本地视频路径、源时间范围及私有暂存目录。
// [OUTPUT]: 按顺序合成并编码可再次编辑的 MP4。
// [POS]: Workbench 的独立多源视频拼接入口。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AVFoundation
import CoreGraphics
import Foundation

@MainActor
enum WorkbenchMCPJoin {
    struct Segment {
        let url: URL
        let start: Double?
        let end: Double?

        init(url: URL, start: Double? = nil, end: Double? = nil) {
            self.url = url
            self.start = start
            self.end = end
        }
    }

    enum ExportError: LocalizedError {
        case invalid(String)
        case exportUnavailable
        case exportFailed
        case outputMissing

        var errorDescription: String? {
            switch self {
            case .invalid(let message): return message
            case .exportUnavailable: return "Could not configure an MP4 export session for the joined video."
            case .exportFailed: return "The joined video did not finish exporting."
            case .outputMissing: return "The exporter completed without creating its output."
            }
        }
    }

    /// Times are source asset seconds. A nil endpoint uses the corresponding asset boundary.
    /// Ranges are clipped to the video track so audio-only padding does not create black frames.
    /// The caller resolves registered videos and owns the existing private staging directory.
    static func export(segments: [Segment], stagingDirectory: URL) async throws -> URL {
        try Task.checkCancellation()
        guard (1...32).contains(segments.count) else {
            throw ExportError.invalid("Provide between 1 and 32 video segments.")
        }
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard stagingDirectory.isFileURL,
              files.fileExists(atPath: stagingDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, files.isWritableFile(atPath: stagingDirectory.path) else {
            throw ExportError.invalid("stagingDirectory must be an existing writable directory.")
        }

        let composition = AVMutableComposition()
        guard let joinedVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.exportUnavailable
        }
        let videoComposition = AVMutableVideoComposition()
        videoComposition.sourceTrackIDForFrameTiming = joinedVideo.trackID
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        var joinedAudio: [AVMutableCompositionTrack] = []
        var cursor = CMTime.zero

        for (index, segment) in segments.enumerated() {
            try Task.checkCancellation()
            let label = "Segment \(index + 1)"
            guard segment.url.isFileURL else {
                throw ExportError.invalid("\(label) must use a local video file.")
            }
            let asset = AVURLAsset(url: segment.url, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
                AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            ])
            guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
                throw ExportError.invalid("\(label) has no video track.")
            }
            let (duration, videoRange, naturalSize, preferredTransform) = try await (
                asset.load(.duration), sourceVideo.load(.timeRange), sourceVideo.load(.naturalSize), sourceVideo.load(.preferredTransform)
            )
            let sourceRange = try selectedRange(segment, videoRange: videoRange, duration: duration, label: label)
            let bounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).standardized
            guard bounds.width.isFinite, bounds.height.isFinite, bounds.minX.isFinite, bounds.minY.isFinite,
                  bounds.width > 0, bounds.height > 0 else {
                throw ExportError.invalid("\(label) has invalid video dimensions.")
            }
            if index == 0 {
                // Use even dimensions for MP4 encoders while keeping the full oriented picture.
                videoComposition.renderSize = CGSize(width: ceil(bounds.width / 2) * 2, height: ceil(bounds.height / 2) * 2)
                composition.naturalSize = videoComposition.renderSize
            }
            let timelineRange = CMTimeRange(start: cursor, duration: sourceRange.duration)
            try joinedVideo.insertTimeRange(sourceRange, of: sourceVideo, at: cursor)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: joinedVideo)
            layer.setTransform(fit(preferredTransform, bounds: bounds, canvas: videoComposition.renderSize), at: cursor)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = timelineRange
            instruction.layerInstructions = [layer]
            instructions.append(instruction)

            let sourceAudio = try await asset.loadTracks(withMediaType: .audio)
            while joinedAudio.count < sourceAudio.count {
                guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw ExportError.exportUnavailable
                }
                if cursor > .zero { track.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: cursor)) }
                joinedAudio.append(track)
            }
            for (lane, track) in joinedAudio.enumerated() {
                let sourceTrack = lane < sourceAudio.count ? sourceAudio[lane] : nil
                try await appendAudio(sourceTrack, to: track, sourceRange: sourceRange, timelineRange: timelineRange)
            }
            cursor = timelineRange.end
        }
        videoComposition.instructions = instructions

        try Task.checkCancellation()
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality),
              exporter.supportedFileTypes.contains(.mp4) else { throw ExportError.exportUnavailable }
        exporter.videoComposition = videoComposition
        if !joinedAudio.isEmpty {
            // Render the timeline gaps as silence in the AAC stream instead of leaving empty MP4 edits.
            let mix = AVMutableAudioMix()
            mix.inputParameters = joinedAudio.map { track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(1, at: .zero)
                return parameters
            }
            exporter.audioMix = mix
        }
        exporter.timeRange = CMTimeRange(start: .zero, end: cursor)
        exporter.shouldOptimizeForNetworkUse = true
        let output = stagingDirectory.appendingPathComponent("joined-\(UUID().uuidString).mp4", isDirectory: false)
        var finished = false
        defer { if !finished { try? files.removeItem(at: output) } }
        do {
            if #available(macOS 15.0, *) {
                try await exporter.export(to: output, as: .mp4)
            } else {
                try await exportLegacy(exporter, to: output)
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        guard files.fileExists(atPath: output.path) else { throw ExportError.outputMissing }
        finished = true
        return output
    }

    private static func selectedRange(_ segment: Segment, videoRange: CMTimeRange, duration: CMTime,
                                      label: String) throws -> CMTimeRange {
        let assetEnd = duration.seconds
        guard assetEnd.isFinite, assetEnd > 0 else {
            throw ExportError.invalid("\(label) has no usable duration.")
        }
        let start = segment.start ?? 0
        let end = segment.end ?? assetEnd
        guard start.isFinite, end.isFinite, start >= 0, end <= assetEnd, end > start else {
            throw ExportError.invalid("\(label) must specify a finite, non-empty range within its source duration.")
        }
        // Preserve exact asset and track boundaries to avoid rounding off the final sample.
        let startTime = start == videoRange.start.seconds ? videoRange.start : CMTime(seconds: start, preferredTimescale: 600_000)
        let endTime: CMTime
        if end == assetEnd { endTime = duration }
        else if end == videoRange.end.seconds { endTime = videoRange.end }
        else { endTime = CMTime(seconds: end, preferredTimescale: 600_000) }
        let range = CMTimeRange(start: startTime, end: endTime).intersection(videoRange)
        guard range.duration.isNumeric, range.duration > .zero else {
            throw ExportError.invalid("\(label) must select a non-empty range containing video.")
        }
        return range
    }

    private static func fit(_ preferred: CGAffineTransform, bounds: CGRect, canvas: CGSize) -> CGAffineTransform {
        let scale = min(canvas.width / bounds.width, canvas.height / bounds.height)
        return preferred
            .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (canvas.width - bounds.width * scale) / 2,
                                             y: (canvas.height - bounds.height * scale) / 2))
    }

    private static func appendAudio(_ source: AVAssetTrack?, to track: AVMutableCompositionTrack,
                                    sourceRange: CMTimeRange, timelineRange: CMTimeRange) async throws {
        guard let source else {
            track.insertEmptyTimeRange(timelineRange)
            return
        }
        let overlap = try await source.load(.timeRange).intersection(sourceRange)
        guard overlap.duration.isNumeric, overlap.duration > .zero else {
            track.insertEmptyTimeRange(timelineRange)
            return
        }
        let start = timelineRange.start + (overlap.start - sourceRange.start)
        let end = start + overlap.duration
        if start > timelineRange.start {
            track.insertEmptyTimeRange(CMTimeRange(start: timelineRange.start, end: start))
        }
        try track.insertTimeRange(overlap, of: source, at: start)
        if end < timelineRange.end {
            track.insertEmptyTimeRange(CMTimeRange(start: end, end: timelineRange.end))
        }
    }

    private static func exportLegacy(_ exporter: AVAssetExportSession, to output: URL) async throws {
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let finish: @MainActor @Sendable () -> Void = {
                    switch exporter.status {
                    case .completed: continuation.resume()
                    case .cancelled: continuation.resume(throwing: CancellationError())
                    default: continuation.resume(throwing: exporter.error ?? ExportError.exportFailed)
                    }
                }
                exporter.exportAsynchronously {
                    Task { @MainActor in finish() }
                }
            }
        } onCancel: {
            // Hop to the same actor as export startup so cancellation cannot race ahead of it.
            Task { @MainActor in exporter.cancelExport() }
        }
    }
}
