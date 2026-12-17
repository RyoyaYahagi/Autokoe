import CoreFoundation
import Foundation

/// Stage 2 local reranker hook (e.g., future on-device Japanese reranker such as KazumaNaka/nazuna).
protocol ScreenContextReranker: Sendable {
    func rerank(candidates: [String], leftContext: String, rightContext: String) -> String?
}

struct NoOpScreenContextReranker: ScreenContextReranker {
    func rerank(candidates: [String], leftContext: String, rightContext: String) -> String? {
        nil
    }
}

struct ScreenContextCorrector: Sendable {
    static let uiChromeStoplist: Set<String> = [
        "設定", "保存", "表示", "編集", "検索", "ファイル", "キャンセル", "閉じる",
        "ヘルプ", "ウィンドウ", "フィルタ", "更新", "削除", "新規", "完了",
    ]

    static let minimumSalienceScore: Double = 1.5

    private let reranker: any ScreenContextReranker

    init(reranker: any ScreenContextReranker = NoOpScreenContextReranker()) {
        self.reranker = reranker
    }

    func correct(_ text: String, using snapshot: ScreenContextSnapshot?, now: Date = Date()) -> String {
        guard !text.isEmpty, let snapshot else { return text }
        guard snapshot.isValid(at: now), !snapshot.isBlockedByPrivacy else { return text }

        let index = buildReadingIndex(from: snapshot)
        guard !index.isEmpty else { return text }

        let tokens = tokenizeText(text)
        guard !tokens.isEmpty else { return text }

        let nsText = text as NSString
        var replacements: [(NSRange, String)] = []

        for token in tokens {
            guard isReplaceableSourceToken(token.surface) else { continue }
            guard let reading = normalizedReading(for: token.surface, latinHint: token.latin) else { continue }
            guard let candidates = index[reading], !candidates.isEmpty else { continue }

            let chosen: String
            if candidates.count > 1 {
                let left = nsText.substring(to: token.range.location)
                let rightStart = token.range.location + token.range.length
                let right = rightStart < nsText.length ? nsText.substring(from: rightStart) : ""
                guard let reranked = reranker.rerank(
                    candidates: candidates.keys.sorted(),
                    leftContext: left,
                    rightContext: right
                ), let score = candidates[reranked], score >= Self.minimumSalienceScore else {
                    continue // Abstain on ambiguity
                }
                chosen = reranked
            } else if let (term, score) = candidates.first, score >= Self.minimumSalienceScore {
                chosen = term
            } else {
                continue
            }

            guard chosen != token.surface else { continue }
            replacements.append((token.range, chosen))
        }

        guard !replacements.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for (range, replacement) in replacements.reversed() {
            mutable.replaceCharacters(in: range, with: replacement)
        }
        return mutable as String
    }

    private struct Token {
        let surface: String
        let range: NSRange
        let latin: String?
    }

    private func buildReadingIndex(from snapshot: ScreenContextSnapshot) -> [String: [String: Double]] {
        let weightedSources: [(String?, Double)] = [
            (snapshot.windowTitle, 2.0),
            (snapshot.focusedSurroundingText, 1.5),
            (snapshot.ocrText, 0.5),
        ]
        var index: [String: [String: Double]] = [:]
        for (maybeText, weight) in weightedSources {
            guard let sourceText = maybeText, !sourceText.isEmpty else { continue }
            for token in tokenizeText(sourceText) {
                guard isValidContextCandidate(token.surface) else { continue }
                guard let reading = normalizedReading(for: token.surface, latinHint: token.latin) else { continue }
                index[reading, default: [:]][token.surface, default: 0] += weight
            }
        }
        return index
    }

    private func tokenizeText(_ text: String) -> [Token] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }
        let locale = Locale(identifier: "ja_JP") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            nsText,
            CFRangeMake(0, nsText.length),
            kCFStringTokenizerUnitWord,
            locale
        ) else {
            return []
        }

        var result: [Token] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let range = NSRange(location: cfRange.location, length: cfRange.length)
            let surface = nsText.substring(with: range)
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String
            result.append(Token(surface: surface, range: range, latin: latin))
        }
        return result
    }

    private func isValidContextCandidate(_ term: String) -> Bool {
        if Self.uiChromeStoplist.contains(term) { return false }
        if isPureHiragana(term) { return false }
        if isPureASCII(term) {
            return term.count >= 3 && term.contains(where: \.isLetter)
        }
        return term.count >= 2 && (containsKanji(term) || containsKatakana(term))
    }

    private func isReplaceableSourceToken(_ term: String) -> Bool {
        if isPureHiragana(term) { return false }
        if isPureASCII(term) { return term.count >= 3 }
        return term.count >= 2 && (containsKanji(term) || containsKatakana(term))
    }

    private func normalizedReading(for surface: String, latinHint: String?) -> String? {
        let raw = latinHint.flatMap { $0.isEmpty ? nil : $0 } ?? surface
        let stripped = raw.applyingTransform(.stripDiacritics, reverse: false) ?? raw
        let filtered = String(stripped.lowercased().unicodeScalars.filter {
            (0x61...0x7A).contains($0.value) || (0x30...0x39).contains($0.value)
        }.map(Character.init))
        return filtered.isEmpty ? nil : filtered
    }

    private func isPureHiragana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { v in
            (0x3041...0x3096).contains(v.value) || (0x309D...0x309F).contains(v.value) || v.value == 0x30FC
        }
    }

    private func isPureASCII(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value < 128 }
    }

    private func containsKanji(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        }
    }

    private func containsKatakana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x30A1...0x30FA).contains($0.value) }
    }
}
