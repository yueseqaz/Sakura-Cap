import AVFoundation
import CryptoKit
import Foundation

struct TTSVoiceOption: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let language: String
    let qualityRank: Int

    var displayName: String {
        let qualitySuffix: String
        switch qualityRank {
        case 2: qualitySuffix = " · " + L("增强")
        case 1: qualitySuffix = " · " + L("优质")
        default: qualitySuffix = ""
        }
        return language.isEmpty ? "\(name)\(qualitySuffix)" : "\(name)\(qualitySuffix) (\(language))"
    }
}

struct XunfeiTTSConfig: Sendable, Hashable {
    let appID: String
    let apiSecret: String
    let apiKey: String
}

enum XunfeiVoices {
    static let customOptionID = "__custom__"
    static let defaultVoiceID = "xiaoyan"

    static let presets: [TTSVoiceOption] = [
        TTSVoiceOption(id: "xiaoyan", name: L("讯飞小燕（亲和女声）"), language: "zh-CN", qualityRank: 2),
        TTSVoiceOption(id: "aisjiuxu", name: L("讯飞许久（亲切男声）"), language: "zh-CN", qualityRank: 2),
        TTSVoiceOption(id: "aisxping", name: L("讯飞小萍（知性女声）"), language: "zh-CN", qualityRank: 2),
        TTSVoiceOption(id: "aisjinger", name: L("讯飞小婧（温暖女声）"), language: "zh-CN", qualityRank: 2),
        TTSVoiceOption(id: "aisbabyxu", name: L("讯飞许小宝（童声）"), language: "zh-CN", qualityRank: 1),
    ]

    static func isPreset(_ id: String) -> Bool {
        presets.contains { $0.id == id }
    }
}

/// 字幕配音（TTS）：支持系统 AVSpeechSynthesizer 离线合成与讯飞在线 WebSocket 合成，
/// 统一产出本地音频供工作台时间轴波形、混音试听与导出复用。
enum SubtitleTTS {
    enum TTSError: LocalizedError {
        case synthesisFailed
        case emptyAudio
        case missingCredentials
        case invalidEndpoint
        case remoteError(code: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .synthesisFailed: return L("语音合成失败")
            case .emptyAudio: return L("未生成有效语音")
            case .missingCredentials: return L("请先在设置中填写讯飞 APPID、APISecret 与 APIKey")
            case .invalidEndpoint: return L("讯飞 TTS 认证地址生成失败")
            case .remoteError(let code, let message):
                let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return detail.isEmpty
                    ? String(format: L("讯飞语音返回错误（%d）"), code)
                    : String(format: L("讯飞语音返回错误（%d）：%@"), code, detail)
            }
        }
    }

    private struct CacheKey: Hashable, Sendable {
        let provider: String
        let voiceID: String
        let rateBucket: Int
        let text: String

        init(provider: TTSProvider, voiceID: String, rateMultiplier: Double, text: String) {
            self.provider = provider.rawValue
            self.voiceID = voiceID
            self.rateBucket = Int((rateMultiplier * 100).rounded())
            self.text = text
        }
    }

    @MainActor
    private static var synthesisCache: [CacheKey: (url: URL, duration: Double)] = [:]

    private static var cacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sakuracap-tts-cache", isDirectory: true)
    }

    static func preferredFileExtension(for provider: TTSProvider) -> String {
        provider == .xunfei ? "wav" : "caf"
    }

    static func availableVoices(for provider: TTSProvider = .system) -> [TTSVoiceOption] {
        if provider == .xunfei { return XunfeiVoices.presets }
        let currentLang = Locale.current.language.languageCode?.identifier ?? ""
        let mapped = AVSpeechSynthesisVoice.speechVoices().map { voice in
            let rank: Int
            switch voice.quality {
            case .premium: rank = 2
            case .enhanced: rank = 1
            default: rank = 0
            }
            return TTSVoiceOption(id: voice.identifier, name: voice.name,
                                  language: voice.language, qualityRank: rank)
        }
        return mapped.sorted { a, b in
            let aLocal = !currentLang.isEmpty && a.language.hasPrefix(currentLang)
            let bLocal = !currentLang.isEmpty && b.language.hasPrefix(currentLang)
            if aLocal != bLocal { return aLocal }
            if a.qualityRank != b.qualityRank { return a.qualityRank > b.qualityRank }
            if a.language != b.language { return a.language < b.language }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func defaultVoiceID(for provider: TTSProvider = .system) -> String {
        availableVoices(for: provider).first?.id ?? (provider == .xunfei ? XunfeiVoices.defaultVoiceID : "")
    }

    static func speechRate(forMultiplier multiplier: Double) -> Float {
        let clamped = Float(max(0.6, min(1.8, multiplier)))
        let base = AVSpeechUtteranceDefaultSpeechRate
        let raw = base * clamped
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, raw))
    }

    /// 将单句文本合成为本地音频文件（系统为 CAF，讯飞为 16kHz PCM WAV），返回实际时长（秒）。
    static func synthesize(text: String,
                           provider: TTSProvider = .system,
                           voiceID: String?,
                           rateMultiplier: Double,
                           xunfeiConfig: XunfeiTTSConfig? = nil,
                           to url: URL) async throws -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TTSError.emptyAudio }
        try? FileManager.default.removeItem(at: url)

        let resolvedVoice = (voiceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVoice = resolvedVoice.isEmpty ? defaultVoiceID(for: provider) : resolvedVoice
        let cacheKey = CacheKey(provider: provider, voiceID: effectiveVoice, rateMultiplier: rateMultiplier, text: trimmed)

        if let cached = await cachedEntry(for: cacheKey),
           FileManager.default.fileExists(atPath: cached.url.path) {
            do {
                try FileManager.default.copyItem(at: cached.url, to: url)
                return cached.duration
            } catch {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let duration: Double
        switch provider {
        case .system:
            duration = try await synthesizeSystem(text: trimmed, voiceID: resolvedVoice, rateMultiplier: rateMultiplier, to: url)
        case .xunfei:
            guard let config = xunfeiConfig else { throw TTSError.missingCredentials }
            duration = try await XunfeiTTSSession.synthesize(text: trimmed,
                                                             voiceID: effectiveVoice,
                                                             rateMultiplier: rateMultiplier,
                                                             config: config,
                                                             to: url)
        }

        await storeCachedEntry(from: url, duration: duration, extension: url.pathExtension, key: cacheKey)
        return duration
    }

    @MainActor
    private static func cachedEntry(for key: CacheKey) -> (url: URL, duration: Double)? {
        synthesisCache[key]
    }

    @MainActor
    private static func storeCachedEntry(from url: URL, duration: Double, extension ext: String, key: CacheKey) {
        guard duration > 0.01 else { return }
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let suffix = ext.isEmpty ? "wav" : ext
        let cachedURL = cacheDirectory.appendingPathComponent("\(UUID().uuidString).\(suffix)")
        if (try? FileManager.default.copyItem(at: url, to: cachedURL)) != nil {
            if let old = synthesisCache[key] {
                try? FileManager.default.removeItem(at: old.url)
            }
            synthesisCache[key] = (cachedURL, duration)
        }
    }

    private static func synthesizeSystem(text: String, voiceID: String?, rateMultiplier: Double, to url: URL) async throws -> Double {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceID, !voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
            utterance.voice = voice
        } else if let langVoice = AVSpeechSynthesisVoice(language: Locale.current.identifier) {
            utterance.voice = langVoice
        }
        utterance.rate = speechRate(forMultiplier: rateMultiplier)

        return try await withCheckedThrowingContinuation { continuation in
            let session = SynthesisFileSession(url: url, continuation: continuation)
            session.start(utterance: utterance)
        }
    }

    @MainActor
    private static var previewSynthesizer: AVSpeechSynthesizer?
    @MainActor
    private static var previewPlayer: AVAudioPlayer?
    @MainActor
    private static var previewDelegate: PreviewPlayerDelegate?
    @MainActor
    private static var previewTask: Task<Void, Never>?

    @MainActor
    static func preview(text: String,
                        provider: TTSProvider = .system,
                        voiceID: String?,
                        rateMultiplier: Double,
                        xunfeiConfig: XunfeiTTSConfig? = nil,
                        onStateChange: (@MainActor (_ active: Bool, _ error: Error?) -> Void)? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStateChange?(false, nil)
            return
        }
        stopPreview()

        if provider == .system {
            let synth = AVSpeechSynthesizer()
            let utterance = AVSpeechUtterance(string: trimmed)
            if let voiceID, !voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
                utterance.voice = voice
            } else if let langVoice = AVSpeechSynthesisVoice(language: Locale.current.identifier) {
                utterance.voice = langVoice
            }
            utterance.rate = speechRate(forMultiplier: rateMultiplier)
            let delegate = PreviewPlayerDelegate {
                previewSynthesizer = nil
                previewDelegate = nil
                onStateChange?(false, nil)
            }
            synth.delegate = delegate
            previewDelegate = delegate
            previewSynthesizer = synth
            onStateChange?(true, nil)
            synth.speak(utterance)
            return
        }

        onStateChange?(true, nil)
        previewTask = Task { @MainActor in
            let tempURL = cacheDirectory.appendingPathComponent("preview-\(UUID().uuidString).wav")
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            do {
                _ = try await synthesize(text: trimmed,
                                         provider: .xunfei,
                                         voiceID: voiceID,
                                         rateMultiplier: rateMultiplier,
                                         xunfeiConfig: xunfeiConfig,
                                         to: tempURL)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return
                }
                let player = try AVAudioPlayer(contentsOf: tempURL)
                let delegate = PreviewPlayerDelegate {
                    previewPlayer = nil
                    previewDelegate = nil
                    try? FileManager.default.removeItem(at: tempURL)
                    onStateChange?(false, nil)
                }
                player.delegate = delegate
                previewDelegate = delegate
                previewPlayer = player
                player.prepareToPlay()
                if !player.play() {
                    previewPlayer = nil
                    previewDelegate = nil
                    try? FileManager.default.removeItem(at: tempURL)
                    onStateChange?(false, TTSError.synthesisFailed)
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: tempURL)
                onStateChange?(false, nil)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                onStateChange?(false, error)
            }
        }
    }

    @MainActor
    static func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewSynthesizer?.stopSpeaking(at: .immediate)
        previewSynthesizer = nil
        previewPlayer?.stop()
        previewPlayer = nil
        previewDelegate = nil
    }

    /// Reads normalized 0...1 amplitude peaks from a synthesized audio file for timeline waveform rendering.
    static func waveformPeaks(from url: URL, bucketSeconds: Double = 1.0 / 20.0) async -> [Float] {
        await Task.detached(priority: .utility) { () -> [Float] in
            guard let file = try? AVAudioFile(forReading: url) else { return [] }
            let format = file.processingFormat
            let samplesPerBucket = max(1, Int(format.sampleRate * max(0.005, bucketSeconds)))
            let chunkFrames: AVAudioFrameCount = 4096
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { return [] }

            var peaks: [Float] = []
            var acc: Float = 0
            var count = 0
            while true {
                buffer.frameLength = 0
                do {
                    try file.read(into: buffer)
                } catch {
                    break
                }
                let frameCount = Int(buffer.frameLength)
                guard frameCount > 0, let channelData = buffer.floatChannelData else { break }
                let channels = Int(format.channelCount)
                for frame in 0..<frameCount {
                    var samplePeak: Float = 0
                    for ch in 0..<channels {
                        let v = abs(channelData[ch][frame])
                        if v > samplePeak { samplePeak = v }
                    }
                    if samplePeak > acc { acc = samplePeak }
                    count += 1
                    if count >= samplesPerBucket {
                        peaks.append(acc)
                        acc = 0
                        count = 0
                    }
                }
            }
            if count > 0 { peaks.append(acc) }
            let normalize = max(0.001, peaks.max() ?? 1)
            return peaks.map { min(1, $0 / normalize) }
        }.value
    }
}

private final class SynthesisFileSession: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Double, Error>?
    private var audioFile: AVAudioFile?
    private var totalFrames: AVAudioFramePosition = 0
    private var sampleRate: Double = 22050
    private var writeError: Error?

    init(url: URL, continuation: CheckedContinuation<Double, Error>) {
        self.url = url
        self.continuation = continuation
        super.init()
        self.synthesizer.delegate = self
    }

    func start(utterance: AVSpeechUtterance) {
        // Keep a strong reference to `self` via the callback/delegate until settled.
        synthesizer.write(utterance) { [self] buffer in
            self.handleBuffer(buffer)
        }
    }

    private func handleBuffer(_ buffer: AVAudioBuffer) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            return
        }
        guard let pcm = buffer as? AVAudioPCMBuffer else {
            lock.unlock()
            return
        }
        if pcm.frameLength == 0 {
            lock.unlock()
            finishIfNeeded()
            return
        }
        do {
            if audioFile == nil {
                sampleRate = max(1, pcm.format.sampleRate)
                audioFile = try AVAudioFile(forWriting: url,
                                            settings: pcm.format.settings,
                                            commonFormat: pcm.format.commonFormat,
                                            interleaved: pcm.format.isInterleaved)
            }
            try audioFile?.write(from: pcm)
            totalFrames += AVAudioFramePosition(pcm.frameLength)
        } catch {
            writeError = error
            lock.unlock()
            finishIfNeeded()
            return
        }
        lock.unlock()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishIfNeeded()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishIfNeeded()
    }

    private func finishIfNeeded() {
        lock.lock()
        guard let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        audioFile = nil
        let err = writeError
        let frames = totalFrames
        let rate = sampleRate
        lock.unlock()

        synthesizer.delegate = nil
        if let err {
            try? FileManager.default.removeItem(at: url)
            cont.resume(throwing: err)
            return
        }
        let duration = Double(frames) / max(1, rate)
        guard duration > 0.01 else {
            try? FileManager.default.removeItem(at: url)
            cont.resume(throwing: SubtitleTTS.TTSError.emptyAudio)
            return
        }
        cont.resume(returning: duration)
    }
}

private final class PreviewPlayerDelegate: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private var onFinish: (@MainActor () -> Void)?

    init(onFinish: @escaping @MainActor () -> Void) {
        self.onFinish = onFinish
    }

    private func notify() {
        let handler = onFinish
        onFinish = nil
        guard let handler else { return }
        Task { @MainActor in handler() }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { notify() }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) { notify() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { notify() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { notify() }
}

private enum XunfeiTTSSession {
    private static let host = "tts-api.xfyun.cn"
    private static let path = "/v2/tts"
    private static let sampleRate: UInt32 = 16000

    private struct RequestPayload: Encodable {
        struct Common: Encodable { let app_id: String }
        struct Business: Encodable {
            let aue = "raw"
            let auf = "audio/L16;rate=16000"
            let vcn: String
            let tte = "UTF8"
            let speed: Int
            let volume = 50
            let pitch = 50
        }
        struct DataPart: Encodable {
            let status = 2
            let text: String
        }
        let common: Common
        let business: Business
        let data: DataPart
    }

    private struct ResponseFrame: Decodable {
        struct Payload: Decodable {
            let audio: String?
            let status: Int?
        }
        let code: Int
        let message: String?
        let data: Payload?
    }

    static func synthesize(text: String,
                           voiceID: String,
                           rateMultiplier: Double,
                           config: XunfeiTTSConfig,
                           to url: URL) async throws -> Double {
        let wsURL = try makeSignedURL(config: config)
        let speed = max(0, min(100, Int((50.0 * rateMultiplier).rounded())))
        let payload = RequestPayload(
            common: .init(app_id: config.appID),
            business: .init(vcn: voiceID.isEmpty ? XunfeiVoices.defaultVoiceID : voiceID, speed: speed),
            data: .init(text: Data(text.utf8).base64EncodedString())
        )
        let bodyData = try JSONEncoder().encode(payload)
        guard let jsonText = String(data: bodyData, encoding: .utf8) else {
            throw SubtitleTTS.TTSError.synthesisFailed
        }

        let request = URLRequest(url: wsURL, timeoutInterval: 20)
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()

        let pcmData = try await withTaskCancellationHandler {
            try await task.send(.string(jsonText))
            var collected = Data()
            while true {
                try Task.checkCancellation()
                let message = try await task.receive()
                let rawData: Data
                switch message {
                case .string(let s):
                    rawData = Data(s.utf8)
                case .data(let d):
                    rawData = d
                @unknown default:
                    continue
                }
                let frame = try JSONDecoder().decode(ResponseFrame.self, from: rawData)
                guard frame.code == 0 else {
                    throw SubtitleTTS.TTSError.remoteError(code: frame.code, message: frame.message ?? "")
                }
                if let audioB64 = frame.data?.audio, !audioB64.isEmpty,
                   let chunk = Data(base64Encoded: audioB64) {
                    collected.append(chunk)
                }
                if frame.data?.status == 2 {
                    break
                }
            }
            task.cancel(with: .normalClosure, reason: nil)
            return collected
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }

        let bytesPerSecond = Double(sampleRate) * 2.0
        let duration = Double(pcmData.count) / bytesPerSecond
        guard duration > 0.01 else {
            throw SubtitleTTS.TTSError.emptyAudio
        }

        var wav = makeWAVHeader(pcmByteCount: pcmData.count, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
        wav.append(pcmData)
        try wav.write(to: url, options: .atomic)
        return duration
    }

    private static func makeSignedURL(config: XunfeiTTSConfig) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let dateString = formatter.string(from: Date())

        let signatureOrigin = "host: \(host)\ndate: \(dateString)\nGET \(path) HTTP/1.1"
        let key = SymmetricKey(data: Data(config.apiSecret.utf8))
        let signatureData = HMAC<SHA256>.authenticationCode(for: Data(signatureOrigin.utf8), using: key)
        let signature = Data(signatureData).base64EncodedString()

        let authorizationOrigin = "api_key=\"\(config.apiKey)\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"\(signature)\""
        let authorization = Data(authorizationOrigin.utf8).base64EncodedString()

        var components = URLComponents()
        components.scheme = "wss"
        components.host = host
        components.path = path
        components.queryItems = [
            URLQueryItem(name: "authorization", value: authorization),
            URLQueryItem(name: "date", value: dateString),
            URLQueryItem(name: "host", value: host),
        ]
        guard let url = components.url else {
            throw SubtitleTTS.TTSError.invalidEndpoint
        }
        return url
    }

    private static func makeWAVHeader(pcmByteCount: Int, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        let dataSize = UInt32(truncatingIfNeeded: pcmByteCount)
        let riffSize = dataSize &+ 36
        let blockAlign = channels &* (bitsPerSample / 8)
        let byteRate = sampleRate &* UInt32(blockAlign)

        var header = Data(capacity: 44)
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }

        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(riffSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))                                // PCM subchunk size
        appendLE(UInt16(1))                                 // PCM audio format
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize)
        return header
    }
}
