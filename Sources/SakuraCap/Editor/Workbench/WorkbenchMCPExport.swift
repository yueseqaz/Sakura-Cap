import AppKit
import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// JSON payload for a standalone workbench export. Times in `clips` are source seconds;
/// focus/annotation ranges are source seconds; subtitles and `frameTime` are edited timeline seconds.
struct WorkbenchMCPEdit: Decodable {
    enum Format: String, Decodable { case mp4, gif, frame, srt }

    struct Clip: Decodable {
        let start: Double
        let end: Double
        var gain: Double? = nil
        var muted: Bool? = nil
        var fadeIn: Double? = nil
        var fadeOut: Double? = nil
    }
    struct Lane: Decodable {
        let trackIndex: Int
        var gain: Double? = nil
        var muted: Bool? = nil
    }
    struct Gain: Decodable {
        let trackIndex: Int
        let start: Double
        let end: Double
        let gain: Double
    }
    struct Focus: Decodable {
        let start: Double
        let end: Double
        let box: ScreenshotMCPRequest.Box
        var zoom: Double? = nil
    }
    struct TimedMark: Decodable {
        let start: Double
        let end: Double
        let mark: ScreenshotMCPRequest.Mark
    }
    struct Watermark: Decodable {
        let text: String
        var position: String?
        var opacity: Double?
    }
    struct Subtitle: Decodable {
        let start: Double
        let end: Double
        let text: String
    }

    struct Voiceover: Decodable {
        let start: Double
        let end: Double
        let text: String
        let voiceID: String?
        let rate: Double?
    }

    let format: Format
    let clips: [Clip]
    let lanes: [Lane]
    let gains: [Gain]
    let focus: [Focus]
    let annotations: [TimedMark]
    let watermark: Watermark?
    let subtitles: [Subtitle]
    let voiceover: [Voiceover]
    let frameTime: Double
    let gifFPS: Int
    let maxDimension: Int

    private enum CodingKeys: String, CodingKey {
        case format, clips, lanes, gains, focus, annotations, watermark, subtitles, voiceover, frameTime, gifFPS, maxDimension
    }

    init(format: Format, clips: [Clip]) {
        self.format = format
        self.clips = clips
        lanes = []
        gains = []
        focus = []
        annotations = []
        watermark = nil
        subtitles = []
        voiceover = []
        frameTime = 0
        gifFPS = 12
        maxDimension = 960
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        format = try fields.decode(Format.self, forKey: .format)
        clips = try fields.decodeIfPresent([Clip].self, forKey: .clips) ?? []
        lanes = try fields.decodeIfPresent([Lane].self, forKey: .lanes) ?? []
        gains = try fields.decodeIfPresent([Gain].self, forKey: .gains) ?? []
        focus = try fields.decodeIfPresent([Focus].self, forKey: .focus) ?? []
        annotations = try fields.decodeIfPresent([TimedMark].self, forKey: .annotations) ?? []
        watermark = try fields.decodeIfPresent(Watermark.self, forKey: .watermark)
        subtitles = try fields.decodeIfPresent([Subtitle].self, forKey: .subtitles) ?? []
        voiceover = try fields.decodeIfPresent([Voiceover].self, forKey: .voiceover) ?? []
        frameTime = try fields.decodeIfPresent(Double.self, forKey: .frameTime) ?? 0
        gifFPS = try fields.decodeIfPresent(Int.self, forKey: .gifFPS) ?? 12
        maxDimension = try fields.decodeIfPresent(Int.self, forKey: .maxDimension) ?? 960
    }
}

/// Builds and exports a one-source magnetic timeline. The caller supplies a writable,
/// private staging directory and is responsible for removing it after consuming the returned file.
@MainActor
enum WorkbenchMCPExport {
    enum ExportError: LocalizedError {
        case invalid(String)
        case noVideo
        case noTracks
        case exportUnavailable
        case renderFailed
        case outputMissing

        var errorDescription: String? {
            switch self {
            case .invalid(let message): return message
            case .noVideo: return "This export format requires a video track."
            case .noTracks: return "The source contains no usable tracks."
            case .exportUnavailable: return "Could not create the media export session."
            case .renderFailed: return "Could not render the requested video frame."
            case .outputMissing: return "The exporter completed without creating its output."
            }
        }
    }

    /// `convertAnnotation` converts the existing screenshot mark contract into editor pixel coordinates.
    /// Results remain in the caller-owned staging directory; source files are never modified or removed.
    static func export(
        _ edit: WorkbenchMCPEdit,
        sourceURL: URL,
        stagingDirectory: URL,
        convertAnnotation: @MainActor (ScreenshotMCPRequest.Mark, CGSize, Int) throws -> Annotation
    ) async throws -> URL {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: stagingDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isWritableFile(atPath: stagingDirectory.path) else {
            throw ExportError.invalid("stagingDirectory must be an existing writable directory.")
        }
        let source = AVURLAsset(url: sourceURL)
        let duration = try await source.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw ExportError.invalid("Source duration is invalid.") }
        let videoTracks = try await source.loadTracks(withMediaType: .video)
        let audioTracks = try await source.loadTracks(withMediaType: .audio)
        guard !videoTracks.isEmpty || !audioTracks.isEmpty else { throw ExportError.noTracks }

        let clips = edit.clips.isEmpty ? [WorkbenchMCPEdit.Clip(start: 0, end: duration)] : edit.clips
        try validate(edit, clips: clips, duration: duration, audioTrackCount: audioTracks.count)
        let videoTrack = videoTracks.first
        var document = WorkbenchDocument()
        document.clips = clips.map { clip in
            var item = WorkbenchClip(sourceIn: clip.start, sourceOut: clip.end)
            item.volume = clip.gain ?? 1
            item.muted = clip.muted ?? false
            item.fadeIn = clip.fadeIn ?? 0
            item.fadeOut = clip.fadeOut ?? 0
            return item
        }
        let laneMap = Dictionary(uniqueKeysWithValues: edit.lanes.map { ($0.trackIndex, $0) })
        document.lanes = audioTracks.indices.map { index in
            let lane = laneMap[index]
            return WorkbenchLane(volume: lane?.gain ?? 1, muted: lane?.muted ?? false)
        }
        let orientedSize: CGSize
        if let videoTrack {
            let size = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            let rect = CGRect(origin: .zero, size: size).applying(transform).standardized
            orientedSize = CGSize(width: abs(rect.width), height: abs(rect.height))
        } else { orientedSize = CGSize(width: 1, height: 1) }
        guard orientedSize.width > 0, orientedSize.height > 0 else { throw ExportError.noVideo }

        document.focuses = edit.focus.map { focus in
            WorkbenchFocus(id: UUID(), sourceIn: focus.start, sourceOut: focus.end,
                           rect: CGRect(x: focus.box.x, y: focus.box.y,
                                        width: focus.box.width, height: focus.box.height), zoom: focus.zoom ?? 2)
        }
        for (index, item) in edit.annotations.enumerated() {
            let mark = try convertAnnotation(item.mark, orientedSize, index + 1)
            document.annotations.append(WorkbenchAnnotation(id: UUID(), sourceIn: item.start,
                                                             sourceOut: item.end, marks: [mark]))
        }
        if let watermark = edit.watermark {
            guard let position = WatermarkPosition(rawValue: watermark.position ?? "bottomRight") else {
                throw ExportError.invalid("watermark.position is not supported.")
            }
            document.watermark = WatermarkConfiguration(text: watermark.text, position: position,
                                                        opacity: CGFloat(watermark.opacity ?? 0.72))
        }
        let ext: String
        switch edit.format { case .mp4: ext = "mp4"; case .gif: ext = "gif"; case .frame: ext = "png"; case .srt: ext = "srt" }
        let outputURL = FileName.availableURL(for: stagingDirectory.appendingPathComponent(FileName.make(ext: ext)))
        if edit.format == .srt {
            return try FileName.write(Data(srtText(edit.subtitles).utf8), to: outputURL)
        }
        guard videoTrack != nil else { throw ExportError.noVideo }

        let built = try await WorkbenchEngine.build(asset: source, document: document,
                                                    videoSource: videoTrack, audioSources: audioTracks)
        if let videoTrack, let track = built.composition.tracks(withMediaType: .video).first {
            track.preferredTransform = try await videoTrack.load(.preferredTransform)
        }
        if !edit.voiceover.isEmpty {
            try await addVoiceover(edit.voiceover, to: built.composition, stagingDirectory: stagingDirectory)
        }
        let audioMix = makeAudioMix(document: document, audioTrackIDs: built.audioTrackIDs, sourceGains: edit.gains)
        let videoComposition = WorkbenchEngine.videoComposition(
            document: document, base: built.composition, renderSize: orientedSize,
            overlay: subtitleOverlay(edit.subtitles, size: orientedSize))
        switch edit.format {
        case .srt:
            return outputURL // Already written above without a media render.
        case .frame:
            guard videoTrack != nil else { throw ExportError.noVideo }
            let generator = AVAssetImageGenerator(asset: built.composition)
            generator.appliesPreferredTrackTransform = true
            generator.videoComposition = videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let image = try await generator.image(at: CMTime(seconds: edit.frameTime, preferredTimescale: 600)).image
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw ExportError.renderFailed
            }
            return try FileName.write(data, to: outputURL)
        case .gif:
            guard videoTrack != nil else { throw ExportError.noVideo }
            try await GIFExporter.export(asset: built.composition,
                                         timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: built.duration, preferredTimescale: 600)),
                                         size: .original, maxPixel: CGFloat(edit.maxDimension),
                                         videoComposition: videoComposition, fps: edit.gifFPS, to: outputURL)
            return outputURL
        case .mp4:
            let audioURL = stagingDirectory.appendingPathComponent("mix-\(UUID()).m4a")
            defer { try? FileManager.default.removeItem(at: audioURL) }
            let exportMix = try await WorkbenchEngine.prepareAudioForMP4(built.composition, mix: audioMix, temporaryURL: audioURL)
            let preset = AVAssetExportPresetHighestQuality
            guard let exporter = AVAssetExportSession(asset: built.composition, presetName: preset) else {
                throw ExportError.exportUnavailable
            }
            exporter.audioMix = exportMix
            exporter.videoComposition = videoComposition
            exporter.shouldOptimizeForNetworkUse = true
            if #available(macOS 15.0, *) { try await exporter.export(to: outputURL, as: .mp4) }
            else {
                exporter.outputURL = outputURL
                exporter.outputFileType = .mp4
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    exporter.exportAsynchronously {
                        if let error = exporter.error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
            }
            guard FileManager.default.fileExists(atPath: outputURL.path) else { throw ExportError.outputMissing }
            return outputURL
        }
    }

    private static func validate(_ edit: WorkbenchMCPEdit, clips: [WorkbenchMCPEdit.Clip], duration: Double,
                                 audioTrackCount: Int) throws {
        guard clips.count <= 500, clips.allSatisfy({ clip in
            let length = clip.end - clip.start
            return clip.start.isFinite && clip.end.isFinite && clip.start >= 0 && clip.end <= duration && length >= 0.05
                && (0...2).contains(clip.gain ?? 1) && (0...length).contains(clip.fadeIn ?? 0)
                && (0...length).contains(clip.fadeOut ?? 0)
        }) else {
            throw ExportError.invalid("clips must contain at most 500 finite source ranges (0.05s minimum), gains 0–2, and fades within each clip.")
        }
        guard clips.reduce(0, { $0 + $1.end - $1.start }) <= 3600 else {
            throw ExportError.invalid("Edited duration may not exceed 3600 seconds.")
        }
        guard edit.lanes.count <= audioTrackCount,
              Set(edit.lanes.map(\.trackIndex)).count == edit.lanes.count,
              edit.lanes.allSatisfy({ (0..<audioTrackCount).contains($0.trackIndex) && (0...2).contains($0.gain ?? 1) }) else {
            throw ExportError.invalid("lanes must use unique source track indexes and gains 0–2.")
        }
        guard edit.gains.count <= 2048, edit.gains.allSatisfy({ (0..<audioTrackCount).contains($0.trackIndex)
            && $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= duration
            && $0.gain.isFinite && (0...2).contains($0.gain) }) else {
            throw ExportError.invalid("gains must contain at most 2048 valid source-time audio ranges and gains 0–2.")
        }
        guard edit.focus.count <= 256, edit.focus.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end <= duration && $0.end > $0.start
            && (1...8).contains($0.zoom ?? 2) && $0.box.x.isFinite && $0.box.y.isFinite && $0.box.width.isFinite && $0.box.height.isFinite
            && $0.box.x >= 0 && $0.box.y >= 0 && $0.box.width > 0 && $0.box.height > 0 && $0.box.x + $0.box.width <= 1 && $0.box.y + $0.box.height <= 1 }) else {
            throw ExportError.invalid("focus ranges, normalized boxes, or zoom are invalid.")
        }
        guard edit.annotations.count <= 64, edit.annotations.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end <= duration && $0.end > $0.start }) else {
            throw ExportError.invalid("annotations must contain at most 64 valid source-time ranges.")
        }
        guard edit.subtitles.count <= 10_000, edit.subtitles.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= clips.reduce(0, { $0 + $1.end - $1.start }) && $0.text.count <= 500 }) else {
            throw ExportError.invalid("subtitles must use valid edited timeline ranges and text up to 500 characters.")
        }
        if let watermark = edit.watermark {
            guard watermark.text.count <= 200, (0...1).contains(watermark.opacity ?? 0.72) else {
                throw ExportError.invalid("watermark text must be at most 200 characters and opacity 0–1.")
            }
        }
        let timelineDuration = clips.reduce(0) { $0 + $1.end - $1.start }
        let voiceover = edit.voiceover.sorted { $0.start < $1.start }
        guard voiceover.count <= 64, voiceover.isEmpty || edit.format == .mp4,
              voiceover.allSatisfy({ cue in
                  cue.start.isFinite && cue.end.isFinite && cue.start >= 0
                      && cue.end - cue.start >= 0.05 && cue.end <= timelineDuration
                      && !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      && cue.text.count <= 500 && (0.6...1.8).contains(cue.rate ?? 1)
              }), zip(voiceover, voiceover.dropFirst()).allSatisfy({ $0.end <= $1.start }) else {
            throw ExportError.invalid("voiceover requires MP4 and up to 64 non-overlapping edited-time cues with nonempty text, 0.05s minimum, and rate 0.6–1.8.")
        }
        guard edit.frameTime.isFinite, edit.frameTime >= 0,
              edit.format != .frame || edit.frameTime < clips.reduce(0, { $0 + $1.end - $1.start }),
              (1...24).contains(edit.gifFPS), (64...1920).contains(edit.maxDimension) else {
            throw ExportError.invalid("frameTime, gifFPS (1–24), or maxDimension (64–1920) is invalid.")
        }
    }

    /// Gains are evaluated against each placed source clip, not `timelineTime(forSource:)`;
    /// this avoids WorkbenchDocument's first-match ambiguity after reorder/repeated source ranges.
    private static func makeAudioMix(document: WorkbenchDocument, audioTrackIDs: [CMPersistentTrackID],
                                    sourceGains: [WorkbenchMCPEdit.Gain]) -> AVAudioMix? {
        guard !audioTrackIDs.isEmpty else { return nil }
        let gainsByLane = Dictionary(grouping: sourceGains, by: \.trackIndex)
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioTrackIDs.enumerated().map { laneIndex, trackID in
            let params = AVMutableAudioMixInputParameters(track: nil)
            params.trackID = trackID
            let lane = document.lanes[laneIndex]
            var cursor = CMTime.zero
            for clip in document.clips {
                let sourceStart = CMTime(seconds: clip.sourceIn, preferredTimescale: 600)
                let sourceEnd = CMTime(seconds: clip.sourceOut, preferredTimescale: 600)
                let length = sourceEnd - sourceStart
                let clipStart = cursor
                cursor = cursor + length
                let fadeOutStart = clip.duration - clip.fadeOut
                var boundaries: Set<Double> = [0, clip.duration, clip.fadeIn, fadeOutStart]
                // Use the lower of the two fade envelopes. Insert the crossing for overlapping fades.
                if clip.fadeIn > fadeOutStart {
                    boundaries.insert(clip.duration * clip.fadeIn / (clip.fadeIn + clip.fadeOut))
                }
                let gains = (gainsByLane[laneIndex] ?? []).filter { $0.end > clip.sourceIn && $0.start < clip.sourceOut }
                for gain in gains {
                    boundaries.insert(max(0, gain.start - clip.sourceIn))
                    boundaries.insert(min(clip.duration, gain.end - clip.sourceIn))
                }
                let points = boundaries.sorted()
                for (start, end) in zip(points, points.dropFirst()) {
                    let range = CMTimeRange(start: clipStart + CMTimeMinimum(length, CMTime(seconds: start, preferredTimescale: 600)),
                                            end: clipStart + (end == clip.duration ? length : CMTimeMinimum(length, CMTime(seconds: end, preferredTimescale: 600))))
                    guard range.duration > .zero else { continue }
                    let sourceMidpoint = clip.sourceIn + (start + end) / 2
                    let gain = gains.last { $0.start <= sourceMidpoint && sourceMidpoint < $0.end }?.gain ?? 1
                    let base = lane.muted || clip.muted ? 0 : min(1, lane.volume * clip.volume * gain)
                    func volume(at offset: Double) -> Float {
                        let fadeIn = clip.fadeIn > 0 ? offset / clip.fadeIn : 1
                        let fadeOut = clip.fadeOut > 0 ? (clip.duration - offset) / clip.fadeOut : 1
                        return Float(base * max(0, min(1, fadeIn, fadeOut)))
                    }
                    params.setVolumeRamp(fromStartVolume: volume(at: start), toEndVolume: volume(at: end), timeRange: range)
                }
            }
            return params
        }
        return mix
    }

    private static func subtitleOverlay(_ subtitles: [WorkbenchMCPEdit.Subtitle], size: CGSize)
        -> (@Sendable (Double, CIImage) -> CIImage)? {
        guard !subtitles.isEmpty else { return nil }
        let renderer = SubtitleOverlay(size: size)
        return { time, image in
            guard let cue = subtitles.last(where: { $0.start <= time && time < $0.end }),
                  let overlay = renderer.image(for: cue.text) else { return image }
            let bounds = image.extent
            return overlay.transformed(by: CGAffineTransform(
                translationX: bounds.midX - overlay.extent.midX,
                y: bounds.minY + bounds.height * 0.06))
                .composited(over: image).cropped(to: bounds)
        }
    }

    private static func addVoiceover(_ cues: [WorkbenchMCPEdit.Voiceover], to composition: AVMutableComposition,
                                     stagingDirectory: URL) async throws {
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportError.exportUnavailable
        }
        let timelineEnd = composition.duration
        for cue in cues.sorted(by: { $0.start < $1.start }) {
            try Task.checkCancellation()
            if let voiceID = cue.voiceID, AVSpeechSynthesisVoice(identifier: voiceID) == nil {
                throw ExportError.invalid("voiceover.voiceID must identify an installed system voice.")
            }
            let url = stagingDirectory.appendingPathComponent("voice-\(UUID().uuidString).caf")
            _ = try await SubtitleTTS.synthesize(text: cue.text, provider: .system, voiceID: cue.voiceID,
                                                 rateMultiplier: cue.rate ?? 1, to: url)
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first else { throw ExportError.noTracks }
            let range = try await source.load(.timeRange)
            let start = CMTime(seconds: cue.start, preferredTimescale: 600)
            let end = CMTimeMinimum(timelineEnd, CMTime(seconds: cue.end, preferredTimescale: 600))
            let length = CMTimeMinimum(range.duration, end - start)
            guard length > .zero else { throw ExportError.invalid("Voiceover is outside the edit timeline.") }
            try track.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: source, at: start)
        }
    }

    // AVFoundation renders on background queues. Each bitmap uses its own context,
    // and the thread-safe cache bounds memory for long subtitle lists.
    private final class SubtitleOverlay: @unchecked Sendable {
        private let size: CGSize
        private let cache = NSCache<NSString, CIImage>()

        init(size: CGSize) {
            self.size = size
            cache.totalCostLimit = 12 * 1024 * 1024
        }

        func image(for text: String) -> CIImage? {
            let key = text as NSString
            if let cached = cache.object(forKey: key) { return cached }
            let width = Int(size.width * 0.86)
            let fontSize = max(8, min(size.width * 0.035, size.height * 0.075))
            let pad = ceil(fontSize * 0.35)
            guard CGFloat(width) > pad * 2 else { return nil }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            let attributed = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
            ])
            let textHeight = attributed.boundingRect(with: CGSize(width: CGFloat(width) - pad * 2,
                height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            let height = max(1, Int(ceil(min(textHeight + pad * 2, size.height * 0.55))))
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            context.cgContext.setFillColor(NSColor.black.withAlphaComponent(0.66).cgColor)
            context.cgContext.fill(rect)
            attributed.draw(with: rect.insetBy(dx: pad, dy: min(pad, CGFloat(height) / 4)),
                            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
            NSGraphicsContext.restoreGraphicsState()
            guard let image = rep.cgImage.map(CIImage.init(cgImage:)) else { return nil }
            cache.setObject(image, forKey: key, cost: width * height * 4)
            return image
        }
    }

    private static func srtText(_ subtitles: [WorkbenchMCPEdit.Subtitle]) -> String {
        subtitles.sorted { $0.start < $1.start }.enumerated().map { index, cue in
            "\(index + 1)\n\(srtTime(cue.start)) --> \(srtTime(cue.end))\n\(cue.text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " "))"
        }.joined(separator: "\n\n") + (subtitles.isEmpty ? "" : "\n")
    }

    private static func srtTime(_ seconds: Double) -> String {
        let millis = max(0, Int((seconds * 1000).rounded()))
        return String(format: "%02d:%02d:%02d,%03d", millis / 3_600_000, (millis / 60_000) % 60,
                      (millis / 1000) % 60, millis % 1000)
    }
}
