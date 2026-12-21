import AppKit
import CoreText

@main
struct VerifyOCR {
    static func main() async {
        if OCRWorker.runIfRequested() { return }
        let context = CGContext(data: nil, width: 820, height: 234, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 820, height: 234))
        let blank = context.makeImage()!
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "文字识别测试 Hello Sakura 123",
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Regular" as CFString, 32, nil),
                         .foregroundColor: CGColor(gray: 0, alpha: 1)]))
        context.textPosition = CGPoint(x: 20, y: 100)
        CTLineDraw(line, context)
        let image = context.makeImage()!
        // Exercise PNG transport, child entry, Vision, and JSON transport, not a mock.
        for _ in 0..<3 {
            switch await OCR.recognize(image) {
            case .text(let text):
                precondition(text.contains("文字识别测试") && text.contains("Hello Sakura 123"), text)
            case .empty: fatalError("Text image returned empty")
            case .failed(let error): fatalError("OCR failed: \(error)")
            }
        }
        switch await OCR.recognizeLines(image) {
        case .lines(let lines):
            let line = lines.first { $0.text.contains("Hello Sakura 123") }!
            precondition(line.bounds.minX < 0.10 && (0.35..<0.50).contains(line.bounds.minY),
                         "OCR coordinates must be normalized to the top-left: \(line.bounds)")
            precondition(line.bounds.width > 0.20 && line.bounds.maxX <= 1)
        case .failed(let error): fatalError("OCR bounds failed: \(error)")
        }
        switch await OCR.recognize(blank) {
        case .empty: break
        default: fatalError("Blank image must be empty, not a runtime failure")
        }
        print("OCR verified: 3 persistent-worker Chinese/English runs + blank image")
    }
}
