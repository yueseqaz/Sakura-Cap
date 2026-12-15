// [INPUT]: 依赖 Foundation/Darwin 与运行中的 Sakura-Cap 本地 Unix socket。
// [OUTPUT]: 提供 --mcp 模式下的 stdio MCP 服务（newline 分隔 JSON-RPC 2.0）。
// [POS]: 外部 MCP 客户端的协议入口；工具清单在此定义，调用转发给 app 内的 ScreenshotMCPService。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Darwin
import Foundation

typealias MCPJSON = [String: Any]

enum MCPServer {
    static let version = "0.1.0"
    static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    /// 独立进程入口：stdin 一行一条 JSON-RPC，stdout 只输出协议消息。
    static func run() -> Int32 {
        if CommandLine.arguments.contains("--version") {
            print("sakura-cap-mcp \(version)")
            return 0
        }
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let response = handle(line: Data(trimmed.utf8)) else { continue }
            FileHandle.standardOutput.write(response)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        return 0
    }

    /// 处理一条消息；通知（无 id）返回 nil。
    static func handle(line: Data) -> Data? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? MCPJSON else {
            return encode(error: (-32700, "Parse error"), id: NSNull())
        }
        guard let method = object["method"] as? String else { return nil }
        guard let id = object["id"], !(id is NSNull) else { return nil }
        let params = object["params"] as? MCPJSON ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let chosen = requested.flatMap { supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? supportedProtocolVersions[1]
            return encode(result: [
                "protocolVersion": chosen,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "sakura-cap", "version": version],
                "instructions": "Tools capture the screen, control recording, and edit video on this Mac. Call list_capture_targets before taking a screenshot or starting a recording unless the user already named a target.",
            ], id: id)
        case "ping":
            return encode(result: [:], id: id)
        case "tools/list":
            return encode(result: ["tools": toolDescriptors], id: id)
        case "tools/call":
            guard let name = params["name"] as? String else {
                return encode(error: (-32602, "tools/call needs a tool name"), id: id)
            }
            guard toolNames.contains(name) else {
                return encode(error: (-32602, "Unknown tool: \(name)"), id: id)
            }
            let arguments = params["arguments"] as? MCPJSON ?? [:]
            return encode(result: call(tool: name, arguments: arguments), id: id)
        default:
            return encode(error: (-32601, "Method not found: \(method)"), id: id)
        }
    }

    // MARK: - 本地桥接

    private static func toolError(_ code: String, _ message: String) -> MCPJSON {
        ["content": [["type": "text", "text": "\(code): \(message)"]], "isError": true]
    }

    static func socketPath() -> String {
        if let override = ProcessInfo.processInfo.environment["SAKURACAP_MCP_SOCKET"], !override.isEmpty {
            return override
        }
        return "/tmp/sakuracap-mcp-\(geteuid())/screen.sock"
    }

    private static func call(tool: String, arguments: MCPJSON) -> MCPJSON {
        let invalid = toolError("invalid_arguments", "Provide an object of tool arguments.")
        guard JSONSerialization.isValidJSONObject(arguments) else { return invalid }
        var params = arguments
        params["method"] = tool
        guard let request = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]),
              request.count <= 32 * 1024 else {
            return toolError("invalid_arguments", "Tool arguments exceed the request limit.")
        }

        let unavailable = toolError("app_unavailable",
            "Open Sakura-Cap and enable External MCP Tools in Settings → General (macOS 14 or later).")
        let path = socketPath()
        let directory = (path as NSString).deletingLastPathComponent
        var info = stat()
        guard lstat(directory, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_mode & 0o777) == 0o700,
              info.st_uid == geteuid() else {
            return unavailable
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return unavailable }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return toolError("bridge_error", "Socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            _ = pathBytes.withUnsafeBytes { memcpy(raw.baseAddress, $0.baseAddress, pathBytes.count) }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)

        let originalFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { return unavailable }
            var pollFd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pollFd, 1, 2000) > 0 else { return unavailable }
            var socketError: Int32 = 0
            var errorLength = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0,
                  socketError == 0 else { return unavailable }
        }
        _ = fcntl(fd, F_SETFL, originalFlags)

        let longRunning = ["stop_recording", "trim_video", "render_video", "join_videos", "transcribe_video"]
        let timeout: TimeInterval = longRunning.contains(tool) ? 600 : 90
        let deadline = Date().addingTimeInterval(timeout)

        var payload = request
        payload.append(0x0A)
        var sent = 0
        while sent < payload.count {
            let written = payload.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), payload.count - sent, 0) }
            if written <= 0 {
                if errno == EINTR { continue }
                return toolError("bridge_error", "Could not send the request to Sakura-Cap.")
            }
            sent += written
        }

        var response = Data()
        let newline = UInt8(0x0A)
        while true {
            if let end = response.firstIndex(of: newline) {
                response = response.prefix(upTo: end)
                break
            }
            let remainingMs = Int(deadline.timeIntervalSinceNow * 1000)
            guard remainingMs > 0 else {
                return toolError("bridge_error", "Sakura-Cap did not return a complete response.")
            }
            var pollFd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFd, 1, Int32(remainingMs))
            if ready < 0 {
                if errno == EINTR { continue }
                return toolError("bridge_error", "Sakura-Cap did not return a complete response.")
            }
            guard ready > 0 else {
                return toolError("bridge_error", "Sakura-Cap did not return a complete response.")
            }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let received = recv(fd, &chunk, chunk.count, 0)
            if received < 0 {
                if errno == EINTR { continue }
                return toolError("bridge_error", "Sakura-Cap did not return a complete response.")
            }
            guard received > 0 else {
                return toolError("bridge_error", "Sakura-Cap did not return a complete response.")
            }
            response.append(contentsOf: chunk[0..<received])
            if response.count > 32 * 1024 * 1024 {
                return toolError("bridge_error", "Sakura-Cap response is too large.")
            }
        }

        guard let reply = (try? JSONSerialization.jsonObject(with: response)) as? MCPJSON else {
            return toolError("bridge_error", "Sakura-Cap returned an invalid response.")
        }
        if let error = reply["error"] as? MCPJSON {
            return toolError(error["code"] as? String ?? "error", error["message"] as? String ?? "")
        }
        guard var result = reply["result"] as? MCPJSON else {
            return toolError("bridge_error", "Sakura-Cap returned no result.")
        }

        var content: [MCPJSON] = []
        if let encoded = result["image_base64"] {
            guard tool == "preview_screenshot",
                  let base64 = encoded as? String,
                  let data = Data(base64Encoded: base64), !data.isEmpty else {
                return toolError("bridge_error", "Sakura-Cap returned an invalid preview.")
            }
            result.removeValue(forKey: "image_base64")
            content.append(["type": "image", "data": base64, "mimeType": "image/jpeg"])
        }
        guard let resultData = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]),
              let resultText = String(data: resultData, encoding: .utf8) else {
            return toolError("bridge_error", "Could not encode the result.")
        }
        content.append(["type": "text", "text": resultText])
        return ["content": content, "structuredContent": result, "isError": false]
    }

    // MARK: - 编码

    private static func encode(result: MCPJSON, id: Any) -> Data? {
        serialize(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func encode(error: (code: Int, message: String), id: Any) -> Data? {
        serialize(["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message]])
    }

    private static func serialize(_ object: MCPJSON) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
