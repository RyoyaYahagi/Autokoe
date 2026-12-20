import Foundation

struct TranscriptionOutputFilter {
    private struct PreparedFillerPlan {
        let nonSpacedRegexes: [NSRegularExpression]
        let spacedRegexes: [NSRegularExpression]
    }

    private final class FillerPlanCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedFillers: [String]?
        private var cachedPlan: PreparedFillerPlan?

        func plan(for fillers: [String], build: ([String]) -> PreparedFillerPlan) -> PreparedFillerPlan {
            lock.lock()
            if cachedFillers == fillers, let cachedPlan {
                lock.unlock()
                return cachedPlan
            }
            lock.unlock()

            let rebuilt = build(fillers)
            lock.lock()
            cachedFillers = fillers
            cachedPlan = rebuilt
            lock.unlock()
            return rebuilt
        }
    }

    private static let nonSpeech = #"(?:雑音|ノイズ|無音|咳|拍手|笑い|noise|silence|cough|applause|laughter)"#
    // A bracket is not evidence of hallucination. Keep real notes, code/URLs,
    // markup, and quoted marker names. Strip only known standalone noise tags.
    private static let nonSpeechMarkerRegex = try? NSRegularExpression(
        pattern: #"(?<![\w\x60"'「『“‘])(?:\[[ \t]*"# + nonSpeech + #"[ \t]*\]|\([ \t]*"#
            + nonSpeech + #"[ \t]*\)|<[ \t]*"# + nonSpeech + #"[ \t]*/?>)(?![\w\x60"'」』”’])"#,
        options: .caseInsensitive
    )
    private static let horizontalWhitespaceRegex = try? NSRegularExpression(pattern: #"[ \t]{2,}"#)
    private static let fillerPlanCache = FillerPlanCache()

    static func filter(
        _ text: String,
        language: String? = nil,
        isFillerRemovalEnabled: Bool? = nil,
        fillerWords: [String]? = nil
    ) -> String {
        var filteredText = text

        if let regex = nonSpeechMarkerRegex {
            let range = NSRange(filteredText.startIndex..., in: filteredText)
            filteredText = regex.stringByReplacingMatches(
                in: filteredText, options: [], range: range, withTemplate: "")
        }

        let resolvedIsEnabled: Bool
        let resolvedFillers: [String]
        if let isFillerRemovalEnabled, let fillerWords {
            resolvedIsEnabled = isFillerRemovalEnabled
            resolvedFillers = fillerWords
        } else {
            let config = FillerWordManager.shared.currentConfiguration()
            resolvedIsEnabled = isFillerRemovalEnabled ?? config.isEnabled
            resolvedFillers = fillerWords ?? config.words
        }

        if resolvedIsEnabled, !resolvedFillers.isEmpty {
            let plan = fillerPlanCache.plan(for: resolvedFillers) { buildFillerPlan(for: $0) }
            for regex in plan.nonSpacedRegexes {
                filteredText = Self.removeNonSpacedFillers(regex, from: filteredText)
            }
            filteredText = FillerWordCleanup.remove(
                from: filteredText,
                fillerRegexes: plan.spacedRegexes,
                language: language
            )
        }

        // Normalize horizontal whitespace without flattening paragraphs or lists.
        if let regex = horizontalWhitespaceRegex {
            filteredText = regex.stringByReplacingMatches(
                in: filteredText,
                options: [],
                range: NSRange(filteredText.startIndex..., in: filteredText),
                withTemplate: " "
            )
        }
        filteredText = filteredText.trimmingCharacters(in: .whitespacesAndNewlines)

        return filteredText
    }

    /// Preserve a closed, single-line citation or bracketed literal, even if its entire
    /// content happens to match a configured filler. Unclosed delimiters keep prior behavior.
    private static let protectedLiteralRegex = try? NSRegularExpression(
        pattern: #"(?:「[^」\r\n]*」|『[^』\r\n]*』|【[^】\r\n]*】|（[^）\r\n]*）|\([^()\r\n]*\)|“[^”\r\n]*”|"[^"\r\n]*")"#
    )

    private static func removeNonSpacedFillers(_ regex: NSRegularExpression, from text: String) -> String {
        let fullRange = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return text }
        let protected = protectedLiteralRegex?.matches(in: text, range: fullRange).map(\.range) ?? []

        // Work backward so UTF-16 offsets still point to the original matches.
        let result = NSMutableString(string: text)
        for match in matches.reversed()
        where !protected.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            result.replaceCharacters(in: match.range, with: "")
        }
        return result as String
    }

    private static func buildFillerPlan(for fillers: [String]) -> PreparedFillerPlan {
        let nonSpacedRegexes = fillers
            .filter { !usesWordBoundaries(for: $0) }
            .sorted { $0.count > $1.count }
            .compactMap { filler -> NSRegularExpression? in
                guard let pattern = fillerPattern(for: filler) else { return nil }
                return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            }

        var seenSpaced = Set<String>()
        var spacedRegexes: [NSRegularExpression] = []
        for filler in fillers where usesWordBoundaries(for: filler) {
            guard seenSpaced.insert(filler).inserted else { continue }
            let words = filler.split(whereSeparator: { $0.isWhitespace })
            guard !words.isEmpty else { continue }
            let phrase = words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[ \\t]+")
            if let regex = try? NSRegularExpression(pattern: "\\b\(phrase)\\b", options: .caseInsensitive) {
                spacedRegexes.append(regex)
            }
        }
        return PreparedFillerPlan(nonSpacedRegexes: nonSpacedRegexes, spacedRegexes: spacedRegexes)
    }

    /// フィラー 1 件を削除するための正規表現を作る。判定できない場合は nil。
    ///
    /// 英語のように空白で語を区切る言語では語境界 `\b` を使う。日本語・中国語・
    /// 韓国語・タイ語のように空白で語を区切らない言語では、`\b` は文字と文字の
    /// 間を境界と見なさないため一致しない（例: `\bえーと\b` は「えーと、」に一致しない）。
    /// 代わりに「直後が読点ならそれを含めて削除」「直後が区切り記号か文末なら削除」
    /// という条件にする。これにより「あの件」の「あの」のような複合語の一部や、
    /// 読点の付かない語中の文字列を消さない。
    private static func fillerPattern(for fillerWord: String) -> String? {
        let trimmed = fillerWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !usesWordBoundaries(for: trimmed) else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: trimmed)

        if trimmed.count == 1 {
            // 1文字フィラー（「ま」等）は「いま、」「そのまま、」「ひま、」の語尾誤爆を防ぐため、
            // 左境界（文頭・句読点・括弧等）かつ直後の読点 [、,，] を必須にする。
            return "(?:^|(?<=[\(leadingBoundaryCharacters)]))(?:(?:\(escaped))[、,，])"
        }
        // 2文字以上の非空白区切りフィラーも左境界を必須にしつつ、
        // 「…ここまで、えーと」のように直前読点＋文末フィラーをまとめて消す挙動を維持する。
        return "(?:^|(?<=[\(leadingBoundaryCharacters)]))(?:\(escaped))[、,，]|(?:[、,，]|(?:^|(?<=[\(leadingBoundaryCharacters)])))(?:\(escaped))(?=[\(delimiterCharacters)]|$)"
    }

    /// 空白で語を区切らない言語で、フィラーの直前に置かれたときに左境界として許可する文字。
    private static let leadingBoundaryCharacters = #"\s。．.！!？?；;：:、,，（(「『【"#

    /// 空白で語を区切らない言語で、フィラーの直後に置かれたときに削除を許可する文字。
    private static let delimiterCharacters = #"\s。．.！!？?；;：:）)」』】、,，"#

    /// 空白で語を区切る言語のフィラーかどうかを判定する。
    private static func usesWordBoundaries(for fillerWord: String) -> Bool {
        let nonSpacedScripts: [ClosedRange<UInt32>] = [
            0x0E00...0x0E7F,  // タイ文字
            0x3040...0x309F,  // ひらがな
            0x30A0...0x30FF,  // カタカナ
            0x31F0...0x31FF,  // カタカナ拡張
            0x3400...0x4DBF,  // CJK 統合漢字拡張 A
            0x4E00...0x9FFF,  // CJK 統合漢字
            0xAC00...0xD7AF,  // ハングル音節
            0xF900...0xFAFF,  // CJK 互換漢字
        ]
        return !fillerWord.unicodeScalars.contains { scalar in
            nonSpacedScripts.contains { $0.contains(scalar.value) }
        }
    }
}

/// Repairs only the gaps left by configured fillers; surviving words keep their original casing.
private enum FillerWordCleanup {
    private static let punctuation: Set<Character> = [",", ".", "!", "?", ":", ";", "…", "。", "！", "？", "।", "॥"]
    private static let openingQuotes: Set<Character> = ["\"", "'", "“", "‘", "«"]
    private static let closingQuotes: Set<Character> = ["\"", "'", "”", "’", "»"]
    private static let sentenceEndings: Set<Character> = ["!", "?", "。", "！", "？", "।", "॥"]
    private static let abbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "vs", "etc", "inc", "ltd", "co",
        "e.g", "i.e", "a.m", "p.m", "no", "fig", "st",
    ]

    private static let numberedListPrefixRegex = try? NSRegularExpression(pattern: #"^\d+[.)]$"#)

    static func remove(from text: String, fillerRegexes: [NSRegularExpression], language: String?) -> String {
        guard !fillerRegexes.isEmpty, !text.isEmpty else { return text }
        let characters = Array(text)
        let protected = protectedCharacters(in: characters)
        // Regex ranges use UTF-16 offsets. Map once instead of walking the string for every match.
        var offsets = [Int](repeating: -1, count: text.utf16.count + 1)
        var offset = 0
        for (index, character) in characters.enumerated() {
            offsets[offset] = index
            offset += character.utf16.count
        }
        offsets[offset] = characters.count
        var removed = [Bool](repeating: false, count: characters.count)
        for regex in fillerRegexes {
            regex.enumerateMatches(in: text, range: NSRange(location: 0, length: offset)) { match, _, _ in
                guard let range = match?.range else { return }
                let start = offsets[range.location]
                let end = offsets[NSMaxRange(range)]
                guard start >= 0, end > start, !protected[start..<end].contains(true) else { return }
                // Ambiguous filler/measurement abbreviations can be in an
                // existing user's list. Keep units after a number (e.g. 20 mm).
                if isMeasurementUnit(in: characters, from: start, to: end) { return }
                // Preserve a literal quoted word, such as: The word is "um".
                if start > 0, end < characters.count,
                    openingQuotes.contains(characters[start - 1]), closingQuotes.contains(characters[end]) { return }
                for index in start..<end { removed[index] = true }
            }
        }
        guard removed.contains(true) else { return text }
        let locale = language.flatMap { $0.isEmpty || $0 == "auto" ? nil : Locale(identifier: $0) }
        var output: [Character] = []
        output.reserveCapacity(characters.count)
        var index = 0
        var capitalizeNext = false
        while index < characters.count {
            guard removed[index] else {
                let character = characters[index]
                if capitalizeNext, !character.isWhitespace, !openingQuotes.contains(character) {
                    if character.isLowercase, canCapitalize(at: index, in: characters, protected: protected) {
                        let letter = String(character)
                        output.append(contentsOf: locale.map { letter.uppercased(with: $0) } ?? letter.uppercased())
                    } else {
                        output.append(character)
                    }
                    capitalizeNext = false
                } else {
                    output.append(character)
                }
                index += 1
                continue
            }

            let sentenceStart = startsSentence(after: output)
            var end = index
            var marks: [Character] = []
            var newlines: [Character] = []
            var wasFiller = false
            while end < characters.count {
                let character = characters[end]
                if removed[end] {
                    if !wasFiller { marks.removeAll(keepingCapacity: true) }
                    wasFiller = true
                } else if character.isWhitespace {
                    if character.isNewline { newlines.append(character) }
                    wasFiller = false
                } else if punctuation.contains(character) {
                    // A comma attached directly to a filler belongs to that hesitation.
                    if character != "," || end == 0 || !removed[end - 1] { marks.append(character) }
                    wasFiller = false
                } else {
                    break
                }
                end += 1
            }
            var afterQuotes = end
            while afterQuotes < characters.count,
                closingQuotes.contains(characters[afterQuotes]) || characters[afterQuotes].isWhitespace {
                afterQuotes += 1
            }
            let atEnd = afterQuotes == characters.count
            var nextContent = end
            while nextContent < characters.count,
                openingQuotes.contains(characters[nextContent]) || characters[nextContent].isWhitespace {
                nextContent += 1
            }
            let nextIsUppercase = nextContent < characters.count && characters[nextContent].isUppercase
            if sentenceStart {
                marks.removeAll()
            } else if marks.allSatisfy({ $0 == "." || $0 == "…" }), !atEnd, !nextIsUppercase {
                // A mid-sentence "um. think" is ambiguous; do not invent a sentence boundary.
                marks.removeAll()
            } else if atEnd, marks.allSatisfy({ $0 == "," }) {
                marks.removeAll()
            }
            while let last = output.last, last.isWhitespace && !last.isNewline { output.removeLast() }
            if atEnd || !marks.isEmpty {
                while output.last == "," {
                    output.removeLast()
                    while let last = output.last, last.isWhitespace && !last.isNewline { output.removeLast() }
                }
            }
            output.append(contentsOf: marks)
            if !newlines.isEmpty {
                output.append(contentsOf: newlines)
            } else if !atEnd, let last = output.last,
                !last.isNewline, !openingQuotes.contains(last),
                !closingQuotes.contains(characters[end]) {
                output.append(" ")
            }
            capitalizeNext = sentenceStart || marks.last.map { sentenceEndings.contains($0) } == true
                || newlines.count >= 2
                || (!newlines.isEmpty && output.dropLast(newlines.count).last == ":")
            index = end
        }
        return String(output)
    }

    private static func isMeasurementUnit(in text: [Character], from start: Int, to end: Int) -> Bool {
        guard end - start == 2, ["mm", "mh", "hm"].contains(String(text[start..<end]).lowercased())
        else { return false }
        var position = start
        while position > 0, text[position - 1].isWhitespace, !text[position - 1].isNewline {
            position -= 1
        }
        return position > 0 && text[position - 1].isNumber
    }

    private static func canCapitalize(at index: Int, in characters: [Character], protected: [Bool]) -> Bool {
        guard !protected[index] else { return false }
        var end = index
        while end < characters.count,
            characters[end].isLetter || characters[end].isNumber || characters[end] == "_" {
            end += 1
        }
        let word = characters[index..<end]
        // Preserve iOS, eBay, camelCase, x86, and snake_case, including all remaining letters.
        if word.contains("_") || word.dropFirst().contains(where: { $0.isUppercase || $0.isNumber }) { return false }
        if word.count == 1, let letter = word.first, ("b"..."z").contains(letter), letter != "i" { return false }
        return true
    }

    private static func startsSentence(after output: [Character]) -> Bool {
        var end = output.count
        var newlines = 0
        let lowerBound = max(0, output.count - 96)
        while end > lowerBound, output[end - 1].isWhitespace || openingQuotes.contains(output[end - 1]) || closingQuotes.contains(output[end - 1]) {
            if output[end - 1].isNewline { newlines += 1 }
            end -= 1
        }
        guard end > 0 else { return true }
        if newlines >= 2 || (newlines > 0 && output[end - 1] == ":") { return true }
        guard end > lowerBound else { return false }
        // Look back at most 96 characters. Long transcripts never cause repeated prefix scans.
        let start = max(0, end - 96)
        let context = String(output[start..<end])
        let line = context.split(whereSeparator: { $0.isNewline }).last.map(String.init) ?? context
        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if ["-", "*", "•"].contains(trimmedLine)
            || numberedListPrefixRegex?.firstMatch(
                in: trimmedLine,
                options: [],
                range: NSRange(trimmedLine.startIndex..., in: trimmedLine)
            ) != nil { return true }
        if sentenceEndings.contains(output[end - 1]) { return true }
        guard output[end - 1] == ".", end < 2 || output[end - 2] != "." else { return false }
        let token = context.dropLast().split(whereSeparator: { $0.isWhitespace || openingQuotes.contains($0) }).last.map(String.init) ?? ""
        if abbreviations.contains(token.lowercased()) || token.last?.isNumber == true { return false }
        let initials = token.split(separator: ".")
        if !initials.isEmpty, initials.allSatisfy({ $0.count == 1 && $0.first?.isLetter == true }) { return false }
        return true
    }

    private static func protectedCharacters(in characters: [Character]) -> [Bool] {
        var protected = [Bool](repeating: false, count: characters.count)
        var codeDelimiter: Int?
        var index = 0
        while index < characters.count {
            if characters[index] == "`" {
                var end = index + 1
                while end < characters.count, characters[end] == "`" { end += 1 }
                let length = end - index
                if codeDelimiter == length { codeDelimiter = nil }
                else if codeDelimiter == nil { codeDelimiter = length }
                for position in index..<end { protected[position] = true }
                index = end
            } else {
                if codeDelimiter != nil { protected[index] = true }
                index += 1
            }
        }
        var start = 0
        let delimiters: Set<Character> = [",", "!", "?", ";", "\"", "'", "“", "”", "‘", "’", "«", "»"]
        while start < characters.count {
            if characters[start].isWhitespace || delimiters.contains(characters[start]) { start += 1; continue }
            var end = start + 1
            while end < characters.count, !characters[end].isWhitespace, !delimiters.contains(characters[end]) { end += 1 }
            let token = characters[start..<end]
            let structured = token.contains("@") || token.contains("/") || token.contains("\\")
                || (start..<max(start, end - 1)).contains(where: {
                    characters[$0] == "." && $0 > start && characters[$0 - 1].isLetter
                        && (characters[$0 + 1].isLetter || characters[$0 + 1].isNumber)
                })
            if structured { for index in start..<end { protected[index] = true } }
            start = end
        }
        return protected
    }
}
