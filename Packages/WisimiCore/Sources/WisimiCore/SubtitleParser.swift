import Foundation

public enum SubtitleDisplayMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case bilingual
    case chineseOnly
    case originalOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bilingual: "双语"
        case .chineseOnly: "仅中文"
        case .originalOnly: "仅原文"
        }
    }

    public var shortLabel: String {
        switch self {
        case .bilingual: "双语"
        case .chineseOnly: "中文"
        case .originalOnly: "原文"
        }
    }

    public var next: SubtitleDisplayMode {
        switch self {
        case .bilingual: .chineseOnly
        case .chineseOnly: .originalOnly
        case .originalOnly: .bilingual
        }
    }
}

public enum SubtitleSourceKind: String, Codable, Sendable, Equatable {
    case original
    case aiGenerated

    public var displayName: String {
        switch self {
        case .original: "原配"
        case .aiGenerated: "AI"
        }
    }
}

public enum AISubtitleVTTOrigin: String, Codable, Sendable, Equatable {
    case asr
    case translate
}

public struct AISubtitleVTTHeader: Codable, Sendable, Equatable {
    public var bilingual: Bool
    public var source: AISubtitleVTTOrigin
    public var languageCode: String
    public var degradedCount: Int

    public init(bilingual: Bool, source: AISubtitleVTTOrigin, languageCode: String, degradedCount: Int = 0) {
        self.bilingual = bilingual
        self.source = source
        self.languageCode = languageCode
        self.degradedCount = max(0, degradedCount)
    }

    public var badgeSummary: String {
        let sourceLabel = switch source {
        case .asr: "AI 听译"
        case .translate: "AI 翻译"
        }
        var parts = [sourceLabel]
        let lang = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lang.isEmpty, lang.lowercased() != "auto" {
            parts.append(lang.uppercased())
        }
        if degradedCount > 0 {
            parts.append("\(degradedCount) 句保留原文")
        }
        return parts.joined(separator: " · ")
    }

    var noteLine: String {
        "NOTE wisimi-ai-subtitle: v1; bilingual=\(bilingual); source=\(source.rawValue); lang=\(languageCode); degraded=\(degradedCount)"
    }

    public static func parse(from noteBlock: String) -> AISubtitleVTTHeader? {
        let trimmed = noteBlock.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefixRange = trimmed.range(of: "NOTE wisimi-ai-subtitle:") else { return nil }
        let payload = trimmed[prefixRange.upperBound...]
        var bilingual = false
        var source: AISubtitleVTTOrigin = .asr
        var languageCode = "auto"
        var degradedCount = 0

        for part in payload.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "bilingual":
                bilingual = (pair[1].lowercased() == "true")
            case "source":
                source = AISubtitleVTTOrigin(rawValue: pair[1].lowercased()) ?? .asr
            case "lang":
                if !pair[1].isEmpty { languageCode = pair[1] }
            case "degraded":
                degradedCount = Int(pair[1]) ?? 0
            default:
                break
            }
        }
        return AISubtitleVTTHeader(
            bilingual: bilingual,
            source: source,
            languageCode: languageCode,
            degradedCount: degradedCount
        )
    }
}

public struct SubtitleLine: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let start: TimeInterval
    public var end: TimeInterval
    public let originalText: String
    public let translatedText: String?

    public var isBilingual: Bool {
        guard let translatedText else { return false }
        return !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(id: UUID = UUID(), start: TimeInterval, end: TimeInterval, text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.originalText = text
        self.translatedText = nil
    }

    public init(id: UUID = UUID(), start: TimeInterval, end: TimeInterval, originalText: String, translatedText: String?) {
        self.id = id
        self.start = start
        self.end = end
        self.originalText = originalText
        let trimmedTranslation = translatedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.translatedText = (trimmedTranslation?.isEmpty == false) ? trimmedTranslation : nil
    }

    public func displayText(for mode: SubtitleDisplayMode) -> String {
        switch mode {
        case .bilingual:
            if let translatedText, !translatedText.isEmpty {
                return "\(translatedText)\n\(originalText)"
            }
            return originalText
        case .chineseOnly:
            if let translatedText, !translatedText.isEmpty {
                return translatedText
            }
            return originalText
        case .originalOnly:
            return originalText
        }
    }

    public var narrationText: String {
        let base = (translatedText?.isEmpty == false ? translatedText : nil) ?? originalText
        return Self.cleanedForNarration(base)
    }

    static func cleanedForNarration(_ raw: String) -> String {
        var result = stripBalancedAnnotations(raw, openers: ["(", "（"], closers: [")", "）"])
        result = stripBalancedAnnotations(result, openers: ["[", "【"], closers: ["]", "】"])
        for pattern in [#"\*[^*]*\*"#, #"＊[^＊]*＊"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
            }
        }
        for symbol in ["♪", "♫", "〜", "～"] {
            result = result.replacingOccurrences(of: symbol, with: " ")
        }
        let collapsed = result.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let normalized = removeSpacesBetweenCJK(collapsed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return ""
        }
        return normalized
    }

    private static func stripBalancedAnnotations(
        _ input: String,
        openers: Set<Character>,
        closers: Set<Character>
    ) -> String {
        var chars = Array(input)
        var stack: [Int] = []
        var remove = Array(repeating: false, count: chars.count)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if openers.contains(char) {
                stack.append(index)
            } else if closers.contains(char), let start = stack.popLast() {
                for pos in start...index {
                    remove[pos] = true
                }
                if stack.isEmpty {
                    chars[index] = " "
                    remove[index] = false
                }
            }
            index += 1
        }
        var output = ""
        output.reserveCapacity(chars.count)
        for idx in chars.indices where !remove[idx] {
            output.append(chars[idx])
        }
        return output
    }

    private static func removeSpacesBetweenCJK(_ input: String) -> String {
        let chars = Array(input)
        var output = ""
        output.reserveCapacity(chars.count)
        for index in chars.indices {
            if chars[index] == " ",
               index > 0,
               index + 1 < chars.count,
               isCJKScriptOrPunctuation(chars[index - 1]),
               isCJKScriptOrPunctuation(chars[index + 1]) {
                continue
            }
            output.append(chars[index])
        }
        return output
    }

    private static func isCJKScriptOrPunctuation(_ char: Character) -> Bool {
        char.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x303F, // CJK Symbols and Punctuation
                 0x3040...0x30FF, // Hiragana & Katakana
                 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xAC00...0xD7AF, // Hangul Syllables
                 0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
                true
            default:
                false
            }
        }
    }
}

public struct ParsedSubtitleDocument: Sendable {
    public let lines: [SubtitleLine]
    public let header: AISubtitleVTTHeader?

    public init(lines: [SubtitleLine], header: AISubtitleVTTHeader?) {
        self.lines = lines
        self.header = header
    }
}

public enum SubtitleParser {
    public static func parse(_ content: String) -> [SubtitleLine] {
        parseDocument(content).lines
    }

    public static func parseDocument(_ content: String) -> ParsedSubtitleDocument {
        let strippedBOM = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        let normalized = strippedBOM
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") {
            return parseVTT(normalized)
        }
        if containsTimedCue(in: normalized) {
            return ParsedSubtitleDocument(lines: parseCueBlocks(normalized, isBilingual: false), header: nil)
        }
        return ParsedSubtitleDocument(lines: parseLRC(normalized), header: nil)
    }

    private static func containsTimedCue(in content: String) -> Bool {
        content.split(whereSeparator: \.isNewline).contains { rawLine in
            let line = String(rawLine)
            guard line.contains("-->") else { return false }
            let parts = line.components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]) else { return false }
            return end >= start
        }
    }

    private static func parseVTT(_ content: String) -> ParsedSubtitleDocument {
        let blocks = content.components(separatedBy: "\n\n")
        var header: AISubtitleVTTHeader?

        for block in blocks {
            if let parsed = AISubtitleVTTHeader.parse(from: block) {
                header = parsed
                break
            }
        }

        let lines = parseCueBlocks(blocks: blocks, isBilingual: header?.bilingual == true)
        return ParsedSubtitleDocument(lines: lines, header: header)
    }

    private static func parseCueBlocks(_ content: String, isBilingual: Bool) -> [SubtitleLine] {
        parseCueBlocks(blocks: content.components(separatedBy: "\n\n"), isBilingual: isBilingual)
    }

    private static func parseCueBlocks(blocks: [String], isBilingual: Bool) -> [SubtitleLine] {
        blocks.compactMap { block in
            let rowLines = block.split(whereSeparator: \.isNewline).map(String.init)
            guard let timing = rowLines.first(where: { $0.contains("-->") }) else { return nil }
            let parts = timing.components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]),
                  end >= start else { return nil }
            let textLines = Array(rowLines.drop(while: { !$0.contains("-->") }).dropFirst())
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !textLines.isEmpty else { return nil }

            if isBilingual {
                let original = textLines[0]
                let translated = textLines.count > 1 ? textLines.dropFirst().joined(separator: " ") : nil
                return SubtitleLine(start: start, end: end, originalText: original, translatedText: translated)
            } else {
                return SubtitleLine(start: start, end: end, text: textLines.joined(separator: "\n"))
            }
        }
    }

    private static func parseLRC(_ content: String) -> [SubtitleLine] {
        let pattern = #/\[(\d{2,}):(\d{2})\.(\d{2,3})\]/#
        var lines: [SubtitleLine] = []

        for row in content.components(separatedBy: .newlines) {
            let matches = row.matches(of: pattern)
            let text = row.replacing(pattern, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !matches.isEmpty, !text.isEmpty else { continue }
            for match in matches {
                guard let minutes = parseNonNegativeDigits(match.1),
                      let seconds = parseNonNegativeDigits(match.2),
                      let fraction = Double("0.\(match.3)"),
                      fraction.isFinite else { continue }
                let start = minutes * 60 + seconds + fraction
                guard start.isFinite, start >= 0, start <= VTTWriter.maxTimestampSeconds else { continue }
                lines.append(SubtitleLine(start: start, end: start + 5, text: text))
            }
        }

        lines.sort { $0.start < $1.start }
        for index in lines.indices.dropLast() {
            lines[index].end = lines[index + 1].start
        }
        return lines
    }

    private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: " ").first ?? raw
        let parts = cleaned.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let secondsPart = parts[parts.count - 1].split(separator: ".", omittingEmptySubsequences: false)
        guard secondsPart.count == 1 || secondsPart.count == 2,
              let seconds = parseNonNegativeDigits(secondsPart[0]),
              let minutes = parseNonNegativeDigits(parts[parts.count - 2]) else { return nil }
        let hours: Double
        if parts.count == 3 {
            guard let parsedHours = parseNonNegativeDigits(parts[0]) else { return nil }
            hours = parsedHours
        } else {
            hours = 0
        }
        let fraction: Double
        if secondsPart.count == 2 {
            let digits = secondsPart[1]
            guard isASCIIDigits(digits), let parsedFraction = Double("0.\(digits)") else { return nil }
            fraction = parsedFraction
        } else {
            fraction = 0
        }
        let total = hours * 3600 + minutes * 60 + seconds + fraction
        guard total.isFinite, total >= 0, total <= VTTWriter.maxTimestampSeconds else { return nil }
        return total
    }

    private static func isASCIIDigits(_ slice: Substring) -> Bool {
        !slice.isEmpty && slice.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func parseNonNegativeDigits(_ slice: Substring) -> Double? {
        guard isASCIIDigits(slice), let value = Double(slice), value.isFinite, value >= 0 else { return nil }
        return value
    }
}

public enum VTTWriter {
    static let maxTimestampSeconds = Double(Int.max / 1000 - 1)

    public static func render(_ lines: [SubtitleLine], header: AISubtitleVTTHeader? = nil) -> String {
        var output: [String] = ["WEBVTT"]
        if let header {
            output.append(header.noteLine)
        }
        for line in lines {
            guard line.start.isFinite, line.end.isFinite, line.end >= line.start else { continue }
            let safeStart = min(max(0, line.start), maxTimestampSeconds)
            let safeEnd = min(max(safeStart + 0.1, line.end), maxTimestampSeconds)
            let start = formatTimestamp(safeStart)
            let end = formatTimestamp(safeEnd)
            if header?.bilingual == true {
                let original = flattenedSingleLine(line.originalText)
                guard !original.isEmpty else { continue }
                if let translated = line.translatedText.map(flattenedSingleLine), !translated.isEmpty {
                    output.append("\(start) --> \(end)\n\(original)\n\(translated)")
                } else {
                    output.append("\(start) --> \(end)\n\(original)")
                }
            } else {
                let text = line.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                output.append("\(start) --> \(end)\n\(text)")
            }
        }
        return output.joined(separator: "\n\n") + "\n"
    }

    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "00:00:00.000" }
        let clamped = min(max(0, seconds), maxTimestampSeconds)
        let totalMillis = Int((clamped * 1000).rounded())
        let millis = totalMillis % 1000
        let totalSeconds = totalMillis / 1000
        let secs = totalSeconds % 60
        let mins = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d.%03d", hours, mins, secs, millis)
    }

    private static func flattenedSingleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
