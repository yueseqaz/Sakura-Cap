// [INPUT]: 依赖 Foundation 与 Darwin 的管道读写。
// [OUTPUT]: 定义常驻 OCR worker 的帧协议、请求/响应结构与超时读写工具。
// [POS]: 主进程与 --sakura-ocr-worker 子进程之间的二进制管道契约。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Foundation
import Darwin

struct OCRWorkerRequestHeader: Codable {
    let id: Int
    let kind: String
    let width: Int?
    let height: Int?
    let bytesPerRow: Int?
}

struct OCRWorkerErrorPayload: Codable {
    let domain: String
    let code: Int
    let message: String
}

struct OCRWorkerResponse: Codable {
    var id: Int
    var lines: [OCR.Line]?
    var codes: [Barcode.Code]?
    var error: OCRWorkerErrorPayload?
}

enum OCRFrameIO {
    static let maxHeaderSize = 256 * 1024
    static let maxResponseSize = 16 * 1024 * 1024

    static func lengthData(_ length: Int) -> Data {
        var value = UInt32(clamping: length).bigEndian
        return Data(bytes: &value, count: 4)
    }

    static func decodeLength(_ data: Data) -> Int? {
        guard data.count == 4 else { return nil }
        let bytes = [UInt8](data)
        return Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
    }

    /// 从桌面 fd 读取精确字节数；可选绝对超时（毫秒）。返回 nil 表示 EOF、出错或超时。
    static func readExact(fd: Int32, count: Int, timeoutMs: Int? = nil) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        var offset = 0
        let deadline: UInt64? = timeoutMs.map {
            DispatchTime.now().uptimeNanoseconds + UInt64(max(0, $0)) * 1_000_000
        }
        while offset < count {
            if let deadline {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadline { return nil }
                let remainingNs = deadline - now
                let ms = Int32(min(UInt64(Int32.max), (remainingNs / 1_000_000) + 1))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, ms)
                if ready == 0 { return nil }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
            }
            var n: ssize_t = 0
            data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { n = -1; return }
                n = Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if n > 0 {
                offset += Int(n)
                continue
            }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
        return data
    }

    static func readLength(fd: Int32, timeoutMs: Int? = nil) -> Int? {
        guard let data = readExact(fd: fd, count: 4, timeoutMs: timeoutMs) else { return nil }
        return decodeLength(data)
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += Int(n)
                    continue
                }
                if n < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }
}
