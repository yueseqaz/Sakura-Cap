// [INPUT]: 依赖系统 AVSpeechSynthesizer、MiMoTTSService 与本地音频文件。
// [OUTPUT]: 提供字幕合成、试听、音色目录与波形缓存。
// [POS]: 工作台配音统一入口，连接系统离线语音与 MiMo 在线语音。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AVFoundation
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

enum SubtitleTTS {
    enum TTSError: LocalizedError {
        case synthesisFailed
        case emptyAudio
        case missingCredentials
        case invalidResponse
        case incompleteAudio
        case remoteError(code: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .synthesisFailed: return L("语音合成失败")
            case .emptyAudio: return L("未生成有效语音")
            case .missingCredentials: return L("请先在设置中填写 MiMo API Key")
            case .invalidResponse: return L("MiMo 返回的音频格式无效")
            case .incompleteAudio: return L("MiMo 未返回完整语音，请缩短字幕后重试")
            case .remoteError(let code, let message):
                let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return detail.isEmpty
                    ? String(format: L("MiMo 语音返回错误（%d）"), code)
                    : String(format: L("MiMo 语音返回错误（%d）：%@"), code, detail)
            }
        }
    }

    private struct CacheKey: Hashable, Sendable {
        let provider: String
        let voiceID: String
        let rateBucket: Int
        let text: String
        let model: String
        let style: String

        init(provider: TTSProvider, voiceID: String, rateMultiplier: Double, text: String, mimoConfig: MiMoTTSConfig?) {
            self.provider = provider.rawValue
            self.voiceID = voiceID
            self.rateBucket = Int((rateMultiplier * 100).rounded())
            self.text = text
            self.model = provider == .mimo ? MiMoTTSService.model : "system"
            self.style = provider == .mimo ? (mimoConfig?.style ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
    }

    @MainActor
    private static var synthesisCache: [CacheKey: (url: URL, duration: Double)] = [:]

    private static var cacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sakuracap-tts-cache", isDirectory: true)
    }

    static func preferredFileExtension(for provider: TTSProvider) -> String {
        provider == .mimo ? "wav" : "caf"
    }

    static func availableVoices(for provider: TTSProvider = .system) -> [TTSVoiceOption] {
        if provider == .mimo { return MiMoVoices.presets }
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
        availableVoices(for: provider).first?.id ?? (provider == .mimo ? MiMoVoices.defaultVoiceID : "")
    }

    static func speechRate(forMultiplier multiplier: Double) -> Float {
        let clamped = Float(max(0.6, min(1.8, multiplier)))
        let base = AVSpeechUtteranceDefaultSpeechRate
        let raw = base * clamped
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, raw))
    }

    /// 合成本地音频并返回实际时长；系统输出 CAF，MiMo 输出 WAV。
    static func synthesize(text: String,
                           provider: TTSProvider = .system,
                           voiceID: String?,
                           rateMultiplier: Double,
                           mimoConfig: MiMoTTSConfig? = nil,
                           to url: URL,
                           session: URLSession = .shared) async throws -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TTSError.emptyAudio }
        try? FileManager.default.removeItem(at: url)

        if provider == .mimo, mimoConfig?.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw TTSError.missingCredentials
        }
        try Task.checkCancellation()
        let resolvedVoice = (voiceID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVoice = provider == .mimo ? MiMoVoices.resolvedID(resolvedVoice)
            : (resolvedVoice.isEmpty ? defaultVoiceID(for: provider) : resolvedVoice)
        let rate = max(0.6, min(1.8, rateMultiplier.isFinite ? rateMultiplier : 1))
        let cacheKey = CacheKey(provider: provider, voiceID: effectiveVoice, rateMultiplier: rate, text: trimmed, mimoConfig: mimoConfig)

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
            duration = try await synthesizeSystem(text: trimmed, voiceID: resolvedVoice, rateMultiplier: rate, to: url)
        case .mimo:
            guard let config = mimoConfig else { throw TTSError.missingCredentials }
            duration = try await MiMoTTSService.synthesize(text: trimmed,
                                                         voiceID: effectiveVoice,
                                                         rateMultiplier: rate,
                                                         config: config,
                                                         to: url,
                                                         session: session)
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
                        mimoConfig: MiMoTTSConfig? = nil,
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
                                         provider: provider,
                                         voiceID: voiceID,
                                         rateMultiplier: rateMultiplier,
                                         mimoConfig: mimoConfig,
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
