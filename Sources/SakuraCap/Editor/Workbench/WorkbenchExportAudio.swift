// [INPUT]: 工作台合成的时间轴与轨道音量设置。
// [OUTPUT]: 把多条音轨混成一条双声道导出音轨。
// [POS]: 界面与 MCP 的 MP4 导出共用，供仅播放单音轨的播放器使用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AVFoundation

extension WorkbenchEngine {
    enum ExportAudioError: LocalizedError {
        case renderFailed

        var errorDescription: String? { L("无法混合导出音轨") }
    }

    /// Apply the existing track mix, then replace the separate tracks with one sharing track.
    /// The caller keeps the temporary audio file alive until video export completes.
    static func prepareAudioForMP4(_ composition: AVMutableComposition, mix: AVAudioMix?,
                                   temporaryURL: URL) async throws -> AVAudioMix? {
        let tracks = composition.tracks(withMediaType: .audio)
        guard tracks.count > 1 else { return mix }
        try await renderMixedAudio(composition, tracks: tracks, mix: mix, to: temporaryURL)

        let mixedAsset = AVURLAsset(url: temporaryURL)
        guard let source = try await mixedAsset.loadTracks(withMediaType: .audio).first else {
            throw ExportAudioError.renderFailed
        }
        let range = try await source.load(.timeRange)
        let duration = CMTimeMinimum(range.duration, composition.duration - range.start)
        guard duration > .zero,
              let target = composition.addMutableTrack(withMediaType: .audio,
                                                        preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ExportAudioError.renderFailed
        }
        try target.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: source, at: range.start)
        for track in tracks { composition.removeTrack(track) }
        return nil
    }

    nonisolated private static func renderMixedAudio(_ asset: AVAsset, tracks: [AVAssetTrack],
                                                      mix: AVAudioMix?, to url: URL) async throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.audioMix = mix
        output.alwaysCopiesSampleData = false
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        guard reader.canAdd(output), writer.canAdd(input) else { throw ExportAudioError.renderFailed }
        reader.add(output)
        writer.add(input)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard reader.startReading() else { throw reader.error ?? ExportAudioError.renderFailed }
        guard writer.startWriting() else { throw writer.error ?? ExportAudioError.renderFailed }
        writer.startSession(atSourceTime: .zero)
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? ExportAudioError.renderFailed }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.append(buffer) else { throw writer.error ?? ExportAudioError.renderFailed }
        }
        guard reader.status == .completed else { throw reader.error ?? ExportAudioError.renderFailed }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ExportAudioError.renderFailed }
    }
}
