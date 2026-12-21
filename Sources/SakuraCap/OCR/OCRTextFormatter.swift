// [INPUT]: 依赖 OCR.Line 的文字与归一化边界。
// [OUTPUT]: 提供排版模式、段落合并、精确缩进、表格检测及 Markdown/TSV 导出。
// [POS]: OCR 结果文本整理层，供结果窗口、复制与展示策略共用。
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import CoreGraphics
import Foundation

extension OCR {
    /// 识别文字的排版方式。
    enum LayoutMode: String, CaseIterable, Identifiable, Codable {
        case mergeParagraphs
        case preserveLines
        case exactCode

        var id: String { rawValue }
    }

    struct Table {
        let rows: [[String]]

        var markdown: String {
            guard !rows.isEmpty else { return "" }
            let width = rows.map(\.count).max() ?? 0
            guard width > 0 else { return "" }
            func normalized(_ row: [String]) -> [String] {
                row + Array(repeating: "", count: max(0, width - row.count))
            }
            func cell(_ text: String) -> String {
                text.replacingOccurrences(of: "|", with: "\\|")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            func line(_ row: [String]) -> String {
                "| " + normalized(row).map(cell).joined(separator: " | ") + " |"
            }
            var lines = [line(rows[0]), "| " + Array(repeating: "---", count: width).joined(separator: " | ") + " |"]
            for row in rows.dropFirst() { lines.append(line(row)) }
            return lines.joined(separator: "\n")
        }

        var tsv: String {
            rows.map { row in
                row.map {
                    $0.replacingOccurrences(of: "\t", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }.joined(separator: "\t")
            }.joined(separator: "\n")
        }
    }
}

enum OCRTextFormatter {
    /// 按阅读顺序整理（按行聚类，再按列从左到右）。
    static func readingOrder(_ lines: [OCR.Line]) -> [OCR.Line] {
        guard lines.count > 1 else { return lines }
        let height = medianHeight(of: lines)
        let tolerance = max(0.002, height * 0.5)
        let sorted = lines.sorted {
            if abs($0.bounds.midY - $1.bounds.midY) > tolerance {
                return $0.bounds.midY < $1.bounds.midY
            }
            return $0.bounds.minX < $1.bounds.minX
        }
        var rows: [[OCR.Line]] = []
        for line in sorted {
            if let index = rows.indices.last,
               let anchor = rows[index].first,
               abs(anchor.bounds.midY - line.bounds.midY) <= tolerance {
                rows[index].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { row in
            row.sorted { $0.bounds.minX < $1.bounds.minX }
        }
    }

    static func format(lines: [OCR.Line], mode: OCR.LayoutMode) -> String {
        let cleaned = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cleaned.isEmpty else { return "" }
        switch mode {
        case .mergeParagraphs:
            if let table = table(lines: cleaned) { return table.markdown }
            return mergeParagraphs(cleaned)
        case .preserveLines:
            return cleaned.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n")
        case .exactCode:
            return exactCode(cleaned)
        }
    }

    /// 检测是否属于表格：至少两行多单元格内容且列数稳定。
    static func table(lines: [OCR.Line]) -> OCR.Table? {
        let cleaned = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard cleaned.count >= 4 else { return nil }
        let height = medianHeight(of: cleaned)
        let tolerance = max(0.002, height * 0.55)
        let byY = cleaned.sorted { $0.bounds.midY < $1.bounds.midY }
        var rowGroups: [[OCR.Line]] = []
        for line in byY {
            if let index = rowGroups.indices.last,
               let anchor = rowGroups[index].first,
               abs(anchor.bounds.midY - line.bounds.midY) <= tolerance {
                rowGroups[index].append(line)
            } else {
                rowGroups.append([line])
            }
        }
        let multi = rowGroups
            .map { $0.sorted { $0.bounds.minX < $1.bounds.minX } }
            .filter { $0.count >= 2 }
        guard multi.count >= 2 else { return nil }

        var counts: [Int: Int] = [:]
        for row in multi { counts[row.count, default: 0] += 1 }
        guard let mode = counts.max(by: { lhs, rhsOn in
            lhs.value != rhsOn.value ? lhs.value < rhsOn.value : lhs.key < rhsOn.key
        }), mode.key >= 2, mode.value >= 2,
              Double(mode.value) / Double(multi.count) >= 0.5 else { return nil }
        let columns = mode.key
        guard columns <= 12 else { return nil }

        var grid: [[String]] = []
        for row in multi {
            let texts = row.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if texts.count == columns {
                grid.append(texts)
            } else if texts.count > columns {
                grid.append(Array(texts.prefix(columns - 1)) + [texts.dropFirst(columns - 1).joined(separator: " ")])
            } else {
                grid.append(texts + Array(repeating: "", count: columns - texts.count))
            }
        }
        guard grid.count >= 2 else { return nil }
        return OCR.Table(rows: grid)
    }

    private static func mergeParagraphs(_ lines: [OCR.Line]) -> String {
        let ordered = readingOrder(lines)
        let height = medianHeight(of: ordered)
        let minX = ordered.map { $0.bounds.minX }.min() ?? 0
        let rightEdge = ordered.map { $0.bounds.maxX }.max() ?? 1
        var output = ""
        var previous: OCR.Line?

        for line in ordered {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            guard let prev = previous else {
                output = text
                previous = line
                continue
            }
            let prevText = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let sameRow = abs(prev.bounds.midY - line.bounds.midY) <= height * 0.45
            if sameRow {
                if shouldSpaceBetween(prevText, text) { output += " " }
                output += text
                previous = line
                continue
            }
            let verticalGap = line.bounds.minY - prev.bounds.maxY
            let prevIsShort = prev.bounds.maxX < rightEdge - height * 1.3
            let startsNewBlock = startsBlock(text)
            let previousEndsSentence = endsSentence(prevText)
            let indented = line.bounds.minX > prev.bounds.minX + height * 1.6 && line.bounds.minX > minX + height * 0.8
            let paragraphBreak = verticalGap > height * 0.95 || prevIsShort || startsNewBlock
                || previousEndsSentence || indented
            if paragraphBreak {
                output += "\n" + text
            } else if prevText.hasSuffix("-"), text.first?.isLowercase == true {
                output.removeLast()
                output += text
            } else {
                if shouldSpaceBetween(prevText, text) { output += " " }
                output += text
            }
            previous = line
        }
        return output
    }

    private static func exactCode(_ lines: [OCR.Line]) -> String {
        let ordered = readingOrder(lines)
        let height = medianHeight(of: ordered)
        let minX = ordered.map { $0.bounds.minX }.min() ?? 0
        let unit = max(0.002, height * 0.32)
        return ordered.map { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let spaces = max(0, min(48, Int(((line.bounds.minX - minX) / unit).rounded())))
            return String(repeating: " ", count: spaces) + text
        }.joined(separator: "\n")
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return true }
        return "。！？!?.…；;:：".contains(last)
    }

    private static func startsBlock(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return false }
        if "•·-*　".contains(first) { return true }
        let patterns = [
            "^\\d{1,2}[.)、]\\s*",
            "^[（(]?[一二三四五六七八九十]{1,3}[)）、.．]\\s*",
            "^[A-Za-z][.)]\\s+"
        ]
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return patterns.contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
            return regex.firstMatch(in: trimmed, range: range) != nil
        }
    }

    private static func shouldSpaceBetween(_ left: String, _ right: String) -> Bool {
        guard let l = left.last, let r = right.first else { return false }
        let latinLeft = l.isASCII && (l.isLetter || l.isNumber || ",;:.!?".contains(l))
        let latinRight = r.isASCII && (r.isLetter || r.isNumber || r == "\"" || r == "'")
        return latinLeft && latinRight
    }

    private static func medianHeight(of lines: [OCR.Line]) -> CGFloat {
        let heights = lines.map { max(0.001, $0.bounds.height) }.sorted()
        guard !heights.isEmpty else { return 0.02 }
        return heights[heights.count / 2]
    }
}
