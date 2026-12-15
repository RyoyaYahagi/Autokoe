import Foundation
import OSLog

enum AutoLearnLocalReviewPolicy {
    static let maximumWords = 3

    static func accepts(source: String?, destination: String) -> Bool {
        guard fitsLimits(source: source, destination: destination) else { return false }
        let target = words(destination)
        guard !target.allSatisfy({ functionWords.contains($0) }) else { return false }
        let targetText = normalized(destination)
        // 1 文字の ASCII 英字（"q" など）はショートカット誤爆やタイポの典型であり学習対象から除外する。
        // 日本語の 1 文字→1 文字置換（「早」→「速」など）は非 ASCII のため維持される。
        if isSingleASCIILetter(targetText) {
            return false
        }
        guard let source else { return true }
        let originalText = normalized(source)
        if targetText.count == 1 && originalText.count >= 2
            && (originalText.hasPrefix(targetText) || originalText.hasSuffix(targetText))
        {
            return false
        }
        // 長い表現から極端に短い語への崩壊（長文→1文字など）を拒否する。
        if targetText.count == 1 && originalText.count >= 5 {
            return false
        }
        if originalText.count >= 10 && targetText.count * 4 < originalText.count {
            return false
        }
        if isDisallowedJapaneseScriptEdit(originalText, targetText) {
            return false
        }
        let original = words(source)
        guard original.count == target.count, original != target else {
            return !isInformalContractionExpansion(original, target)
        }
        return !zip(original, target).allSatisfy { $0 == $1 || isInflection($0, $1) }
    }

    private static func isSingleASCIILetter(_ text: String) -> Bool {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else {
            return false
        }
        return (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    private struct JapaneseScriptProfile {
        var hasHiragana = false
        var hasProlongedSoundMark = false
        var hasKatakana = false
        var hasKanji = false
        var hasLatin = false
        var hasOtherLetter = false

        var isPureHiraganaLike: Bool {
            hasHiragana && !hasKatakana && !hasKanji && !hasLatin && !hasOtherLetter
        }

        var isPureKatakana: Bool {
            hasKatakana && !hasHiragana && !hasKanji && !hasLatin && !hasOtherLetter
        }

        var isHiraganaOrProlongedOnly: Bool {
            (hasHiragana || hasProlongedSoundMark) && !hasKatakana && !hasKanji && !hasLatin && !hasOtherLetter
        }
    }

    private static func isDisallowedJapaneseScriptEdit(_ original: String, _ target: String) -> Bool {
        let sourceProfile = japaneseScriptProfile(original)
        let targetProfile = japaneseScriptProfile(target)

        if sourceProfile.isPureHiraganaLike && targetProfile.isPureHiraganaLike {
            return true
        }
        if sourceProfile.isPureHiraganaLike && original.count == 1 {
            return true
        }
        if sourceProfile.hasKanji && targetProfile.isPureHiraganaLike {
            return true
        }
        if sourceProfile.isPureKatakana && targetProfile.isPureKatakana
            && original.count == 1 && target.count == 1
        {
            return true
        }
        // 文脈依存の単漢字同音異義語（早→速、木→気、聞→聴、会→合 等）を除外する。
        if original.count == 1 && target.count == 1
            && sourceProfile.hasKanji && targetProfile.hasKanji
        {
            return true
        }

        let (coreSource, coreTarget, sharedAffix) = trimmedDiffCoreWithSharedAffix(original, target)
        if coreSource.count == 1 && coreTarget.count == 1
            && japaneseScriptProfile(coreSource).hasKanji
            && japaneseScriptProfile(coreTarget).hasKanji
            && !sharedAffix.isEmpty
            && japaneseScriptProfile(sharedAffix).isPureHiraganaLike
        {
            return true
        }
        if !coreSource.isEmpty || !coreTarget.isEmpty {
            let neitherSideHasKatakana = !sourceProfile.hasKatakana && !targetProfile.hasKatakana
            func isDisallowedCore(_ text: String) -> Bool {
                if text.isEmpty { return true }
                let profile = japaneseScriptProfile(text)
                return neitherSideHasKatakana ? profile.isHiraganaOrProlongedOnly : profile.isPureHiraganaLike
            }
            if isDisallowedCore(coreSource) && isDisallowedCore(coreTarget) {
                return true
            }
        }
        return false
    }

    private static func japaneseScriptProfile(_ text: String) -> JapaneseScriptProfile {
        var profile = JapaneseScriptProfile()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3041...0x3096).contains(v) || (0x309D...0x309F).contains(v) {
                profile.hasHiragana = true
            } else if v == 0x30FC {
                profile.hasProlongedSoundMark = true
            } else if (0x30A1...0x30FA).contains(v) || (0x30FD...0x30FF).contains(v)
                || (0x31F0...0x31FF).contains(v) || (0xFF66...0xFF9F).contains(v)
            {
                profile.hasKatakana = true
            } else if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v) || (0x20000...0x3134F).contains(v) || v == 0x3005
            {
                profile.hasKanji = true
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v)
                || (0xFF21...0xFF3A).contains(v) || (0xFF41...0xFF5A).contains(v)
            {
                profile.hasLatin = true
            } else if CharacterSet.letters.contains(scalar) {
                profile.hasOtherLetter = true
            }
        }
        return profile
    }

    private static func trimmedDiffCoreWithSharedAffix(_ lhs: String, _ rhs: String) -> (String, String, String) {
        let a = Array(lhs)
        let b = Array(rhs)
        var prefix = 0
        while prefix < a.count && prefix < b.count && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (a.count - prefix) && suffix < (b.count - prefix)
            && a[a.count - 1 - suffix] == b[b.count - 1 - suffix]
        {
            suffix += 1
        }
        let coreA = String(a[prefix..<(a.count - suffix)])
        let coreB = String(b[prefix..<(b.count - suffix)])
        let shared = String(a[0..<prefix]) + String(a[(a.count - suffix)..<a.count])
        return (coreA, coreB, shared)
    }

    private static let informalContractionExpansions: [String: [String]] = [
        "wanna": ["want", "to"], "gonna": ["going", "to"], "gotta": ["got", "to"],
        "kinda": ["kind", "of"], "sorta": ["sort", "of"], "lemme": ["let", "me"],
        "gimme": ["give", "me"], "dunno": ["do", "not", "know"], "ain't": ["am", "not"],
        "y'all": ["you", "all"], "cause": ["because"], "'cause": ["because"],
        "shoulda": ["should", "have"], "woulda": ["would", "have"], "coulda": ["could", "have"],
        "musta": ["must", "have"], "oughta": ["ought", "to"], "hafta": ["have", "to"],
        "lotta": ["lot", "of"], "outta": ["out", "of"],
    ]

    private static func isInformalContractionExpansion(_ first: [String], _ second: [String]) -> Bool {
        func matches(contraction: [String], expansion: [String]) -> Bool {
            guard contraction.count == 1, let forms = informalContractionExpansions[contraction[0]] else { return false }
            return forms == expansion
        }
        return matches(contraction: first, expansion: second) || matches(contraction: second, expansion: first)
    }

    private static let clauseBoundaryPunctuation: Set<Character> = [
        ",", "、", "。", "？", "！", "?", "!",
    ]

    static func fitsLimits(source: String?, destination: String) -> Bool {
        let target = normalized(destination)
        let original = source.map(normalized)
        let terms = [original, target].compactMap { $0 }
        return terms.allSatisfy { term in
            !term.isEmpty && term.count <= AutoLearnLimits.maximumCandidateCharacters
                && term.split(whereSeparator: \.isWhitespace).count <= maximumWords
                && term.contains(where: \.isLetter)
                && !term.contains(where: { clauseBoundaryPunctuation.contains($0) })
                && !term.unicodeScalars.contains {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                }
        } && original != target
    }

    private static let functionWords = Set("""
        a an the is was were am are be been being do does did have has had can could shall should will
        would may might must and or but if of to in on at for from with by as it its this that these
        those i me my we us our you your he him his she her they them their not no yes which who where
        when why how there here because although unless since until while whether i'm i've i'll i'd
        you're you've you'll you'd he's he'll he'd she's she'll she'd it's it'll it'd we're we've we'll
        we'd they're they've they'll they'd isn't aren't wasn't weren't hasn't haven't hadn't doesn't
        don't didn't can't couldn't shouldn't wouldn't won't mustn't shan't there's that's who's what's
        let's too than then cannot
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let irregularForms: [Set<String>] = [
        ["child", "children"], ["person", "people"], ["man", "men"], ["woman", "women"],
        ["mouse", "mice"], ["goose", "geese"], ["tooth", "teeth"], ["foot", "feet"],
        ["criterion", "criteria"], ["analysis", "analyses"], ["leaf", "leaves"], ["life", "lives"],
        ["go", "goes", "went", "gone"], ["run", "runs", "ran"], ["write", "writes", "wrote", "written"],
        ["see", "sees", "saw", "seen"], ["take", "takes", "took", "taken"],
        ["buy", "buys", "bought"], ["teach", "teaches", "taught"], ["think", "thinks", "thought"],
        ["feel", "feels", "felt"], ["do", "does", "did", "done"], ["have", "has", "had"],
        ["be", "am", "is", "are", "was", "were", "been"], ["come", "comes", "came"],
        ["eat", "eats", "ate", "eaten"], ["drink", "drinks", "drank", "drunk"],
        ["speak", "speaks", "spoke", "spoken"], ["good", "better", "best"], ["bad", "worse", "worst"],
    ]

    private static let irregularFormsByWord: [String: Set<String>] = {
        var index: [String: Set<String>] = [:]
        for family in irregularForms {
            for word in family { index[word, default: []].formUnion(family) }
        }
        return index
    }()
    private static let baseSuffixes = ["'s", "'", "s", "es", "ed", "ing", "er", "est", "ies", "ied", "ier", "iest"]
    private static let ySuffixes: Set<String> = ["ies", "ied", "ier", "iest"]
    private static let pluralEsSuffixes = ["s", "x", "z", "ch", "sh", "o"]
    private static let vowels = Set("aeiou")
    private static let nonDoublingConsonants = Set("wxy")

    private static func isInflection(_ first: String, _ second: String) -> Bool {
        guard first.contains(where: \.isLetter), second.contains(where: \.isLetter) else { return false }
        // A shared base must generate both complete forms.
        let candidates = possibleBases(first).union(possibleBases(second))
        return candidates.contains { base in
            var forms = regularForms(base)
            forms.insert(base)
            forms.formUnion(irregularFormsByWord[base] ?? [])
            return forms.contains(first) && forms.contains(second)
        }
    }

    private static func possibleBases(_ word: String) -> Set<String> {
        var candidates: Set<String> = [word]
        candidates.formUnion(irregularFormsByWord[word] ?? [])
        for suffix in baseSuffixes where word.hasSuffix(suffix) {
            let root = String(word.dropLast(suffix.count))
            var roots: Set<String> = [root, root + "e"]
            if ySuffixes.contains(suffix) { roots.insert(root + "y") }
            let letters = Array(root)
            if letters.count >= 2, letters.last == letters[letters.count - 2] {
                roots.insert(String(root.dropLast()))
            }
            for base in roots where base.count >= 3 || irregularFormsByWord[base] != nil {
                candidates.insert(base)
            }
        }
        return candidates
    }

    private static func regularForms(_ base: String) -> Set<String> {
        guard base.count >= 2, base.allSatisfy(\.isLetter) else { return [] }
        var forms: Set<String> = [base + "s", base + "'s", base + "ed", base + "ing",
            base + "er", base + "est"]
        if base.hasSuffix("s") { forms.insert(base + "'") }
        if pluralEsSuffixes.contains(where: { base.hasSuffix($0) }) {
            forms.insert(base + "es")
        }
        let letters = Array(base)
        if base.hasSuffix("y"), !vowels.contains(letters[letters.count - 2]) {
            let root = String(base.dropLast())
            forms.formUnion([root + "ies", root + "ied", root + "ier", root + "iest"])
        }
        if base.hasSuffix("e") {
            forms.formUnion([base + "d", base + "r", base + "st"])
            if !base.hasSuffix("ee") { forms.insert(String(base.dropLast()) + "ing") }
        }
        if letters.count >= 3, let last = letters.last,
            !vowels.contains(last), !nonDoublingConsonants.contains(last),
            vowels.contains(letters[letters.count - 2]), !vowels.contains(letters[letters.count - 3]) {
            let doubled = base + String(last)
            forms.formUnion([doubled + "ed", doubled + "ing", doubled + "er", doubled + "est"])
        }
        return forms
    }

    private static func words(_ text: String) -> [String] {
        normalized(text).lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }
}

enum AutoLearnContextualReadingGate {
    private static let japaneseReadingThreshold = 0.50
    private static let crossScriptPhoneticThreshold = 0.45

    private static let acronymReadings: [Character: String] = [
        "a": "ei", "b": "bi", "c": "shi", "d": "di", "e": "i", "f": "efu", "g": "ji",
        "h": "eichi", "i": "ai", "j": "jei", "k": "kei", "l": "eru", "m": "emu", "n": "enu",
        "o": "o", "p": "pi", "q": "kyu", "r": "aru", "s": "esu", "t": "ti", "u": "yu",
        "v": "bui", "w": "daburyu", "x": "ekkusu", "y": "wai", "z": "zetto",
    ]

    static func accepts(_ match: CorrectionDiffEngine.ReplacementMatch) -> Bool {
        let baseScore = similarity(for: match)
        let threshold = (containsJapaneseScript(match.source) && containsJapaneseScript(match.destination))
            ? japaneseReadingThreshold
            : crossScriptPhoneticThreshold
        if baseScore >= threshold {
            return true
        }

        // 文脈のない単漢字ペア（例: 単独の「早」→「速」）では、
        // CFStringTokenizer が音読みを返す場合があるため、代表的な送り仮名文脈での訓読み一致も確認する。
        if match.originalText == match.source,
            match.correctedText == match.destination,
            isSingleKanji(match.source),
            isSingleKanji(match.destination)
        {
            for suffix in ["く", "い"] {
                let probedOriginal = match.source + suffix
                let probedCorrected = match.destination + suffix
                let probedMatch = CorrectionDiffEngine.ReplacementMatch(
                    source: match.source,
                    destination: match.destination,
                    originalText: probedOriginal,
                    correctedText: probedCorrected,
                    sourceRange: probedOriginal.startIndex..<probedOriginal.index(probedOriginal.startIndex, offsetBy: match.source.count),
                    destinationRange: probedCorrected.startIndex..<probedCorrected.index(probedCorrected.startIndex, offsetBy: match.destination.count)
                )
                if similarity(for: probedMatch) >= japaneseReadingThreshold {
                    return true
                }
            }
        }
        return false
    }

    static func similarity(for match: CorrectionDiffEngine.ReplacementMatch) -> Double {
        let sourceReading = contextualReading(in: match.originalText, targetRange: match.sourceRange, fallback: match.source)
        let destinationReading = contextualReading(in: match.correctedText, targetRange: match.destinationRange, fallback: match.destination)

        let normalizedSource = normalizeLatin(sourceReading)
        let normalizedDestination = normalizeLatin(destinationReading)
        guard !normalizedSource.isEmpty, !normalizedDestination.isEmpty else { return 0 }

        let bothJapanese = containsJapaneseScript(match.source) && containsJapaneseScript(match.destination)
        if bothJapanese {
            return normalizedLevenshteinSimilarity(normalizedSource, normalizedDestination)
        }

        let sourceCandidates = phoneticCandidates(rawText: match.source, normalizedReading: normalizedSource)
        let destinationCandidates = phoneticCandidates(rawText: match.destination, normalizedReading: normalizedDestination)
        var best = 0.0
        for lhs in sourceCandidates {
            for rhs in destinationCandidates {
                best = max(best, crossScriptSimilarity(lhs, rhs))
            }
        }
        return best
    }

    /// 文脈全体に対して CFStringTokenizer (ja_JP) を走らせ、対象スパンに重なるトークンの読みを抽出する。
    /// 活用語尾など前後と1トークンに結合された場合は、共通未変更文字の読みを前後から除いて水増しを防ぐ。
    private static func contextualReading(
        in contextText: String,
        targetRange: Range<String.Index>,
        fallback: String
    ) -> String {
        let nsContext = contextText as NSString
        let targetNSRange = NSRange(targetRange, in: contextText)
        guard targetNSRange.location != NSNotFound, targetNSRange.length > 0, nsContext.length > 0 else {
            return standaloneReading(fallback)
        }

        let locale = Locale(identifier: "ja_JP") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            nsContext,
            CFRangeMake(0, nsContext.length),
            kCFStringTokenizerUnitWord,
            locale
        ) else {
            return standaloneReading(fallback)
        }

        var combinedReading = ""
        var coveredStart: Int?
        var coveredEnd = 0
        let targetEnd = targetNSRange.location + targetNSRange.length

        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let tokenStart = cfRange.location
            let tokenEnd = cfRange.location + cfRange.length
            guard tokenEnd > targetNSRange.location, tokenStart < targetEnd else {
                if tokenStart >= targetEnd { break }
                continue
            }

            if coveredStart == nil {
                coveredStart = tokenStart
            }
            coveredEnd = max(coveredEnd, tokenEnd)

            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String, !latin.isEmpty {
                combinedReading += latin
            } else {
                let rawToken = nsContext.substring(with: NSRange(location: tokenStart, length: cfRange.length))
                combinedReading += rawToken
            }
        }

        guard let spanStart = coveredStart, !combinedReading.isEmpty else {
            return standaloneReading(fallback)
        }

        var normalized = normalizeLatin(combinedReading)
        if spanStart < targetNSRange.location {
            let leadingText = nsContext.substring(with: NSRange(location: spanStart, length: targetNSRange.location - spanStart))
            let leadingReading = normalizeLatin(standaloneReading(leadingText))
            if !leadingReading.isEmpty, normalized.hasPrefix(leadingReading), normalized.count > leadingReading.count {
                normalized.removeFirst(leadingReading.count)
            }
        }
        if coveredEnd > targetEnd {
            let trailingText = nsContext.substring(with: NSRange(location: targetEnd, length: coveredEnd - targetEnd))
            let trailingReading = normalizeLatin(standaloneReading(trailingText))
            if !trailingReading.isEmpty, normalized.hasSuffix(trailingReading), normalized.count > trailingReading.count {
                normalized.removeLast(trailingReading.count)
            }
        }
        return normalized.isEmpty ? standaloneReading(fallback) : normalized
    }

    private static func standaloneReading(_ text: String) -> String {
        let nsText = text as NSString
        guard nsText.length > 0 else { return "" }
        let locale = Locale(identifier: "ja_JP") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            nsText,
            CFRangeMake(0, nsText.length),
            kCFStringTokenizerUnitWord,
            locale
        ) else {
            return text
        }
        var result = ""
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String, !latin.isEmpty {
                result += latin
            } else {
                result += nsText.substring(with: NSRange(location: cfRange.location, length: cfRange.length))
            }
        }
        return result.isEmpty ? text : result
    }

    private static func normalizeLatin(_ text: String) -> String {
        let stripped = text.applyingTransform(.stripDiacritics, reverse: false) ?? text
        return String(stripped.lowercased().unicodeScalars.filter { scalar in
            (0x61...0x7A).contains(scalar.value) || (0x30...0x39).contains(scalar.value)
        }.map(Character.init))
    }

    private static func phoneticCandidates(rawText: String, normalizedReading: String) -> [String] {
        var candidates = [normalizedReading]
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if (2...5).contains(trimmed.count),
            trimmed.unicodeScalars.allSatisfy({ (0x41...0x5A).contains($0.value) })
        {
            let spelledOut = trimmed.lowercased().compactMap { acronymReadings[$0] }.joined()
            if !spelledOut.isEmpty {
                candidates.append(spelledOut)
            }
        }
        return candidates
    }

    private static func crossScriptSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let phoneticLHS = phoneticKey(lhs)
        let phoneticRHS = phoneticKey(rhs)
        let direct = normalizedLevenshteinSimilarity(phoneticLHS, phoneticRHS)

        let consonantsLHS = consonantSkeleton(phoneticLHS)
        let consonantsRHS = consonantSkeleton(phoneticRHS)
        guard !consonantsLHS.isEmpty, !consonantsRHS.isEmpty else {
            return direct
        }
        let minLen = min(phoneticLHS.count, phoneticRHS.count)
        let maxLen = max(phoneticLHS.count, phoneticRHS.count)
        if minLen == 0 || maxLen >= minLen * 4 {
            return direct
        }
        let consonantSim = normalizedLevenshteinSimilarity(consonantsLHS, consonantsRHS)
        return max(direct, consonantSim)
    }

    private static func phoneticKey(_ text: String) -> String {
        var value = text
        let digraphs: [(String, String)] = [
            ("ph", "f"), ("qu", "kw"), ("ck", "k"), ("ee", "i"), ("ea", "i"),
            ("oo", "u"), ("ou", "o"), ("sh", "s"), ("ch", "c"),
            ("x", "ks"), ("v", "b"),
        ]
        for (target, replacement) in digraphs {
            value = value.replacingOccurrences(of: target, with: replacement)
        }
        // Only reduce English r-colored vowels (er/or/ar/ur -> a) when not followed by a vowel,
        // preserving Japanese romaji r-syllables (kurodo, kasoru, ansoropikku) and before l->r.
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        let rReducedChars = Array(value)
        var rReduced = ""
        var idx = 0
        while idx < rReducedChars.count {
            let ch = rReducedChars[idx]
            if idx + 1 < rReducedChars.count,
                (ch == "a" || ch == "e" || ch == "o" || ch == "u"),
                rReducedChars[idx + 1] == "r"
            {
                let nextAfterR: Character? = (idx + 2 < rReducedChars.count) ? rReducedChars[idx + 2] : nil
                if nextAfterR == nil || !vowels.contains(nextAfterR!) {
                    rReduced.append("a")
                    idx += 2
                    continue
                }
            }
            rReduced.append(ch)
            idx += 1
        }
        rReduced = rReduced.replacingOccurrences(of: "l", with: "r")
        let cChars = Array(rReduced)
        var normalized = ""
        for i in cChars.indices {
            let ch = cChars[i]
            if ch == "c" {
                let next: Character? = (i + 1 < cChars.count) ? cChars[i + 1] : nil
                if let next, next == "e" || next == "i" || next == "y" {
                    normalized.append("s")
                } else {
                    normalized.append("k")
                }
            } else if ch == "q" {
                normalized.append("k")
            } else {
                normalized.append(ch)
            }
        }
        var collapsed = ""
        var previous: Character?
        for character in normalized {
            if character == previous, !vowels.contains(character) {
                continue
            }
            collapsed.append(character)
            previous = character
        }
        return collapsed
    }

    private static func consonantSkeleton(_ text: String) -> String {
        String(text.filter { !"aeiou".contains($0) })
    }

    private static func normalizedLevenshteinSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(lhs)
        let b = Array(rhs)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 0 }
        if a == b { return 1.0 }

        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + cost
                )
            }
            swap(&previous, &current)
        }
        return 1.0 - (Double(previous[b.count]) / Double(maxLen))
    }

    private static func containsJapaneseScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF:
                return true
            default:
                return false
            }
        }
    }

    private static func isSingleKanji(_ text: String) -> Bool {
        guard text.count == 1, let scalar = text.unicodeScalars.first, text.unicodeScalars.count == 1 else {
            return false
        }
        return (0x3400...0x4DBF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
    }
}

struct AutoLearnLocalReviewer: Sendable {
    private let logger = Logger(subsystem: "com.ryoyayahagi.autokoe", category: "AutoLearnLocalReview")

    func review(_ candidates: [AutoLearnReviewCandidate],
        reviewID: UUID = UUID()) async throws -> [AutoLearnReviewDecision] {
        var decisions: [AutoLearnReviewDecision] = []
        for candidate in candidates {
            await Task.yield()
            try Task.checkCancellation()
            let original = candidate.originalText.precomposedStringWithCanonicalMapping
            let corrected = candidate.correctedText.precomposedStringWithCanonicalMapping
            guard original.count <= 1_024, corrected.count <= 1_024,
                let match = CorrectionDiffEngine.replacementMatch(from: .init(original: original, corrected: corrected)),
                AutoLearnLocalReviewPolicy.accepts(source: match.source, destination: match.destination),
                AutoLearnContextualReadingGate.accepts(match) else {
                logger.notice("Auto Learn candidate skipped reviewID=\(reviewID.uuidString, privacy: .public) candidateID=\(candidate.candidateID.uuidString, privacy: .public) reason=localFilterRejected")
                continue
            }
            decisions.append(.init(candidateID: candidate.candidateID, learningAction: .addReplacementOnly,
                incorrectTextToReplace: match.source, correctedVocabularyTerm: match.destination))
        }
        return AutoLearnSuggestionLimiter.limit(decisions, candidates: candidates)
    }
}
