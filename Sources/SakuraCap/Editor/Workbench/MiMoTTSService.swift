// [INPUT]: 依赖 URLSession 的 HTTPS 请求与 AVAudioFile 的音频验证。
// [OUTPUT]: 提供 MiMo 配置、预置音色与字幕 WAV 合成。
// [POS]: 工作台的 MiMo 在线语音边界，供 SubtitleTTS 调用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AVFoundation
import Foundation

struct MiMoTTSConfig: Sendable, Hashable {
    let apiKey: String
    var style: String = ""
}

enum MiMoVoices {
    static let defaultVoiceID = "mimo_default"
    static let presets: [TTSVoiceOption] = [
        .init(id: defaultVoiceID, name: L("MiMo 默认"), language: "", qualityRank: 0),
        .init(id: "冰糖", name: L("冰糖（女声）"), language: "zh-CN", qualityRank: 0),
        .init(id: "茉莉", name: L("茉莉（女声）"), language: "zh-CN", qualityRank: 0),
        .init(id: "苏打", name: L("苏打（男声）"), language: "zh-CN", qualityRank: 0),
        .init(id: "白桦", name: L("白桦（男声）"), language: "zh-CN", qualityRank: 0),
        .init(id: "Mia", name: "Mia", language: "en-US", qualityRank: 0),
        .init(id: "Chloe", name: "Chloe", language: "en-US", qualityRank: 0),
        .init(id: "Milo", name: "Milo", language: "en-US", qualityRank: 0),
        .init(id: "Dean", name: "Dean", language: "en-US", qualityRank: 0),
    ]

    static func resolvedID(_ id: String) -> String {
        presets.contains { $0.id == id } ? id : defaultVoiceID
    }
}

/// Official contract: https://mimo.mi.com/docs/zh-CN/api/audio/tts-post
enum MiMoTTSService {
    static let model = "mimo-v2.5-tts"
    static let endpoint = URL(string: "https://api.xiaomimimo.com/v1/chat/completions")!

    private struct Request: Encodable {
        struct Message: Encodable { let role: String; let content: String }
        struct Audio: Encodable { let format = "wav"; let voice: String }
        let model = MiMoTTSService.model
        let messages: [Message]
        let audio: Audio
        let stream = false
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                struct Audio: Decodable { let data: String }
                let audio: Audio?
            }
            let message: Message
            let finish_reason: String?
        }
        struct Failure: Decodable { let message: String? }
        let choices: [Choice]?
        let error: Failure?
    }

    static func synthesize(text: String, voiceID: String, rateMultiplier: Double,
                           config: MiMoTTSConfig, to url: URL,
                           session: URLSession = .shared) async throws -> Double {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw SubtitleTTS.TTSError.missingCredentials }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SubtitleTTS.TTSError.emptyAudio }
        var messages: [Request.Message] = []
        let style = config.style.trimmingCharacters(in: .whitespacesAndNewlines)
        // MiMo controls pace through instructions, rather than a numeric speed field.
        let rate = max(0.6, min(1.8, rateMultiplier.isFinite ? rateMultiplier : 1))
        var instructions = style
        if abs(rate - 1) > 0.001 {
            let pace = String(format: "Speak at %.2f times the normal speaking pace.",
                              locale: Locale(identifier: "en_US_POSIX"), rate)
            instructions += (instructions.isEmpty ? "" : "\n") + pace
        }
        if !instructions.isEmpty { messages.append(.init(role: "user", content: instructions)) }
        messages.append(.init(role: "assistant", content: text))
        let payload = Request(messages: messages, audio: .init(voice: MiMoVoices.resolvedID(voiceID)))
        var request = URLRequest(url: endpoint, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "api-key")
        request.httpBody = try JSONEncoder().encode(payload)
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw SubtitleTTS.TTSError.invalidResponse }
        let decoded = try? JSONDecoder().decode(Response.self, from: data)
        guard (200..<300).contains(http.statusCode), decoded?.error == nil else {
            let message = (decoded?.error?.message ?? "")
                .replacingOccurrences(of: key, with: "•••")
            throw SubtitleTTS.TTSError.remoteError(code: http.statusCode, message: String(message.prefix(400)))
        }
        guard let decoded else { throw SubtitleTTS.TTSError.invalidResponse }
        guard let choice = decoded.choices?.first else { throw SubtitleTTS.TTSError.emptyAudio }
        guard choice.finish_reason == nil || choice.finish_reason == "stop" else {
            throw SubtitleTTS.TTSError.incompleteAudio
        }
        guard let encoded = choice.message.audio?.data,
              let audio = Data(base64Encoded: encoded), !audio.isEmpty else {
            throw SubtitleTTS.TTSError.emptyAudio
        }
        // A successful JSON response can still contain unusable audio.
        guard audio.count > 44, audio.prefix(4) == Data("RIFF".utf8),
              audio.subdata(in: 8..<12) == Data("WAVE".utf8) else {
            throw SubtitleTTS.TTSError.invalidResponse
        }
        do {
            try audio.write(to: url, options: .atomic)
            let file = try AVAudioFile(forReading: url)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            guard duration.isFinite, duration > 0.01 else { throw SubtitleTTS.TTSError.emptyAudio }
            try Task.checkCancellation()
            return duration
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
