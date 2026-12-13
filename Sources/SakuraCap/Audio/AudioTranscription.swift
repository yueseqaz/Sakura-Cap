// [INPUT]: 依赖 SubtitleTranscriber、Speech 与 Foundation。
// [OUTPUT]: 提供音频转写状态模型（进行中/进度/文本/错误）。
// [POS]: 音频编辑器的语音转写入口，复用工作台的字幕识别管线。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Combine
import Foundation

/// 音频编辑器里的「转写」：直接识别录音文件，把结果汇成纯文本。
@MainActor
final class AudioTranscriptModel: ObservableObject {
    @Published private(set) var isTranscribing = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var text = ""
    @Published private(set) var error: String?

    func transcribe(url: URL, duration: Double) async {
        guard !isTranscribing else { return }
        isTranscribing = true
        progress = 0
        text = ""
        error = nil
        defer { isTranscribing = false }

        do {
            let total = max(0.1, duration)
            let cues = try await SubtitleTranscriber.recognize(audioURL: url, locale: .current) { seconds in
                let value = min(0.99, seconds / total)
                Task { @MainActor in self.progress = value }
            }
            let lines = cues
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else {
                error = L("转写完成，但没有识别到语音。")
                return
            }
            text = lines.joined(separator: "\n")
            progress = 1
        } catch {
            self.error = String(format: L("转写失败：%@"), error.localizedDescription)
        }
    }
}
