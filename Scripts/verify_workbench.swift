// [INPUT]: 依赖工作台生产代码、URLProtocol 响应夹具与原生媒体框架。
// [OUTPUT]: 验证水印撤销、视频导出、MiMo 协议和设置隔离。
// [POS]: 由 verify_chat_appearance.sh 编译的工作台回归组。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import AVFoundation
import SwiftUI

private final class MiMoFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var payload = Data()
    private static var status = 200
    private static var recorded: [URLRequest] = []

    static func respond(status: Int = 200, data: Data) {
        lock.lock()
        defer { lock.unlock() }
        self.status = status
        payload = data
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = captured.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let length = stream.read(&buffer, maxLength: buffer.count)
                guard length > 0 else { break }
                data.append(contentsOf: buffer.prefix(length))
            }
            captured.httpBody = data
        }
        Self.lock.lock()
        Self.recorded.append(captured)
        let data = Self.payload
        let status = Self.status
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
enum WorkbenchChecks {
    private static var count = 0
    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        count += 1
    }

    static func run() async throws -> Int {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workbench-checks-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        verifySettings()
        try verifyOutputDirectory(in: directory)
        let audioURL = directory.appendingPathComponent("fixture.wav")
        try makeAudio(at: audioURL)
        try await verifyShareAudioMix(audioURL: audioURL, directory: directory)
        try await verifyMiMo(audioURL: audioURL, directory: directory)
        try await verifyWatermark(audioURL: audioURL, directory: directory)
        try await verifyMCPExports(source: directory.appendingPathComponent("source.mov"), directory: directory)
        print("Workbench / MiMo regressions passed: \(count) assertions")
        return count
    }

    private static func verifyOutputDirectory(in root: URL) throws {
        let domain = "com.sakura.output-directory-checks.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let output = root.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let settings = AppSettings(defaults: defaults)
        var picks = 0
        let first = OutputDirectoryPicker.ensureDirectory(settings: settings) {
            picks += 1
            return output
        }
        check(first == output && picks == 1, "The first save asks for and uses the selected output folder")
        let reloaded = AppSettings(defaults: defaults)
        let second = OutputDirectoryPicker.ensureDirectory(settings: reloaded) {
            picks += 1
            return nil
        }
        check(second?.path == output.path && picks == 1, "A later launch reuses the saved folder without asking")

        let source = root.appendingPathComponent("input.wav")
        let originalData = Data("original".utf8)
        try originalData.write(to: source)
        reloaded.outputDirectory = source
        let cancelled = OutputDirectoryPicker.ensureDirectory(settings: reloaded) { nil }
        check(cancelled == nil && reloaded.outputDirectory == source, "An invalid location requires a new selection and cancellation preserves the setting")
        let replacement = OutputDirectoryPicker.ensureDirectory(settings: reloaded) { output }
        check(replacement == output && reloaded.outputDirectory == output, "A file in place of a folder can be repaired and the replacement is saved")

        let model = WorkbenchViewModel(url: source)
        let preferred = model.exportURL(in: output, ext: "m4a")
        check(preferred.deletingLastPathComponent().path == output.path && preferred.pathExtension == "m4a",
              "Edited audio uses the output folder and the matching extension, even for WAV input")
        try originalData.write(to: preferred)
        let secondOutput = model.exportURL(in: output, ext: "m4a")
        let newData = Data("new".utf8)
        let written = try FileName.write(newData, to: preferred)
        check(written == secondOutput && written.lastPathComponent.hasSuffix(" 2.m4a"),
              "Export path generation and binary saves both choose a new name for collisions")
        let preserved = try Data(contentsOf: preferred)
        check(preserved == originalData, "Saving another export leaves existing output intact")
    }

    private static func verifySettings() {
        let domain = "com.sakura.workbench-checks.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("xunfei", forKey: "ttsProvider")
        defaults.set("retired-app", forKey: "ttsXunfeiAppID")
        defaults.set("retired-key", forKey: "ttsXunfeiAPIKey.b64")
        defaults.set("retired-secret", forKey: "ttsXunfeiAPISecret.b64")
        defaults.set("xiaoyan", forKey: "ttsXunfeiVoice")
        let settings = AppSettings(defaults: defaults)
        check(settings.ttsProvider == .mimo, "Retired online provider must move to MiMo")
        check(settings.mimoTTSConfig == nil, "Retired credentials must never become a MiMo key")
        for key in ["ttsXunfeiAppID", "ttsXunfeiAPIKey.b64", "ttsXunfeiAPISecret.b64", "ttsXunfeiVoice"] {
            check(defaults.object(forKey: key) == nil, "Retired voice settings must be removed")
        }
        settings.ttsMiMoAPIKey = "fixture-only-key"
        settings.ttsMiMoVoice = "茉莉"
        settings.ttsMiMoStyle = "自然温柔"
        check(defaults.string(forKey: "ttsMiMoAPIKey.b64") == Data(settings.ttsMiMoAPIKey.utf8).base64EncodedString(),
              "MiMo must use the existing local obfuscated credential convention")
        let reloaded = AppSettings(defaults: defaults)
        check(reloaded.mimoTTSConfig == MiMoTTSConfig(apiKey: "fixture-only-key", style: "自然温柔"),
              "MiMo credentials and style must survive settings reload")
        check(reloaded.ttsMiMoVoice == "茉莉", "MiMo voice must survive settings reload")
        reloaded.ttsMiMoAPIKey = ""
        check(defaults.object(forKey: "ttsMiMoAPIKey.b64") == nil, "Clearing authentication must remove the key")
        defaults.set("system", forKey: "ttsProvider")
        AppSettings.migrateTTSSettings(in: defaults)
        check(defaults.string(forKey: "ttsProvider") == "system", "Migration must preserve system offline speech")
        check(TTSProvider.allCases.map(\.rawValue) == ["system", "mimo"], "Only system and MiMo may be selectable")
        check(SubtitleTTS.preferredFileExtension(for: .mimo) == "wav", "MiMo timeline files must be WAV")
        check(SubtitleTTS.preferredFileExtension(for: .system) == "caf", "System timeline files must remain CAF")
        check(Set(MiMoVoices.presets.map(\.id)).count == 9, "Official voice IDs must be unique and complete")
        check(MiMoVoices.resolvedID("xiaoyan") == "mimo_default", "Unknown retired voices must use MiMo's default")
    }

    private static func makeAudio(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24000)!
        buffer.frameLength = 24000
        for index in 0..<24000 {
            buffer.floatChannelData![0][index] = sin(Float(index) * 2 * .pi * 440 / 24000) * 0.25
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24000,
                                      AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                      AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    private static func verifyShareAudioMix(audioURL: URL, directory: URL) async throws {
        let asset = AVURLAsset(url: audioURL)
        let source = try await asset.loadTracks(withMediaType: .audio)[0]
        let composition = AVMutableComposition()
        let first = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let second = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let half = CMTime(value: 1, timescale: 2)
        let range = CMTimeRange(start: .zero, duration: half)
        try first.insertTimeRange(range, of: source, at: .zero)
        try second.insertTimeRange(range, of: source, at: half)
        let muted = AVMutableAudioMixInputParameters(track: first)
        muted.setVolume(0, at: .zero)
        let mix = AVMutableAudioMix()
        mix.inputParameters = [muted]
        let url = directory.appendingPathComponent("mixed-share-audio.m4a")
        let exportMix = try await WorkbenchEngine.prepareAudioForMP4(composition, mix: mix, temporaryURL: url)
        check(exportMix == nil && composition.tracks(withMediaType: .audio).count == 1,
              "MP4 export uses one audio track without applying the mix again")
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        check(format.sampleRate == 48_000 && format.channelCount == 2, "Mixdown uses 48 kHz stereo")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        func peak(at seconds: Double) throws -> Float {
            file.framePosition = AVAudioFramePosition(seconds * format.sampleRate)
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            return samples.map { abs($0) }.max() ?? 0
        }
        let firstPeak = try peak(at: 0.15)
        let secondPeak = try peak(at: 0.65)
        check(firstPeak < 0.01, "Mixdown respects the muted first track")
        check(secondPeak > 0.05, "Audible content on the second track survives with its timing")
    }

    private static func response(audio: String, finishReason: String = "stop") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": finishReason,
            "message": ["role": "assistant", "audio": ["data": audio]]]]])
    }

    private static func verifyMiMo(audioURL: URL, directory: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MiMoFixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let audio = try Data(contentsOf: audioURL)
        MiMoFixtureProtocol.respond(data: try response(audio: audio.base64EncodedString()))
        let config = MiMoTTSConfig(apiKey: "fixture-only-key", style: "自然温柔")
        let destination = directory.appendingPathComponent("synthesized.wav")
        let duration = try await SubtitleTTS.synthesize(text: "  协议与缓存回归  ", provider: .mimo,
            voiceID: "茉莉", rateMultiplier: 1.25, mimoConfig: config, to: destination, session: session)
        check(abs(duration - 1) < 0.001, "Timing must come from decoded audio, not requested pace")
        let savedAudio = try Data(contentsOf: destination)
        check(savedAudio == audio, "Returned WAV must reach the timeline without losing audio bytes")
        let request = MiMoFixtureProtocol.requests.last!
        check(request.url?.absoluteString == "https://api.xiaomimimo.com/v1/chat/completions", "Use the official endpoint")
        check(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "api-key") == config.apiKey,
              "Use MiMo API-key authentication")
        check(request.value(forHTTPHeaderField: "Content-Type") == "application/json", "Send JSON")
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        check(body["model"] as? String == "mimo-v2.5-tts", "Use the requested TTS model")
        check(body["stream"] as? Bool == false, "Timeline generation must request complete audio")
        let messages = body["messages"] as! [[String: String]]
        check(messages.last == ["role": "assistant", "content": "协议与缓存回归"],
              "Speak the caption in the assistant message, with no style instruction appended")
        check(messages.first?["role"] == "user" && messages.first?["content"]?.contains("自然温柔") == true,
              "Style belongs in the user message")
        check(messages.first?["content"]?.contains("1.25 times") == true && body["speed"] == nil,
              "MiMo pace uses instructions rather than an unsupported speed field")
        let output = body["audio"] as! [String: String]
        check(output == ["format": "wav", "voice": "茉莉"], "Send official voice IDs and WAV output")
        let beforeCache = MiMoFixtureProtocol.requests.count
        _ = try await SubtitleTTS.synthesize(text: "协议与缓存回归", provider: .mimo,
            voiceID: "茉莉", rateMultiplier: 1.25, mimoConfig: config,
            to: directory.appendingPathComponent("cached.wav"), session: session)
        check(MiMoFixtureProtocol.requests.count == beforeCache, "Identical synthesis must reuse local audio")
        for (index, changed) in [MiMoTTSConfig(apiKey: config.apiKey, style: "新闻播报"), config].enumerated() {
            _ = try await SubtitleTTS.synthesize(text: "协议与缓存回归", provider: .mimo,
                voiceID: index == 0 ? "茉莉" : "苏打", rateMultiplier: 1.25, mimoConfig: changed,
                to: directory.appendingPathComponent("variant-\(index).wav"), session: session)
        }
        check(MiMoFixtureProtocol.requests.count == beforeCache + 2, "Voice and style must each invalidate audio cache")
        do {
            _ = try await SubtitleTTS.synthesize(text: "协议与缓存回归", provider: .mimo,
                voiceID: "茉莉", rateMultiplier: 1.25, to: directory.appendingPathComponent("no-key.wav"), session: session)
            preconditionFailure("Cleared authentication must not be bypassed by cached audio")
        } catch { check(error is SubtitleTTS.TTSError, "Missing credentials must produce a local TTS error") }
        check(MiMoFixtureProtocol.requests.count == beforeCache + 2, "Missing credentials must not contact MiMo")
        let failures: [(Int, Data)] = [
            (401, try JSONSerialization.data(withJSONObject: ["error": ["message": "Invalid key: fixture-only-key"]])),
            (429, Data("temporarily limited".utf8)),
            (200, try response(audio: audio.base64EncodedString(), finishReason: "length")),
            (200, try response(audio: "invalid-base64")),
            (200, try response(audio: Data("not audio".utf8).base64EncodedString())),
            (200, Data("{}".utf8)),
            (200, Data("not JSON".utf8)),
        ]
        for (status, data) in failures {
            MiMoFixtureProtocol.respond(status: status, data: data)
            let url = directory.appendingPathComponent("failure-\(UUID()).wav")
            do {
                _ = try await MiMoTTSService.synthesize(text: "failure", voiceID: "冰糖", rateMultiplier: 1,
                                                       config: config, to: url, session: session)
                preconditionFailure("Invalid or incomplete audio must fail")
            } catch {
                check(!error.localizedDescription.contains(config.apiKey), "Service errors must redact credentials")
                check(!FileManager.default.fileExists(atPath: url.path), "Failure must not leave a playable-looking audio file")
            }
        }
        let peaks = await SubtitleTTS.waveformPeaks(from: destination)
        check(!peaks.isEmpty && peaks.allSatisfy { (0...1).contains($0) }, "MiMo WAV must produce timeline waveforms")
    }

    private static func makeVideo(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360])
        writer.add(input)
        check(writer.startWriting(), "Video fixture writer must start")
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<20 {
            for _ in 0..<200 where !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            check(input.isReadyForMoreMediaData, "Video fixture writer must become ready")
            var optional: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &optional)
            let buffer = optional!
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 640, height: 360,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(CGColor(gray: 0.12, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            check(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)),
                  "Video fixture frames must be accepted")
        }
        input.markAsFinished()
        await writer.finishWriting()
        check(writer.status == .completed, "Video fixture must finish")
    }

    private static func verifyMCPExports(source: URL, directory: URL) async throws {
        let sourceBytes = try Data(contentsOf: source)
        func export(_ json: String) async throws -> URL {
            let edit = try JSONDecoder().decode(WorkbenchMCPEdit.self, from: Data(json.utf8))
            return try await WorkbenchMCPExport.export(edit, sourceURL: source, stagingDirectory: directory) { _, _, _ in
                preconditionFailure("This fixture does not use annotations")
            }
        }

        let clips = """
            [{"start":1,"end":1.5},{"start":0,"end":0.5}]
            """
        let cue = """
            [{"start":0.1,"end":0.5,"text":"MCP subtitle"}]
            """
        let mp4 = try await export("""
            {"format":"mp4","clips":\(clips),"subtitles":\(cue)}
            """)
        let asset = AVURLAsset(url: mp4)
        let duration = try await asset.load(.duration).seconds
        check(abs(duration - 1) < 0.05, "MCP should render two reordered half-second clips")
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let active = try await generator.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image
        let inactive = try await generator.image(at: CMTime(seconds: 0.7, preferredTimescale: 600)).image
        func brightPixels(_ image: CGImage) -> Int {
            let rep = NSBitmapImageRep(cgImage: image)
            return stride(from: 0, to: image.height, by: 2).reduce(0) { count, y in
                count + stride(from: 0, to: image.width, by: 2).filter { x in
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.redComponent > 0.7 && color.greenComponent > 0.7 && color.blueComponent > 0.7
                }.count
            }
        }
        check(brightPixels(active) > brightPixels(inactive) + 20, "Subtitle-only MP4 must burn captions during the cue")

        let frame = try await export(#"{"format":"frame"}"#)
        let png = NSBitmapImageRep(data: try Data(contentsOf: frame))
        check(png?.pixelsWide == 640 && png?.pixelsHigh == 360, "MCP PNG frames preserve video size")
        let gif = try await export("""
            {"format":"gif","clips":\(clips),"gifFPS":5,"maxDimension":96}
            """)
        let animation = NSBitmapImageRep(data: try Data(contentsOf: gif))
        check(animation?.pixelsWide == 96 && animation?.pixelsHigh == 54, "MCP GIF must honor the exact size cap")
        check((animation?.value(forProperty: .frameCount) as? Int ?? 0) > 1, "MCP GIF must contain multiple frames")
        let srt = try await export("""
            {"format":"srt","clips":\(clips),"subtitles":\(cue)}
            """)
        let captions = try String(contentsOf: srt, encoding: .utf8)
        check(captions == "1\n00:00:00,100 --> 00:00:00,500\nMCP subtitle\n", "MCP SRT must use edited seconds")
        if let voice = AVSpeechSynthesisVoice(language: "en-US") {
            let voiceover = try await export("""
                {"format":"mp4","voiceover":[{"start":0,"end":1.5,"text":"Hello","voiceID":"\(voice.identifier)"}]}
                """)
            let dubbed = AVURLAsset(url: voiceover)
            let tracks = try await dubbed.loadTracks(withMediaType: .audio)
            check(tracks.count == 1, "MCP voiceover adds a separate audio track to a silent video")
        }
        if #available(macOS 14.0, *) {
            try await verifyMCPMediaService(source: source, directory: directory)
        }
        let sourceAfterExport = try Data(contentsOf: source)
        check(sourceBytes == sourceAfterExport, "MCP rendering must preserve the source bytes")
    }

    @available(macOS 14.0, *)
    private static func verifyMCPMediaService(source: URL, directory: URL) async throws {
        let settings = AppSettings.shared
        let savedDirectory = settings.outputDirectory
        settings.outputDirectory = directory
        defer { settings.outputDirectory = savedDirectory }
        let service = ScreenshotMCPService()
        func call(_ arguments: [String: Any]) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: arguments)
            let request = try JSONDecoder().decode(ScreenshotMCPRequest.self, from: data)
            return try await service.execute(request)
        }
        let second = directory.appendingPathComponent("second.mov")
        try FileManager.default.copyItem(at: source, to: second)
        let firstID = try await call(["method": "open_video", "filename": source.lastPathComponent])["video_id"] as! String
        let secondID = try await call(["method": "open_video", "filename": second.lastPathComponent])["video_id"] as! String
        let joined = try await call(["method": "join_videos", "segments": [
            ["video_id": firstID, "start": 0.5, "end": 1.0],
            ["video_id": secondID, "start": 0.0, "end": 1.0],
        ]])
        let joinedID = joined["video_id"] as! String
        let metadata = try await call(["method": "inspect_video", "video_id": joinedID])
        check(abs((metadata["duration_seconds"] as? Double ?? 0) - 1.5) < 0.05, "Joined output is registered on the edited timeline")
        let gif = try await call(["method": "render_video", "video_id": joinedID,
                                  "edit": ["format": "gif", "gifFPS": 4, "maxDimension": 96]])
        check(gif["video_id"] == nil && FileManager.default.fileExists(atPath: gif["path"] as! String),
              "GIF export must return a file without trying to register it as an editable video")
        let link = directory.appendingPathComponent("link.mov")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        do {
            _ = try await call(["method": "open_video", "filename": link.lastPathComponent])
            preconditionFailure("A symlink must not register as video media")
        } catch let error as ScreenshotMCPError {
            check(error.code == "video_missing", "A symlink is rejected before it is opened")
        }
    }

    private static func bluePixelCount(_ image: CGImage) -> Int {
        let rep = NSBitmapImageRep(cgImage: image)
        var result = 0
        for y in stride(from: 0, to: image.height, by: 2) {
            for x in stride(from: 0, to: image.width, by: 2) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.blueComponent > 0.45 && color.blueComponent > color.redComponent * 2 { result += 1 }
            }
        }
        return result
    }

    private static func verifyWatermark(audioURL: URL, directory: URL) async throws {
        let source = directory.appendingPathComponent("source.mov")
        try await makeVideo(at: source)
        let model = WorkbenchViewModel(url: source)
        let host = NSHostingView(rootView: WorkbenchView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); model.player.pause() }
        for _ in 0..<300 where model.appliedTimeline == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        check(model.loadState == .ready && model.appliedTimeline != nil, "Production workbench must load the fixture")
        check(model.selection != nil, "A video clip is initially selected")
        model.chooseWatermark(.single)
        check(model.selection == .watermark, "Adding watermark must expose its editor despite a selected clip")
        model.updateWatermark(\.text, to: "Sakura")
        model.updateWatermark(\.text, to: "Sakura-Cap test")
        model.undo()
        check(model.watermark?.text == "Sakura-Cap", "Continuous text edits must undo as one action")
        model.redo()
        model.updateWatermark(\.colorHex, to: "#1565FF")
        model.undo()
        check(model.watermark?.colorHex == "#FFFFFF" && model.watermark?.text == "Sakura-Cap test",
              "Color undo must preserve edited text")
        model.redo()
        model.setWatermarkColorEditing(true)
        for color in ["#FF9500", "#AF52DE", "#007AFF"] { model.updateWatermark(\.colorHex, to: color) }
        check(model.watermark?.colorHex == "#007AFF", "Watermark palette drag updates the production model continuously")
        model.setWatermarkColorEditing(false)
        model.undo()
        check(model.watermark?.colorHex == "#1565FF", "A full video watermark color gesture undoes in one step")
        model.redo()
        model.setWatermarkColorEditing(true)
        model.updateWatermark(\.colorHex, to: "#34C759")
        model.setWatermarkColorEditing(false)
        model.undo()
        check(model.watermark?.colorHex == "#007AFF", "Adjacent color gestures remain independent even within 700 ms")
        model.undo()
        check(model.watermark?.colorHex == "#1565FF", "A second undo restores the color before both gestures")
        model.updateWatermark(\.scale, to: 1.5)
        model.updateWatermark(\.position, to: .center)
        model.updateWatermark(\.opacity, to: 1)
        check(model.watermark?.colorHex == "#1565FF" && model.watermark?.text == "Sakura-Cap test",
              "Independent controls must preserve one another's current values")
        model.selection = model.document.clips.first.map { .clip($0.id) }
        model.selectWatermark()
        check(model.selection == .watermark, "Existing watermark must be reachable from any selected clip")
        model.removeWatermark()
        check(model.selection == nil && model.watermark == nil, "Removing watermark must clear its selection")
        model.undo()
        check(model.watermark?.text == "Sakura-Cap test" && model.watermark?.colorHex == "#1565FF",
              "Undo removal must restore the whole watermark")
        model.selectWatermark()
        model.chooseWatermark(.tiled)
        check(model.watermark?.text == "Sakura-Cap test" && model.watermark?.colorHex == "#1565FF",
              "Changing watermark mode must preserve content and color")
        model.chooseWatermark(.single)
        model.document.ttsSegments = [.init(cueID: UUID(), sourceStart: 0, audioPath: audioURL.path, duration: 1)]
        model.refreshOverlays()
        let playerItem = model.player.currentItem!
        check(playerItem.videoComposition != nil, "Editing must install the watermark on the live player item")
        let playerPreview = AVAssetImageGenerator(asset: playerItem.asset)
        playerPreview.videoComposition = playerItem.videoComposition
        let liveFrame = try await playerPreview.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        check(bluePixelCount(liveFrame) > 100, "The actual player preview must contain the edited blue watermark")
        if let folder = ProcessInfo.processInfo.environment["SAKURA_UI_SNAPSHOTS"] {
            let destination = URL(fileURLWithPath: folder).appendingPathComponent("watermark-preview-frame.png")
            try NSBitmapImageRep(cgImage: liveFrame).representation(using: .png, properties: [:])!.write(to: destination)
        }
        let asset = AVURLAsset(url: source)
        let video = try await asset.loadTracks(withMediaType: .video).first!
        let built = try await WorkbenchEngine.build(asset: asset, document: model.document, videoSource: video, audioSources: [])
        check(built.ttsTrackID != nil, "MiMo-compatible WAV must enter the real timeline audio track")
        let preview = AVAssetImageGenerator(asset: built.composition)
        preview.videoComposition = WorkbenchEngine.videoComposition(document: model.document, base: built.composition,
                                                                    renderSize: CGSize(width: 640, height: 360))
        let previewImage = try await preview.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        let previewBlue = bluePixelCount(previewImage)
        check(previewBlue > 100, "Video preview must render the custom blue watermark")
        let exporter = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetHighestQuality)!
        exporter.videoComposition = WorkbenchEngine.videoComposition(document: model.document, base: built.composition,
                                                                      renderSize: CGSize(width: 640, height: 360))
        exporter.audioMix = WorkbenchEngine.audioMix(document: model.document, audioTrackIDs: built.audioTrackIDs,
                                                    ttsTrackID: built.ttsTrackID)
        exporter.outputURL = directory.appendingPathComponent("export.mp4")
        exporter.outputFileType = .mp4
        await exporter.export()
        check(exporter.status == .completed, "Video with custom watermark and speech audio must export")
        let exported = AVURLAsset(url: exporter.outputURL!)
        let exportedAudio = try await exported.loadTracks(withMediaType: .audio)
        check(exportedAudio.count == 1, "Export must include the synthesized audio track")
        let generator = AVAssetImageGenerator(asset: exported)
        let frame = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        let exportedBlue = bluePixelCount(frame)
        check(exportedBlue > 100 && abs(Double(exportedBlue - previewBlue)) / Double(previewBlue) < 0.35,
              "Encoded video must preserve the watermark seen in preview")
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let colorButton = descendants(host).compactMap { $0 as? ColorPickerButton }.first!
        check(colorButton.selectedColor.hexString == "#1565FF", "SwiftUI watermarks use the shared AppKit palette entry")
        colorButton.performClick(nil)
        try await Task.sleep(nanoseconds: 80_000_000)
        check(colorButton.popover?.contentViewController?.view is ColorPaletteView, "Video color control opens the same palette as images")
        colorButton.closePalette()
        saveSnapshot(host, name: "watermark-editor")
        var panel = PanelView(viewModel: PanelViewModel(controller: RecordingController()))
        let domain = "com.sakura.workbench-preview.\(UUID())"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = AppSettings(defaults: defaults)
        settings.ttsProvider = .mimo
        panel.settings = settings
        panel.viewModel.settingsSection = "tts"
        let settingsHost = NSHostingView(rootView: panel)
        window.contentView = settingsHost
        try await Task.sleep(nanoseconds: 200_000_000)
        window.contentView?.layoutSubtreeIfNeeded()
        saveSnapshot(settingsHost, name: "mimo-settings")
    }

    private static func saveSnapshot(_ view: NSView, name: String) {
        guard let folder = ProcessInfo.processInfo.environment["SAKURA_UI_SNAPSHOTS"],
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
