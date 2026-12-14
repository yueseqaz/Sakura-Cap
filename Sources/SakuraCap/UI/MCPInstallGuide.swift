// [INPUT]: 依赖 AppSettings、SettingsAppearance 与 AppKit 剪贴板。
// [OUTPUT]: 提供外部 MCP 客户端的接入方式选择、配置片段与一键复制。
// [POS]: 设置页「外部截图工具」的接入引导，把 app 路径与启动参数交给用户。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import SwiftUI

struct MCPInstallGuide: View {
    @StateObject private var state = MCPGuideState()

    enum Client: String, CaseIterable, Identifiable {
        case generic, claudeCode, claudeDesktop, cursor

        var id: String { rawValue }
        var label: String {
            switch self {
            case .generic: return L("通用")
            case .claudeCode: return "Claude Code"
            case .claudeDesktop: return "Claude Desktop"
            case .cursor: return "Cursor"
            }
        }

        var instruction: String {
            switch self {
            case .generic: return L("把 command 与 args 填到任意 stdio 客户端")
            case .claudeCode: return L("在终端运行命令")
            case .claudeDesktop, .cursor: return L("写入配置文件")
            }
        }
    }

    private var executable: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/SakuraCap").path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(L("接入方式")).frame(width: 112, alignment: .leading)
                Picker("", selection: $state.client) {
                    ForEach(Client.allCases) { client in
                        Text(client.label).tag(client)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
                Spacer(minLength: 0)
                Button(state.copied ? L("已复制") : L("复制配置")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    state.markCopied()
                }
                .disabled(state.copied)
            }

            Text(state.client.instruction)
                .font(SettingsAppearance.detailFont)
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
            if let hint = fileHint {
                Text(hint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                    .textSelection(.enabled)
            }

            Text(snippet)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(SettingsAppearance.color(SettingsAppearance.control)))

            Text(L("粘贴到客户端后重启它；Sakura-Cap 需要保持运行。"))
                .font(SettingsAppearance.detailFont)
                .foregroundStyle(SettingsAppearance.color(SettingsAppearance.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var fileHint: String? {
        switch state.client {
        case .generic, .claudeCode: return nil
        case .claudeDesktop: return "~/Library/Application Support/Claude/claude_desktop_config.json"
        case .cursor: return "~/.cursor/mcp.json"
        }
    }

    private var snippet: String {
        let escaped = executable
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        switch state.client {
        case .generic:
            return """
            {
              "command": "\(escaped)",
              "args": ["--mcp"]
            }
            """
        case .claudeCode:
            return "claude mcp add --transport stdio sakura-cap -- \"\(executable)\" --mcp"
        case .claudeDesktop, .cursor:
            return """
            {
              "mcpServers": {
                "sakura-cap": {
                  "command": "\(escaped)",
                  "args": ["--mcp"]
                }
              }
            }
            """
        }
    }
}

private final class MCPGuideState: ObservableObject {
    @Published var client: MCPInstallGuide.Client = .generic
    @Published private(set) var copied = false
    private var resetTask: Task<Void, Never>?

    func markCopied() {
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}
