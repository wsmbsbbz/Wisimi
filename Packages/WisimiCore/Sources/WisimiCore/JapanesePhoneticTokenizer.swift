import Foundation

public enum JapanesePhoneticTokenizer {
    public struct TokenSpan: Equatable, Sendable {
        public let range: NSRange
        public let text: String
        public let romaji: String
        public let hiragana: String

        public init(range: NSRange, text: String, romaji: String, hiragana: String) {
            self.range = range
            self.text = text
            self.romaji = romaji
            self.hiragana = hiragana
        }
    }

    public static func tokenizeWithRanges(_ text: String) -> [TokenSpan] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }
        let cfText = text as CFString
        let fullRange = CFRangeMake(0, CFStringGetLength(cfText))
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfText,
            fullRange,
            kCFStringTokenizerUnitWord,
            Locale(identifier: "ja-JP") as CFLocale
        )

        var output: [TokenSpan] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let nsRange = NSRange(location: tokenRange.location, length: tokenRange.length)
            let sub = nsText.substring(with: nsRange)

            let rawLatin: String
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String {
                rawLatin = latin
            } else {
                let mutable = NSMutableString(string: sub)
                CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
                CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
                rawLatin = mutable as String
            }

            let mutableRomaji = NSMutableString(string: rawLatin.lowercased())
            CFStringTransform(mutableRomaji, nil, kCFStringTransformStripCombiningMarks, false)
            let romaji = (mutableRomaji as String)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined()

            let mutableHira = NSMutableString(string: romaji)
            CFStringTransform(mutableHira, nil, kCFStringTransformLatinHiragana, false)
            let hiragana = mutableHira as String

            if !romaji.isEmpty {
                output.append(TokenSpan(range: nsRange, text: sub, romaji: romaji, hiragana: hiragana))
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        return output
    }

    public static func normalizedPhoneticKey(for text: String, language: AISubtitleLanguage) -> String {
        let stripped = stripParentheticalTags(text)
        guard !stripped.isEmpty else { return "" }
        switch language {
        case .auto, .japanese, .chinese:
            return tokenizeWithRanges(stripped).map(\.romaji).joined()
        case .english, .korean:
            let mutable = NSMutableString(string: stripped.lowercased())
            CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
            CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
            return (mutable as String)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined()
        }
    }

    public static func stripParentheticalTags(_ text: String) -> String {
        let pattern = #"（[^）]{1,14}）|\([^)]{1,14}\)"#
        let cleaned = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        return SubtitlePostProcessor.normalizeWhitespace(cleaned)
    }
}
