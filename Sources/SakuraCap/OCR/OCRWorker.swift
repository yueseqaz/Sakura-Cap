import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Run Vision in a fresh copy of our signed executable, before AppKit startup.
/// No shell, network service, or separately installed OCR tool is involved.
enum OCRWorker {
    static let argument = "--sakura-ocr-worker"

    private struct Reply: Codable {
        var text: String?
        var domain: String?
        var code: Int?
        var message: String?

        init(_ outcome: OCR.Outcome) {
            switch outcome {
            case .text(let value): text = value
            case .empty: text = ""
            case .failed(let error):
                let ns = error as NSError
                domain = ns.domain
                code = ns.code
                message = ns.localizedDescription
            }
        }

        var outcome: OCR.Outcome {
            if let text { return text.isEmpty ? .empty : .text(text) }
            return .failed(NSError(domain: domain ?? "SakuraCap.OCRWorker", code: code ?? 1,
                                   userInfo: [NSLocalizedDescriptionKey: message ?? "Invalid OCR worker response"]))
        }
    }

    /// Called before NSApplication and AppDelegate (including their prewarm).
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.count > 1, args[1] == argument else { return false }
        guard args.count == 4 else { return true }
        let input = URL(fileURLWithPath: args[2])
        let output = URL(fileURLWithPath: args[3])
        let outcome: OCR.Outcome
        if let source = CGImageSourceCreateWithURL(input as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            outcome = OCR.recognizeInWorker(image)
        } else {
            outcome = .failed(failure(2, "Cannot decode OCR input"))
        }
        do {
            try JSONEncoder().encode(Reply(outcome)).write(to: output, options: .atomic)
        } catch {
            Log.app.error("OCR worker response failed: \(error.localizedDescription, privacy: .public)")
        }
        return true
    }

    static func recognize(_ image: CGImage) -> OCR.Outcome {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sakura-ocr-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let input = directory.appendingPathComponent("input.png")
            let output = directory.appendingPathComponent("output.json")
            guard let destination = CGImageDestinationCreateWithURL(input as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw failure(3, "Cannot create OCR input")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw failure(3, "Cannot write OCR input") }

            var last: OCR.Outcome = .failed(failure(1, "OCR worker did not start"))
            // A crash or E5RT initialization failure gets a genuinely fresh
            // runtime, rather than another request in the poisoned process.
            for attempt in 1...2 {
                try? FileManager.default.removeItem(at: output)
                do {
                    last = try launch(input: input, output: output)
                } catch {
                    last = .failed(error)
                }
                if case .failed(let error) = last {
                    Log.app.error("OCR worker attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                } else {
                    return last
                }
            }
            return last
        } catch {
            return .failed(error)
        }
    }

    private static func launch(input: URL, output: URL) throws -> OCR.Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        process.arguments = [argument, input.path, output.path]
        // Do not use pipes: verbose framework diagnostics must not block OCR.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + 30) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            throw failure(4, "OCR worker timed out")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw failure(5, "OCR worker exited (\(process.terminationStatus))")
        }
        return try JSONDecoder().decode(Reply.self, from: Data(contentsOf: output)).outcome
    }

    private static func failure(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "SakuraCap.OCRWorker", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
