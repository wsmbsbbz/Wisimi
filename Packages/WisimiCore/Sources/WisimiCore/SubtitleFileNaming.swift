import Foundation

public enum SubtitleFileOrigin: String, Codable, Sendable, Equatable {
    case bundled
    case ai
}

public struct ParsedSubtitleFileName: Equatable, Sendable {
    public let stem: String
    public let origin: SubtitleFileOrigin
    public let languageCode: String?
    public let fileExtension: String

    public init(
        stem: String,
        origin: SubtitleFileOrigin,
        languageCode: String?,
        fileExtension: String
    ) {
        self.stem = stem
        self.origin = origin
        self.languageCode = languageCode
        self.fileExtension = fileExtension
    }

    public var isChinese: Bool {
        guard let code = languageCode?.lowercased() else { return false }
        return code == "zh" || code.hasPrefix("zh-") || code.hasPrefix("zh_")
    }

    public var aiBadgeText: String? {
        guard origin == .ai else { return nil }
        return isChinese ? "AI 双语" : "AI 原文"
    }
}

public enum SubtitleFileNaming {
    public static let supportedExtensions: Set<String> = ["vtt", "lrc", "srt"]

    public static func parse(fileName: String) -> ParsedSubtitleFileName? {
        let nsName = fileName as NSString
        let ext = nsName.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return nil }
        let base = nsName.deletingPathExtension
        guard !base.isEmpty else { return nil }

        if ext == "vtt", let aiSplit = splitAISuffix(from: base) {
            return ParsedSubtitleFileName(
                stem: aiSplit.stem,
                origin: .ai,
                languageCode: aiSplit.languageCode,
                fileExtension: ext
            )
        }

        return ParsedSubtitleFileName(
            stem: base,
            origin: .bundled,
            languageCode: nil,
            fileExtension: ext
        )
    }

    public static func aiSubtitleFileName(
        forAudioFileName audioFileName: String,
        bilingual: Bool,
        sourceLanguage: AISubtitleLanguage
    ) -> String {
        let stem = stemForAudioFileName(audioFileName)
        let langCode = bilingual ? "zh" : (sourceLanguage.iso639Code ?? "ja")
        return "\(stem).ai.\(langCode).vtt"
    }

    public static func translatedAIFileName(fromSubtitleFileName subtitleFileName: String) -> String {
        if let parsed = parse(fileName: subtitleFileName) {
            return "\(parsed.stem).ai.zh.vtt"
        }
        let stem = (subtitleFileName as NSString).deletingPathExtension
        let safeStem = stem.isEmpty ? subtitleFileName : stem
        return "\(safeStem).ai.zh.vtt"
    }

    public static func stemForAudioFileName(_ audioFileName: String) -> String {
        let stem = (audioFileName as NSString).deletingPathExtension
        return stem.isEmpty ? audioFileName : stem
    }

    public static func matches(subtitleFileName: String, audioFileName: String) -> Bool {
        guard let parsed = parse(fileName: subtitleFileName) else { return false }
        let audioStem = stemForAudioFileName(audioFileName).lowercased()
        let subtitleStem = parsed.stem.lowercased()
        if subtitleStem == audioStem {
            return true
        }
        if parsed.origin == .bundled {
            return hasNonNumericBleedPrefix(subtitleStem, prefix: audioStem)
                || hasNonNumericBleedPrefix(audioStem, prefix: subtitleStem)
        }
        return false
    }

    private static func hasNonNumericBleedPrefix(_ longer: String, prefix shorter: String) -> Bool {
        guard !shorter.isEmpty, longer.hasPrefix(shorter), shorter.count < longer.count else { return false }
        let nextChar = longer[longer.index(longer.startIndex, offsetBy: shorter.count)]
        if shorter.last?.isASCII == true, shorter.last?.isNumber == true,
           nextChar.isASCII, nextChar.isNumber {
            return false
        }
        return true
    }

    private static func splitAISuffix(from base: String) -> (stem: String, languageCode: String?)? {
        if base.lowercased().hasSuffix(".ai") {
            let stem = String(base.dropLast(3))
            return stem.isEmpty ? nil : (stem, nil)
        }

        guard let lastDot = base.lastIndex(of: ".") else { return nil }
        let langPart = String(base[base.index(after: lastDot)...])
        let beforeLang = String(base[..<lastDot])
        guard beforeLang.lowercased().hasSuffix(".ai"), isValidLanguageToken(langPart) else {
            return nil
        }
        let stem = String(beforeLang.dropLast(3))
        guard !stem.isEmpty else { return nil }
        return (stem, langPart.lowercased())
    }

    private static func isValidLanguageToken(_ token: String) -> Bool {
        guard (2...12).contains(token.count) else { return false }
        return token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }
}
