// [INPUT]: 依赖 OCR/Barcode、帧协议与子进程管道。
// [OUTPUT]: 提供常驻短空闲 OCR worker 的启动、帧收发、失败重建、预热与退出。
// [POS]: OCR 的进程隔离层，避免 Vision E5RT 异常污染主进程。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import AppKit
import Darwin
import Foundation

/// Run Vision in a persistent copy of our signed executable, before AppKit startup.
/// Requests travel as raw pixel + JSON frames over pipes, with no temporary files.
enum OCRWorker {
    static let argument = "--sakura-ocr-worker"
    static let idleTimeout: TimeInterval = 25
    private static let requestTimeoutMs = 90_000

    private final class Connection {
        let process: Process
        let inputPipe: Pipe
        let outputPipe: Pipe
        let writeFD: Int32
        let readFD: Int32

        init(process: Process, inputPipe: Pipe, outputPipe: Pipe, writeFD: Int32, readFD: Int32) {
            self.process = process
            self.inputPipe = inputPipe
            self.outputPipe = outputPipe
            self.writeFD = writeFD
            self.readFD = readFD
        }
    }

    private static let stateLock = NSRecursiveLock()
    private static let idleQueue = DispatchQueue(label: "com.sakura.sakuracap.ocr-worker-idle")
    private static var connection: Connection?
    private static var requestID = 0
    private static var connectionGeneration = 0
    private static var idleWorkItem: DispatchWorkItem?

    // MARK: - Worker child mode

    /// Called before NSApplication and AppDelegate (including their prewarm).
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.count > 1, args[1] == argument else { return false }
        signal(SIGPIPE, SIG_IGN)
        runWorkerLoop()
        return true
    }

    private static func runWorkerLoop() {
        while true {
            // 空闲 25 秒自动退出，不长期占用内存与模型句柄。
            guard let length = OCRFrameIO.readLength(fd: STDIN_FILENO, timeoutMs: Int(idleTimeout * 1000)) else {
                exit(0)
            }
            guard length > 0, length <= OCRFrameIO.maxHeaderSize,
                  let headerData = OCRFrameIO.readExact(fd: STDIN_FILENO, count: length, timeoutMs: 10_000),
                  let header = try? JSONDecoder().decode(OCRWorkerRequestHeader.self, from: headerData) else {
                exit(0)
            }
            if header.kind == "shutdown" { exit(0) }

            let response: OCRWorkerResponse
            if header.kind == "recognize" || header.kind == "barcode" {
                guard let width = header.width, let height = header.height,
                      let bytesPerRow = header.bytesPerRow,
                      width > 0, height > 0, bytesPerRow >= width * 4 else {
                    response = failureResponse(id: header.id, failure(2, "Invalid OCR request dimensions"))
                    if !write(response) { exit(0) }
                    continue
                }
                let byteCount = bytesPerRow * height
                guard byteCount > 0, byteCount <= 256 * 1024 * 1024,
                      let pixelData = OCRFrameIO.readExact(fd: STDIN_FILENO, count: byteCount, timeoutMs: 30_000),
                      let image = makeImage(data: pixelData, width: width, height: height, bytesPerRow: bytesPerRow) else {
                    response = failureResponse(id: header.id, failure(2, "Cannot decode OCR input"))
                    if !write(response) { exit(0) }
                    continue
                }
                if header.kind == "recognize" {
                    switch OCR.recognizeInWorker(image) {
                    case .lines(let lines):
                        response = OCRWorkerResponse(id: header.id, lines: lines, codes: nil, error: nil)
                    case .failed(let error):
                        response = failureResponse(id: header.id, error)
                    }
                } else {
                    response = OCRWorkerResponse(id: header.id, lines: nil,
                                                 codes: Barcode.detectInWorker(image), error: nil)
                }
            } else {
                response = failureResponse(id: header.id, failure(3, "Unknown OCR request kind"))
            }
            if !write(response) { exit(0) }
        }
    }

    private static func makeImage(data: Data, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard data.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    private static func write(_ response: OCRWorkerResponse) -> Bool {
        guard let data = try? JSONEncoder().encode(response),
              data.count <= OCRFrameIO.maxResponseSize else { return false }
        return OCRFrameIO.writeAll(fd: STDOUT_FILENO, data: OCRFrameIO.lengthData(data.count))
            && OCRFrameIO.writeAll(fd: STDOUT_FILENO, data: data)
    }

    private static func failureResponse(id: Int, _ error: Error) -> OCRWorkerResponse {
        let ns = error as NSError
        return OCRWorkerResponse(id: id, lines: nil, codes: nil,
                                 error: OCRWorkerErrorPayload(domain: ns.domain, code: ns.code,
                                                              message: ns.localizedDescription))
    }

    // MARK: - Parent client

    static func recognize(_ image: CGImage) -> OCR.LinesOutcome {
        stateLock.lock()
        defer { stateLock.unlock() }
        cancelIdle()
        let generation = nextGeneration()
        var last: Error = failure(1, "OCR worker did not start")
        // A crash or E5RT initialization failure gets a genuinely fresh
        // runtime, rather than another request in the poisoned process.
        for attempt in 1...2 {
            do {
                let response = try send(kind: "recognize", image: image, generation: generation)
                if let lines = response.lines {
                    scheduleIdle(generation: generation)
                    if attempt > 1 { Log.app.notice("OCR worker 重建后成功") }
                    return .lines(lines)
                }
                throw failure(6, "Invalid OCR response")
            } catch {
                last = error
                Log.app.error("OCR worker attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                closeConnection()
            }
        }
        return .failed(last)
    }

    static func detectBarcodes(_ image: CGImage) -> [Barcode.Code] {
        stateLock.lock()
        defer { stateLock.unlock() }
        cancelIdle()
        let generation = nextGeneration()
        for attempt in 1...2 {
            do {
                let response = try send(kind: "barcode", image: image, generation: generation)
                scheduleIdle(generation: generation)
                return response.codes ?? []
            } catch {
                Log.app.error("Barcode worker attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                closeConnection()
            }
        }
        return []
    }

    static func shutdown() {
        stateLock.lock()
        defer { stateLock.unlock() }
        cancelIdle()
        connectionGeneration &+= 1
        closeConnection()
    }

    private static func nextGeneration() -> Int {
        connectionGeneration &+= 1
        return connectionGeneration
    }

    private static func cancelIdle() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
    }

    private static func scheduleIdle(generation: Int) {
        cancelIdle()
        let item = DispatchWorkItem {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard connectionGeneration == generation else { return }
            closeConnection()
        }
        idleWorkItem = item
        idleQueue.asyncAfter(deadline: .now() + idleTimeout, execute: item)
    }

    private static func ensureConnection() throws -> Connection {
        if let connection, connection.process.isRunning { return connection }
        closeConnection()
        signal(SIGPIPE, SIG_IGN)
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = [argument]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let conn = Connection(process: process, inputPipe: inputPipe, outputPipe: outputPipe,
                              writeFD: inputPipe.fileHandleForWriting.fileDescriptor,
                              readFD: outputPipe.fileHandleForReading.fileDescriptor)
        connection = conn
        return conn
    }

    private static func closeConnection() {
        guard let conn = connection else { return }
        connection = nil
        let pid = conn.process.processIdentifier
        try? conn.inputPipe.fileHandleForWriting.close()
        if conn.process.isRunning {
            conn.process.terminate()
            let deadline = Date().addingTimeInterval(0.5)
            while conn.process.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if conn.process.isRunning { kill(pid, SIGKILL) }
        }
        try? conn.outputPipe.fileHandleForReading.close()
    }

    private static func send(kind: String, image: CGImage, generation: Int) throws -> OCRWorkerResponse {
        let conn = try ensureConnection()
        guard let pixels = pixelPayload(from: image) else {
            throw failure(7, "Cannot encode OCR pixels")
        }
        requestID &+= 1
        let id = requestID
        let header = OCRWorkerRequestHeader(id: id, kind: kind,
                                            width: image.width, height: image.height,
                                            bytesPerRow: pixels.bytesPerRow)
        let headerData = try JSONEncoder().encode(header)
        guard headerData.count <= OCRFrameIO.maxHeaderSize else {
            throw failure(8, "OCR request header too large")
        }
        guard OCRFrameIO.writeAll(fd: conn.writeFD, data: OCRFrameIO.lengthData(headerData.count)),
              OCRFrameIO.writeAll(fd: conn.writeFD, data: headerData),
              OCRFrameIO.writeAll(fd: conn.writeFD, data: pixels.data) else {
            throw failure(9, "OCR worker pipe closed")
        }
        guard let length = OCRFrameIO.readLength(fd: conn.readFD, timeoutMs: requestTimeoutMs) else {
            throw failure(4, "OCR worker timed out")
        }
        guard length > 0, length <= OCRFrameIO.maxResponseSize,
              let responseData = OCRFrameIO.readExact(fd: conn.readFD, count: length, timeoutMs: 10_000) else {
            throw failure(10, "Invalid OCR worker response")
        }
        let response = try JSONDecoder().decode(OCRWorkerResponse.self, from: responseData)
        guard response.id == id else { throw failure(11, "Mismatched OCR worker response") }
        if let error = response.error {
            throw NSError(domain: error.domain, code: error.code,
                          userInfo: [NSLocalizedDescriptionKey: error.message])
        }
        return response
    }

    private static func pixelPayload(from image: CGImage) -> (data: Data, bytesPerRow: Int)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = ((width * 4 + 15) / 16) * 16
        let byteCount = bytesPerRow * height
        guard byteCount > 0, byteCount <= 256 * 1024 * 1024 else { return nil }
        var data = Data(count: byteCount)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(data: base, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? (data, bytesPerRow) : nil
    }

    private static func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SakuraCap.OCRWorker", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
