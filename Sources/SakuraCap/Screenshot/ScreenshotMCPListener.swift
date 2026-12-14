// [INPUT]: 本机 MCP helper 的单行 JSON 请求。
// [OUTPUT]: 在 Sakura-Cap 进程内执行截图命令并返回结果。
// [POS]: 截图模块的 Unix socket 桥接，仅在本地自动化启用时受理。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Darwin
import Foundation
import Network

@MainActor
final class ScreenshotMCPListener {
    private static let limit = 32 * 1024
    private let service = ScreenshotMCPService()
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var idleClearTask: Task<Void, Never>?
    private var enabled = false

    func attach(recordingController: RecordingController) {
        service.attach(recordingController: recordingController)
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        guard enabled else {
            service.clear()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            return
        }
        guard listener == nil else { return }
        do {
            let directory = "/tmp/sakuracap-mcp-\(geteuid())"
            if mkdir(directory, 0o700) < 0, errno != EEXIST { throw POSIXError(.EIO) }
            var info = stat()
            guard lstat(directory, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else {
                throw POSIXError(.EACCES)
            }
            let path = directory + "/screen.sock"
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), unlink(path) == 0 else {
                    throw POSIXError(.EACCES)
                }
            }
            let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
            parameters.requiredLocalEndpoint = .unix(path: path)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard case .failed(let error) = state, let listener, self?.listener === listener else { return }
                    Log.app.error("Screenshot MCP listener failed: \(error.localizedDescription, privacy: .public)")
                    listener.cancel()
                    self?.listener = nil
                }
            }
            listener.start(queue: .main)
        } catch {
            Log.app.error("Screenshot MCP setup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 12 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .cancelled, .failed: self?.close(id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        receive(connection, accumulated: Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 10 * 60) { [weak self, weak connection] in
            guard let connection, self?.connections[id] === connection else { return }
            self?.close(id)
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.limit + 1 - accumulated.count) {
            [weak self, weak connection] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connections[ObjectIdentifier(connection)] === connection else { return }
                var request = accumulated
                if let data { request.append(data) }
                if let newline = request.firstIndex(of: 10), newline <= Self.limit {
                    Task { await self.handle(Data(request[..<newline]), on: connection) }
                } else if error != nil || isComplete || request.count > Self.limit {
                    self.close(ObjectIdentifier(connection))
                } else {
                    self.receive(connection, accumulated: request)
                }
            }
        }
    }

    private func handle(_ data: Data, on connection: NWConnection) async {
        let id = ObjectIdentifier(connection)
        guard connections[id] === connection else { return }
        idleClearTask?.cancel()
        idleClearTask = nil
        let reply: [String: Any]
        do {
            guard enabled else { throw ScreenshotMCPError("automation_disabled", "Enable External MCP Tools in Sakura-Cap Settings → General.") }
            let request = try JSONDecoder().decode(ScreenshotMCPRequest.self, from: data)
            reply = ["result": try await service.execute(request)]
        } catch let error as ScreenshotMCPError {
            reply = ["error": ["code": error.code, "message": error.message]]
        } catch {
            reply = ["error": ["code": "invalid_request", "message": "Screenshot operation failed. Check the arguments and app permissions."]]
        }
        guard connections[id] === connection, var response = try? JSONSerialization.data(withJSONObject: reply) else {
            close(id)
            return
        }
        response.append(10)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close(id) }
        })
    }

    private func close(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)?.cancel()
        guard connections.isEmpty else { return }
        scheduleIdleClear()
    }

    /// 客户端不再调用时释放截图资产：截图是整幅位图，留在内存里等于白占。
    /// 连接是按请求建立的，所以不能一断开就清；等一段空闲再清。
    private func scheduleIdleClear() {
        idleClearTask?.cancel()
        idleClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self, self.connections.isEmpty else { return }
            self.service.clear()
            Log.app.debug("MCP 空闲，已释放截图与视频资产")
        }
    }
}
