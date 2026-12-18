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
        "共有", "確認", "作成", "追加", "変更", "実行", "詳細", "概要", "一覧",
        "履歴", "通知", "開始", "終了", "名前", "日付", "情報", "状態", "戻る",
        "進む", "印刷",
    ]

    static let boundKanjiSuffixes: Set<Character> = Set("料室量率費感者員先元前後中内外上下群書法用性")

    static let particlesAndAux: Set<String> = [
        "の", "を", "に", "は", "が", "で", "と", "も", "へ", "や", "から", "まで",
        "より", "など", "て", "た", "だ", "です", "ます", "する", "した", "して",
        "いる", "ある", "なる", "れる", "られる", "ない", "こと", "もの", "ため",
        "よう", "ので", "のに", "けど", "けれど", "し", "か", "ね", "よ", "わ",
        "への", "での", "との", "には", "では", "とは", "について",
        "ください", "します", "しました", "進めます", "行います", "書きます", "見ます",
        "始めます", "回します", "確認", "更新", "作成", "追加", "変更", "実行",
    ]

    static let everydayProtectedWords: Set<String> = [
        "会議", "使用", "時間", "確認", "修正", "開発", "結果", "会社", "開始",
        "政策", "性格", "会計", "市場", "配列", "対象", "仕様", "移行", "以降",
        "検証", "供用",
    ]

    /// Semantic collocations where the spoken original word carries clear intended meaning.
    /// When matched in the same spoken sentence, hold/abstain rather than auto-replacing.
    static let originalWordProtectedCollocations: [String: Set<String>] = [
        "使用": [
            "許可", "禁止", "制限", "取りやめ", "中止", "不可", "料金", "方法",
            "開始", "終了", "頻度", "回数", "継続", "再開", "停止", "控える", "控え",
        ],
        "配列": [
            "添字", "要素", "インデックス", "長さ", "サイズ", "宣言", "初期化",
            "先頭", "末尾", "次元",
        ],
        "以降": ["来週", "来月", "来年", "明日", "昨日", "以前", "今月", "今年"],
        "交渉": ["価格", "継続", "難航", "決裂", "成立", "開始", "条件", "先方"],
        "会議": ["定例", "参加", "開催", "議事録", "出席", "欠席", "招集"],
        "対照": ["比較", "実験", "群", "対照的"],
    ]

    /// Offline hiragana reading map for common ASCII tech terms so katakana ASR output
    /// (e.g., ドッカー -> Docker, ギットハブ -> GitHub) matches locally without network access.
    private static let knownASCIIReadings: [String: String] = [
        "github": "ぎっとはぶ",
        "docker": "どっかー",
        "autokoe": "おーとこえ",
        "claude": "くろーど",
        "onnx": "おんえっくす",
        "swift": "すいふと",
        "xcode": "えっくすこーど",
        "python": "ぱいそん",
        "typescript": "たいぷすくりぷと",
        "kubernetes": "くーばねてぃす",
        "postgres": "ぽすぐれす",
        "redis": "れでぃす",
        "slack": "すらっく",
        "notion": "のーしょん",
        "figma": "ふぃぐま",
        "homebrew": "ほーむぶりゅー",
    ]

    static let minimumSalienceScore: Double = 1.5
    private static let windowTitleWeight: Double = 2.0
    private static let windowTitleCap: Double = 3.2
    private static let focusedTextWeight: Double = 1.5
    private static let focusedTextCap: Double = 3.0
    private static let ocrTextWeight: Double = 0.5
    /// Strictly below minimumSalienceScore so background OCR alone can never trigger replacement.
    private static let ocrTextCap: Double = 1.1
    private static let rerankerContextWindowUTF16: Int = 64

    private let reranker: any ScreenContextReranker

    init(reranker: any ScreenContextReranker = NoOpScreenContextReranker()) {
        self.reranker = reranker
    }

    func correct(_ text: String, using snapshot: ScreenContextSnapshot?, now: Date = Date()) -> String {
        guard !text.isEmpty, let snapshot else { return text }
        guard snapshot.isValid(at: now), !snapshot.isBlockedByPrivacy else { return text }

        let index = buildScreenIndex(from: snapshot)
        guard !index.byReading.isEmpty else { return text }

        let tokens = tokenizeText(text)
        guard !tokens.isEmpty else { return text }

        let nsText = text as NSString
        var replacements: [(NSRange, String)] = []

        for (idx, token) in tokens.enumerated() {
            guard isValidRange(token.range, in: nsText) else { continue }
            guard isReplaceableSourceToken(token.surface) else { continue }
            guard let reading = normalizedHiraganaReading(for: token.surface, latinHint: token.latin) else { continue }
            if hasProtectedOriginalCollocation(sourceSurface: token.surface, nsText: nsText, range: token.range) {
                continue
            }

            let srcCtx = extractLocalContext(nsText: nsText, tokens: tokens, index: idx)
            var chosen: String?
            var targetRange = token.range

            if let candMap = index.byReading[reading], !candMap.isEmpty {
                let compat = candMap.filter { isScriptCompatible(source: token.surface, candidate: $0.key, tier: 1) }
                if compat.count == 1, let (onlySurf, onlyProf) = compat.first {
                    if onlySurf != token.surface, onlyProf.axLocationScore >= Self.minimumSalienceScore {
                        chosen = onlySurf
                    } else if onlySurf == token.surface,
                              scoreContextMatch(source: srcCtx, occurrences: onlyProf.occurrences) < 2.0 {
                        if let t2 = resolveTier2Phonetic(
                            sourceSurface: token.surface,
                            sourceReading: reading,
                            sourceContext: srcCtx,
                            index: index,
                            allowUnanchoredSelfOverride: true,
                            selfInAX: onlyProf.axLocationScore > 0.0
                        ), t2 != token.surface {
                            chosen = t2
                        }
                    }
                } else if compat.count > 1 {
                    if let resolved = resolveStage1_5(
                        sourceSurface: token.surface,
                        sourceContext: srcCtx,
                        candidates: compat
                    ), resolved != token.surface {
                        chosen = resolved
                    } else {
                        let leftStart = max(0, token.range.location - Self.rerankerContextWindowUTF16)
                        let leftRange = NSRange(location: leftStart, length: token.range.location - leftStart)
                        let rightStart = token.range.location + token.range.length
                        let rightLen = min(Self.rerankerContextWindowUTF16, max(0, nsText.length - rightStart))
                        let rightRange = NSRange(location: rightStart, length: rightLen)
                        let left = isValidRange(leftRange, in: nsText) ? nsText.substring(with: leftRange) : ""
                        let right = isValidRange(rightRange, in: nsText) ? nsText.substring(with: rightRange) : ""
                        if let reranked = reranker.rerank(
                            candidates: compat.keys.sorted(),
                            leftContext: left,
                            rightContext: right
                        ), let prof = compat[reranked], prof.axLocationScore >= Self.minimumSalienceScore,
                           reranked != token.surface {
                            chosen = reranked
                        }
                    }
                }
            } else {
                // Tier 2 phonetic mora-distance matcher (only when Tier 1 had 0 exact hits)
                if let t2 = resolveTier2Phonetic(
                    sourceSurface: token.surface,
                    sourceReading: reading,
                    sourceContext: srcCtx,
                    index: index,
                    allowUnanchoredSelfOverride: false,
                    selfInAX: false
                ), t2 != token.surface {
                    chosen = t2
                } else if let splitHit = resolveKatakanaPrefixSplit(
                    sourceSurface: token.surface,
                    sourceReading: reading,
                    index: index
                ) {
                    let prefixUTF16Len = (splitHit.prefixSurface as NSString).length
                    let prefixRange = NSRange(location: token.range.location, length: prefixUTF16Len)
                    if isValidRange(prefixRange, in: nsText), splitHit.replacement != splitHit.prefixSurface {
                        chosen = splitHit.replacement
                        targetRange = prefixRange
                    }
                }
            }

            guard let finalReplacement = chosen else { continue }
            if isBoundSuffixCompound(token: token, nsText: nsText, screenFullTexts: index.fullTexts, candidate: finalReplacement) {
                continue
            }
            guard isValidRange(targetRange, in: nsText) else { continue }
            guard nsText.substring(with: targetRange) != finalReplacement else { continue }
            replacements.append((targetRange, finalReplacement))
        }

        guard !replacements.isEmpty else { return text }

        // Sort ascending and deduplicate overlapping ranges before applying right-to-left
        let sorted = replacements.sorted { $0.0.location < $1.0.location }
        var nonOverlapping: [(NSRange, String)] = []
        var lastEnd = 0
        for item in sorted {
            if item.0.location >= lastEnd {
                nonOverlapping.append(item)
                lastEnd = item.0.location + item.0.length
            }
        }

        let mutable = NSMutableString(string: text)
        for (range, replacement) in nonOverlapping.reversed() {
            if range.location >= 0, range.location + range.length <= mutable.length {
                mutable.replaceCharacters(in: range, with: replacement)
            }
        }
        return mutable as String
    }

    // MARK: - Internal Data Types

    private enum SourceKind {
        case windowTitle
        case focusedText
        case ocrText
    }

    private enum ScriptKind {
        case kanji
        case katakana
        case ascii
        case other
    }

    private struct Token {
        let surface: String
        let range: NSRange
        let latin: String?
    }

    private struct LocalContext {
        let directLeft: String?
        let directRight: String?
        let skipLeft: String?
        let skipRight: String?
        let leftChar2: String?
        let rightChar2: String?
        let sentenceContent: Set<String>
    }

    private struct CandidateProfile {
        let surface: String
        let reading: String
        let locationScore: Double
        let axLocationScore: Double
        let ocrOnly: Bool
        let axOccurrences: [LocalContext]
        let ocrOccurrences: [LocalContext]
        let occurrences: [LocalContext]
    }

    private struct ScreenIndex {
        let byReading: [String: [String: CandidateProfile]]
        let allSurfaces: Set<String>
        let fullTexts: [String]
    }

    private struct Mora {
        let raw: String
        let baseConsonant: String
        let vowel: String
        let voiced: Int // 0=plain, 1=dakuten, 2=handakuten
        let palatal: Bool
    }

    // MARK: - Indexing

    private func buildScreenIndex(from snapshot: ScreenContextSnapshot) -> ScreenIndex {
        let sources: [(SourceKind, String?)] = [
            (.windowTitle, snapshot.windowTitle),
            (.focusedText, snapshot.focusedSurroundingText),
            (.ocrText, snapshot.ocrText),
        ]

        var countsBySurface: [String: (title: Int, focused: Int, ocr: Int)] = [:]
        var proximityBySurface: [String: Double] = [:]
        var axOccsBySurface: [String: [LocalContext]] = [:]
        var ocrOccsBySurface: [String: [LocalContext]] = [:]
        var readingBySurface: [String: String] = [:]
        var allSurfaces: Set<String> = []
        var fullTexts: [String] = []

        for (kind, maybeText) in sources {
            guard let sourceText = maybeText, !sourceText.isEmpty else { continue }
            fullTexts.append(sourceText)
            let nsText = sourceText as NSString
            let tokens = tokenizeText(sourceText)
            let totalLen = max(Double(nsText.length), 1.0)

            for (idx, token) in tokens.enumerated() {
                allSurfaces.insert(token.surface)
                guard isValidContextCandidate(token.surface) else { continue }
                guard let reading = normalizedHiraganaReading(for: token.surface, latinHint: token.latin) else { continue }

                readingBySurface[token.surface] = reading
                var counts = countsBySurface[token.surface] ?? (0, 0, 0)
                switch kind {
                case .windowTitle:
                    counts.title += 1
                case .focusedText:
                    counts.focused += 1
                    let endPos = Double(token.range.location + token.range.length)
                    let prox = 0.4 * min(1.0, max(0.0, endPos / totalLen))
                    if prox > (proximityBySurface[token.surface] ?? 0.0) {
                        proximityBySurface[token.surface] = prox
                    }
                case .ocrText:
                    counts.ocr += 1
                }
                countsBySurface[token.surface] = counts
                let locCtx = extractLocalContext(nsText: nsText, tokens: tokens, index: idx)
                if kind == .ocrText {
                    ocrOccsBySurface[token.surface, default: []].append(locCtx)
                } else {
                    axOccsBySurface[token.surface, default: []].append(locCtx)
                }
            }
        }

        var byReading: [String: [String: CandidateProfile]] = [:]
        for (surface, counts) in countsBySurface {
            guard let reading = readingBySurface[surface] else { continue }
            let titleScore = counts.title > 0
                ? min(Self.windowTitleCap, Self.windowTitleWeight * (1.0 + 0.35 * log(Double(counts.title))))
                : 0.0
            let focusedScore = counts.focused > 0
                ? min(Self.focusedTextCap, Self.focusedTextWeight * (1.0 + 0.35 * log(Double(counts.focused))) + (proximityBySurface[surface] ?? 0.0))
                : 0.0
            let ocrScore = counts.ocr > 0
                ? min(Self.ocrTextCap, Self.ocrTextWeight * (1.0 + 0.35 * log(Double(counts.ocr))))
                : 0.0
            let axScore = titleScore + focusedScore
            let totalLoc = axScore + ocrScore
            let axOccs = axOccsBySurface[surface] ?? []
            let ocrOccs = ocrOccsBySurface[surface] ?? []

            let profile = CandidateProfile(
                surface: surface,
                reading: reading,
                locationScore: totalLoc,
                axLocationScore: axScore,
                ocrOnly: axScore == 0.0 && ocrScore > 0.0,
                axOccurrences: axOccs,
                ocrOccurrences: ocrOccs,
                occurrences: axOccs + ocrOccs
            )
            byReading[reading, default: [:]][surface] = profile
        }

        return ScreenIndex(byReading: byReading, allSurfaces: allSurfaces, fullTexts: fullTexts)
    }

    // MARK: - Stage 1.5 Local Context Disambiguation

    private func resolveStage1_5(
        sourceSurface: String,
        sourceContext: LocalContext,
        candidates: [String: CandidateProfile]
    ) -> String? {
        struct ScoredCandidate {
            let surface: String
            let axTotal: Double
            let axLoc: Double
            let axCtx: Double
            let defTotal: Double
            let defCtx: Double
            let profile: CandidateProfile
        }

        let scored = candidates.map { (surf, prof) -> ScoredCandidate in
            let axCtx = scoreContextMatch(source: sourceContext, occurrences: prof.axOccurrences)
            let allCtx = scoreContextMatch(source: sourceContext, occurrences: prof.occurrences)
            return ScoredCandidate(
                surface: surf,
                axTotal: prof.axLocationScore + axCtx,
                axLoc: prof.axLocationScore,
                axCtx: axCtx,
                defTotal: prof.locationScore + allCtx,
                defCtx: allCtx,
                profile: prof
            )
        }.sorted { lhs, rhs in
            if lhs.axTotal != rhs.axTotal { return lhs.axTotal > rhs.axTotal }
            if lhs.axCtx != rhs.axCtx { return lhs.axCtx > rhs.axCtx }
            return lhs.axLoc > rhs.axLoc
        }

        guard scored.count >= 2 else { return nil }
        let c1 = scored[0]
        let c2 = scored[1]

        // Gate 1: Salience (AX/Title only)
        guard c1.axLoc >= Self.minimumSalienceScore else { return nil }

        // Gate 2: Source-context protection (protect source when it has a Strong Anchor)
        let sourcePresent = candidates[sourceSurface] != nil
        if let srcProf = candidates[sourceSurface] {
            let srcCtxScore = scoreContextMatch(source: sourceContext, occurrences: srcProf.occurrences)
            if srcCtxScore >= 2.0 {
                return nil
            }
        }

        // Gate 5: Bidirectional conflict guard (defensive: includes rival OCR context)
        if c1.axCtx >= 2.0 && c2.defCtx >= 2.0 {
            return nil
        }

        // Gate 3 & 4: Evidence sufficiency + margin/ratio (c1 uses AX/Title only; c2 uses defensive total)
        if c1.axCtx >= 2.0 {
            if (c1.axCtx - c2.defCtx) >= 2.0,
               (c1.axTotal - c2.defTotal) >= 1.8,
               (c1.axTotal / max(c2.defTotal, 0.5)) >= 1.4 {
                return c1.surface
            }
            return nil
        }

        // Case B: source not on screen, dominant AX/title vs OCR-only runner-up
        if !sourcePresent, c1.profile.axLocationScore >= 3.0, c2.profile.ocrOnly {
            if (c1.axTotal - c2.defTotal) >= 1.8, (c1.axTotal / max(c2.defTotal, 0.5)) >= 1.5 {
                return c1.surface
            }
        }

        return nil
    }

    // MARK: - Tier 2 Safe Phonetic Mora Distance

    private func resolveTier2Phonetic(
        sourceSurface: String,
        sourceReading: String,
        sourceContext: LocalContext,
        index: ScreenIndex,
        allowUnanchoredSelfOverride: Bool,
        selfInAX: Bool
    ) -> String? {
        if index.allSurfaces.contains(sourceSurface) && !allowUnanchoredSelfOverride {
            return nil
        }

        let isEveryday = Self.everydayProtectedWords.contains(sourceSurface)
        var qualifying: [String] = []

        for (candReading, profiles) in index.byReading {
            if candReading == sourceReading { continue }
            let (cost, moraLen) = moraDistance(sourceReading, candReading)
            if moraLen < 3 { continue }
            if moraLen == 3 && cost > 0.50 { continue }
            if moraLen == 4 && cost > 0.65 { continue }
            if moraLen >= 5 && (cost > 1.00 || (cost / Double(moraLen)) > 0.22) { continue }

            for (surf, prof) in profiles {
                if surf == sourceSurface { continue }
                guard isScriptCompatible(source: sourceSurface, candidate: surf, tier: 2) else { continue }
                // Positive promotion uses AX/Title salience and context exclusively
                let axLoc = prof.axLocationScore
                let ctxScore = scoreContextMatch(source: sourceContext, occurrences: prof.axOccurrences)

                if allowUnanchoredSelfOverride {
                    let minOverrideCtx = selfInAX ? 3.5 : 3.0
                    if ctxScore < minOverrideCtx { continue }
                }
                if isEveryday && ctxScore < 2.0 { continue }

                // Same-length voicing/dakuten slip only (blocks length-changing 'ー' insertions)
                let longKataInternalAnchor = isPureKatakana(sourceSurface)
                    && isPureKatakana(surf)
                    && sourceSurface.count == surf.count
                    && moraLen >= 7
                    && cost <= 0.25
                    && (cost / Double(moraLen)) <= 0.05

                if moraLen == 3 {
                    if axLoc < 2.0 || ctxScore < 2.0 { continue }
                } else if moraLen == 4 {
                    if ctxScore >= 2.0 {
                        if axLoc < 1.5 { continue }
                    } else if ctxScore >= 0.8 {
                        if axLoc < 2.0 { continue }
                    } else {
                        continue
                    }
                } else {
                    if axLoc < 1.5 { continue }
                    if ctxScore < 0.8 && !longKataInternalAnchor { continue }
                }
                qualifying.append(surf)
            }
        }

        return qualifying.count == 1 ? qualifying.first : nil
    }

    // MARK: - Compound Katakana Prefix Splitting

    private func resolveKatakanaPrefixSplit(
        sourceSurface: String,
        sourceReading: String,
        index: ScreenIndex
    ) -> (replacement: String, prefixSurface: String)? {
        guard isPureKatakana(sourceSurface), sourceSurface.count >= 4 else { return nil }
        var exactMatches: [(String, String)] = []
        var phoneticMatches: [(String, String)] = []
        var seenExact: Set<String> = []
        var seenPhonetic: Set<String> = []

        for (candReading, profiles) in index.byReading {
            guard candReading.count >= 3 else { continue }
            if sourceReading.hasPrefix(candReading), sourceReading.count - candReading.count >= 2 {
                let prefixSurface = String(sourceSurface.prefix(candReading.count))
                for (surf, prof) in profiles {
                    guard prof.axLocationScore >= Self.minimumSalienceScore else { continue }
                    let ck = scriptKind(surf)
                    guard ck == .ascii || ck == .katakana else { continue }
                    if surf != prefixSurface {
                        let key = "\(surf)|\(prefixSurface)"
                        if seenExact.insert(key).inserted {
                            exactMatches.append((surf, prefixSurface))
                        }
                    }
                }
                continue
            }

            for (surf, prof) in profiles {
                guard prof.axLocationScore >= Self.minimumSalienceScore else { continue }
                let ck = scriptKind(surf)
                guard ck == .ascii || ck == .katakana else { continue }
                for occ in prof.axOccurrences {
                    guard let rightTok = occ.directRight,
                          isPureKatakana(rightTok),
                          rightTok.count >= 3,
                          sourceSurface.hasSuffix(rightTok),
                          sourceSurface.count > rightTok.count + 2 else { continue }
                    let prefixLen = sourceSurface.count - rightTok.count
                    let prefixSurface = String(sourceSurface.prefix(prefixLen))
                    let prefixRead = katakanaToHiragana(prefixSurface)
                    let (cost, moraLen) = moraDistance(prefixRead, candReading)
                    if moraLen >= 3, cost <= 0.50, surf != prefixSurface {
                        let key = "\(surf)|\(prefixSurface)"
                        if seenPhonetic.insert(key).inserted {
                            phoneticMatches.append((surf, prefixSurface))
                        }
                    }
                }
            }
        }

        if exactMatches.count == 1, let first = exactMatches.first {
            return (first.0, first.1)
        }
        if exactMatches.isEmpty, phoneticMatches.count == 1, let first = phoneticMatches.first {
            return (first.0, first.1)
        }
        return nil
    }

    private func hasProtectedOriginalCollocation(sourceSurface: String, nsText: NSString, range: NSRange) -> Bool {
        guard let collocations = Self.originalWordProtectedCollocations[sourceSurface] else { return false }
        let (sentStart, sentEnd) = sentenceBounds(in: nsText, around: range)
        let beforeRange = NSRange(location: sentStart, length: max(0, range.location - sentStart))
        let afterStart = range.location + range.length
        let afterRange = NSRange(location: afterStart, length: max(0, sentEnd - afterStart))
        let before = isValidRange(beforeRange, in: nsText) ? nsText.substring(with: beforeRange) : ""
        let after = isValidRange(afterRange, in: nsText) ? nsText.substring(with: afterRange) : ""
        let sentenceOther = before + after
        return collocations.contains { sentenceOther.contains($0) }
    }

    // MARK: - Context Extraction & Scoring

    private func extractLocalContext(nsText: NSString, tokens: [Token], index: Int) -> LocalContext {
        let tok = tokens[index]
        let (sentStart, sentEnd) = sentenceBounds(in: nsText, around: tok.range)

        var directLeft: String?
        var skipLeft: String?
        var leftSkipped = 0
        if index > 0 {
            for j in stride(from: index - 1, through: 0, by: -1) {
                let t = tokens[j]
                if t.range.location < sentStart { break }
                if isContentToken(t.surface) {
                    if leftSkipped == 0 {
                        directLeft = t.surface
                    } else {
                        skipLeft = t.surface
                    }
                    break
                }
                leftSkipped += 1
                if leftSkipped > 1 { break }
            }
        }

        var directRight: String?
        var skipRight: String?
        var rightSkipped = 0
        if index + 1 < tokens.count {
            for j in (index + 1)..<tokens.count {
                let t = tokens[j]
                if t.range.location + t.range.length > sentEnd { break }
                if isContentToken(t.surface) {
                    if rightSkipped == 0 {
                        directRight = t.surface
                    } else {
                        skipRight = t.surface
                    }
                    break
                }
                rightSkipped += 1
                if rightSkipped > 1 { break }
            }
        }

        let leftBoundaryStart = max(sentStart, tok.range.location - 2)
        let leftBoundaryRange = NSRange(location: leftBoundaryStart, length: tok.range.location - leftBoundaryStart)
        let leftRaw = isValidRange(leftBoundaryRange, in: nsText) ? nsText.substring(with: leftBoundaryRange) : ""
        let leftChar2: String? = (leftRaw.count >= 2 && !isPureHiragana(leftRaw) && !leftRaw.contains(where: \.isWhitespace)) ? leftRaw : nil

        let rightStart = tok.range.location + tok.range.length
        let rightLen = min(2, max(0, sentEnd - rightStart))
        let rightBoundaryRange = NSRange(location: rightStart, length: rightLen)
        let rightRaw = isValidRange(rightBoundaryRange, in: nsText) ? nsText.substring(with: rightBoundaryRange) : ""
        let rightChar2: String? = (rightRaw.count >= 2 && !isPureHiragana(rightRaw) && !rightRaw.contains(where: \.isWhitespace)) ? rightRaw : nil

        var sentenceContent: Set<String> = []
        var cLeft = 0
        if index > 0 {
            for j in stride(from: index - 1, through: 0, by: -1) {
                if tokens[j].range.location < sentStart { break }
                if isContentToken(tokens[j].surface) {
                    sentenceContent.insert(tokens[j].surface)
                    cLeft += 1
                    if cLeft >= 3 { break }
                }
            }
        }
        var cRight = 0
        if index + 1 < tokens.count {
            for j in (index + 1)..<tokens.count {
                if tokens[j].range.location + tokens[j].range.length > sentEnd { break }
                if isContentToken(tokens[j].surface) {
                    sentenceContent.insert(tokens[j].surface)
                    cRight += 1
                    if cRight >= 3 { break }
                }
            }
        }

        return LocalContext(
            directLeft: directLeft,
            directRight: directRight,
            skipLeft: skipLeft,
            skipRight: skipRight,
            leftChar2: leftChar2,
            rightChar2: rightChar2,
            sentenceContent: sentenceContent
        )
    }

    private func sentenceBounds(in nsText: NSString, around range: NSRange) -> (Int, Int) {
        let delimiters = CharacterSet(charactersIn: "。！？\n")
        let searchLeftStart = max(0, range.location - 96)
        let leftRange = NSRange(location: searchLeftStart, length: range.location - searchLeftStart)
        let foundLeft = nsText.rangeOfCharacter(from: delimiters, options: .backwards, range: leftRange)
        let sentStart = foundLeft.location != NSNotFound ? foundLeft.location + foundLeft.length : searchLeftStart

        let rightStart = range.location + range.length
        let rightLen = min(96, max(0, nsText.length - rightStart))
        let rightRange = NSRange(location: rightStart, length: rightLen)
        let foundRight = nsText.rangeOfCharacter(from: delimiters, options: [], range: rightRange)
        let sentEnd = foundRight.location != NSNotFound ? foundRight.location : (rightStart + rightLen)
        return (sentStart, sentEnd)
    }

    private func scoreContextMatch(source: LocalContext, occurrences: [LocalContext]) -> Double {
        var best = 0.0
        for occ in occurrences {
            var score = 0.0
            var matchedTokens: Set<String> = []

            if let dl = source.directLeft, dl == occ.directLeft || dl == occ.skipLeft {
                score += 3.0
                matchedTokens.insert(dl)
            } else if let lc2 = source.leftChar2, lc2 == occ.leftChar2 {
                score += 2.2
            } else if let sl = source.skipLeft, sl == occ.skipLeft || sl == occ.directLeft {
                score += 2.0
                matchedTokens.insert(sl)
            }

            if let dr = source.directRight, dr == occ.directRight || dr == occ.skipRight {
                score += 3.0
                matchedTokens.insert(dr)
            } else if let rc2 = source.rightChar2, rc2 == occ.rightChar2 {
                score += 2.2
            } else if let sr = source.skipRight, sr == occ.skipRight || sr == occ.directRight {
                score += 2.0
                matchedTokens.insert(sr)
            }

            let shared = source.sentenceContent.intersection(occ.sentenceContent).subtracting(matchedTokens)
            if !shared.isEmpty {
                score += min(1.6, 0.8 * Double(shared.count))
            }

            if score > best {
                best = score
            }
        }
        return best
    }

    private func isBoundSuffixCompound(
        token: Token,
        nsText: NSString,
        screenFullTexts: [String],
        candidate: String
    ) -> Bool {
        guard isPureKanji(token.surface), token.surface.count == 2 else { return false }
        let rightStart = token.range.location + token.range.length
        guard rightStart < nsText.length else { return false }
        let nextRange = NSRange(location: rightStart, length: 1)
        guard isValidRange(nextRange, in: nsText) else { return false }
        let nextStr = nsText.substring(with: nextRange)
        guard let nextChar = nextStr.first, Self.boundKanjiSuffixes.contains(nextChar) else { return false }
        // Confirm the character after the bound suffix is NOT another kanji (3-char compound boundary)
        if rightStart + 1 < nsText.length {
            let afterNext = nsText.substring(with: NSRange(location: rightStart + 1, length: 1))
            if isPureKanji(afterNext) { return false }
        }
        let replacedCompound = candidate + nextStr
        return !screenFullTexts.contains { $0.contains(replacedCompound) }
    }

    // MARK: - Mora Distance

    private static let smallYoon: Set<Character> = Set("ゃゅょぁぃぅぇぉ")
    private static let voicedToPlain: [Character: Character] = [
        "が": "か", "ぎ": "き", "ぐ": "く", "げ": "け", "ご": "こ",
        "ざ": "さ", "じ": "し", "ず": "す", "ぜ": "せ", "ぞ": "そ",
        "だ": "た", "ぢ": "ち", "づ": "つ", "で": "て", "ど": "と",
        "ば": "は", "び": "ひ", "ぶ": "ふ", "べ": "へ", "ぼ": "ほ",
        "ぱ": "は", "ぴ": "ひ", "ぷ": "ふ", "ぺ": "へ", "ぽ": "ほ",
        "ゔ": "う",
    ]
    private static let handakuten: Set<Character> = Set("ぱぴぷぺぽ")
    private static let kanaRowVowel: [Character: (String, String)] = [
        "あ": ("", "a"), "い": ("", "i"), "う": ("", "u"), "え": ("", "e"), "お": ("", "o"),
        "か": ("k", "a"), "き": ("k", "i"), "く": ("k", "u"), "け": ("k", "e"), "こ": ("k", "o"),
        "さ": ("s", "a"), "し": ("s", "i"), "す": ("s", "u"), "せ": ("s", "e"), "そ": ("s", "o"),
        "た": ("t", "a"), "ち": ("t", "i"), "つ": ("t", "u"), "て": ("t", "e"), "と": ("t", "o"),
        "な": ("n", "a"), "に": ("n", "i"), "ぬ": ("n", "u"), "ね": ("n", "e"), "の": ("n", "o"),
        "は": ("h", "a"), "ひ": ("h", "i"), "ふ": ("h", "u"), "へ": ("h", "e"), "ほ": ("h", "o"),
        "ま": ("m", "a"), "み": ("m", "i"), "む": ("m", "u"), "め": ("m", "e"), "も": ("m", "o"),
        "や": ("y", "a"), "ゆ": ("y", "u"), "よ": ("y", "o"),
        "ら": ("r", "a"), "り": ("r", "i"), "る": ("r", "u"), "れ": ("r", "e"), "ろ": ("r", "o"),
        "わ": ("w", "a"), "を": ("w", "o"), "ん": ("N", "N"), "っ": ("Q", "Q"), "ー": ("R", "R"),
    ]
    private static let yoonVowel: [Character: String] = [
        "ゃ": "a", "ゅ": "u", "ょ": "o", "ぁ": "a", "ぃ": "i", "ぅ": "u", "ぇ": "e", "ぉ": "o",
    ]

    private func toMorae(_ hira: String) -> [Mora] {
        let chars = Array(hira)
        var result: [Mora] = []
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            var raw = String(ch)
            var palatal = false
            var yoonChar: Character?
            if i + 1 < chars.count, Self.smallYoon.contains(chars[i + 1]) {
                yoonChar = chars[i + 1]
                raw.append(chars[i + 1])
                palatal = true
                i += 2
            } else {
                i += 1
            }

            let voiced: Int
            if Self.handakuten.contains(ch) {
                voiced = 2
            } else if Self.voicedToPlain[ch] != nil {
                voiced = 1
            } else {
                voiced = 0
            }

            let unvoiced = Self.voicedToPlain[ch] ?? ch
            let (cons, baseVow) = Self.kanaRowVowel[unvoiced] ?? (String(unvoiced), "")
            let vowel = yoonChar.flatMap { Self.yoonVowel[$0] } ?? baseVow
            result.append(Mora(raw: raw, baseConsonant: cons, vowel: vowel, voiced: voiced, palatal: palatal))
        }
        return result
    }

    private func isNearConsonant(_ a: String, _ b: String) -> Bool {
        let pair = a < b ? "\(a)-\(b)" : "\(b)-\(a)"
        return pair == "s-t" || pair == "m-n" || pair == "r-t" || pair == "h-w" || pair == "k-t"
    }

    private func moraSubCost(_ a: Mora, _ b: Mora) -> Double {
        if a.raw == b.raw { return 0.0 }
        if a.baseConsonant == b.baseConsonant && a.vowel == b.vowel && a.palatal == b.palatal && a.voiced != b.voiced {
            return 0.25
        }
        if a.baseConsonant == b.baseConsonant && a.voiced == b.voiced && a.palatal != b.palatal {
            return 0.35
        }
        if a.raw == "ー" || b.raw == "ー" {
            let other = a.raw == "ー" ? b : a
            if other.baseConsonant.isEmpty && ["a", "i", "u", "e", "o"].contains(other.vowel) {
                return 0.35
            }
        }
        if a.baseConsonant == b.baseConsonant && a.voiced == b.voiced && a.vowel != b.vowel {
            return 0.50
        }
        if a.vowel == b.vowel && !a.vowel.isEmpty && !["N", "Q", "R"].contains(a.vowel) && isNearConsonant(a.baseConsonant, b.baseConsonant) {
            return 0.65
        }
        return 1.00
    }

    private func moraInsDelCost(_ m: Mora) -> Double {
        if m.raw == "ー" || m.raw == "っ" { return 0.35 }
        if m.baseConsonant.isEmpty && (m.vowel == "i" || m.vowel == "u") { return 0.55 }
        return 1.20
    }

    private func moraDistance(_ r1: String, _ r2: String) -> (Double, Int) {
        let m1 = toMorae(r1)
        let m2 = toMorae(r2)
        let n = m1.count
        let m = m2.count
        let maxLen = max(n, m)
        if n == 0 || m == 0 {
            return (Double(maxLen) * 1.2, maxLen)
        }
        var dp = Array(repeating: Array(repeating: 0.0, count: m + 1), count: n + 1)
        for i in 1...n {
            dp[i][0] = dp[i - 1][0] + moraInsDelCost(m1[i - 1])
        }
        for j in 1...m {
            dp[0][j] = dp[0][j - 1] + moraInsDelCost(m2[j - 1])
        }
        for i in 1...n {
            for j in 1...m {
                dp[i][j] = min(
                    dp[i - 1][j - 1] + moraSubCost(m1[i - 1], m2[j - 1]),
                    min(
                        dp[i - 1][j] + moraInsDelCost(m1[i - 1]),
                        dp[i][j - 1] + moraInsDelCost(m2[j - 1])
                    )
                )
            }
        }
        return (dp[n][m], maxLen)
    }

    // MARK: - Tokenization & Script Helpers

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
            guard cfRange.location >= 0, cfRange.length > 0, cfRange.location + cfRange.length <= nsText.length else {
                continue
            }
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

    private func isValidRange(_ range: NSRange, in nsText: NSString) -> Bool {
        range.location >= 0 && range.length > 0 && range.location + range.length <= nsText.length
    }

    private func isValidContextCandidate(_ term: String) -> Bool {
        if Self.uiChromeStoplist.contains(term) { return false }
        if isPureHiragana(term) || isOkuriganaMixed(term) { return false }
        if isPureASCII(term) {
            return term.count >= 3 && term.contains(where: \.isLetter)
        }
        return term.count >= 2 && (isPureKanji(term) || isPureKatakana(term))
    }

    private func isReplaceableSourceToken(_ term: String) -> Bool {
        if isPureHiragana(term) || isOkuriganaMixed(term) { return false }
        if isPureASCII(term) {
            return term.count >= 3 && term.contains(where: \.isLetter)
        }
        return term.count >= 2 && (isPureKanji(term) || isPureKatakana(term))
    }

    private func isContentToken(_ term: String) -> Bool {
        if term.isEmpty || Self.particlesAndAux.contains(term) || isPureHiragana(term) {
            return false
        }
        if isPureASCII(term) {
            return term.count >= 2 && term.contains(where: \.isLetter)
        }
        return term.count >= 2
    }

    private func scriptKind(_ text: String) -> ScriptKind {
        if isPureKanji(text) { return .kanji }
        if isPureKatakana(text) { return .katakana }
        if isPureASCII(text) && text.contains(where: \.isLetter) { return .ascii }
        return .other
    }

    private func isScriptCompatible(source: String, candidate: String, tier: Int) -> Bool {
        let sk = scriptKind(source)
        let ck = scriptKind(candidate)
        if sk == .kanji && ck == .kanji { return true }
        if sk == .katakana && (ck == .katakana || ck == .ascii) { return true }
        if tier == 1 && sk == .ascii && ck == .ascii { return true }
        return false
    }

    private func normalizedHiraganaReading(for surface: String, latinHint: String?) -> String? {
        if isPureKatakana(surface) {
            let hira = katakanaToHiragana(surface)
            return hira.isEmpty ? nil : hira
        }
        if isPureASCII(surface) {
            let lower = surface.lowercased()
            if let mapped = Self.knownASCIIReadings[lower] {
                return mapped
            }
            let filtered = String(lower.unicodeScalars.filter {
                (0x61...0x7A).contains($0.value) || (0x30...0x39).contains($0.value)
            }.map(Character.init))
            return filtered.isEmpty ? nil : filtered
        }
        guard let latin = latinHint, !latin.isEmpty else { return nil }
        let expandedMacrons = latin.lowercased()
            .replacingOccurrences(of: "ā", with: "aa")
            .replacingOccurrences(of: "ī", with: "ii")
            .replacingOccurrences(of: "ū", with: "uu")
            .replacingOccurrences(of: "ē", with: "ei")
            .replacingOccurrences(of: "ō", with: "ou")
            .replacingOccurrences(of: " ", with: "")
        if let hira = expandedMacrons.applyingTransform(.latinToHiragana, reverse: false), !hira.isEmpty {
            let cleaned = String(hira.unicodeScalars.filter {
                (0x3041...0x3096).contains($0.value) || $0.value == 0x30FC
            }.map(Character.init))
            if !cleaned.isEmpty { return cleaned }
        }
        let stripped = expandedMacrons.applyingTransform(.stripDiacritics, reverse: false) ?? expandedMacrons
        let filtered = String(stripped.unicodeScalars.filter {
            (0x61...0x7A).contains($0.value) || (0x30...0x39).contains($0.value)
        }.map(Character.init))
        return filtered.isEmpty ? nil : filtered
    }

    private func katakanaToHiragana(_ text: String) -> String {
        String(text.unicodeScalars.map { scalar in
            if (0x30A1...0x30F6).contains(scalar.value), let converted = UnicodeScalar(scalar.value - 0x60) {
                return Character(converted)
            }
            return Character(scalar)
        })
    }

    private func isPureHiragana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { v in
            (0x3041...0x3096).contains(v.value) || (0x309D...0x309F).contains(v.value) || v.value == 0x30FC
        }
    }

    private func isPureKatakana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { v in
            (0x30A1...0x30FA).contains(v.value) || v.value == 0x30FC
        }
    }

    private func isPureKanji(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { v in
            (0x3400...0x4DBF).contains(v.value) || (0x4E00...0x9FFF).contains(v.value)
        }
    }

    private func isPureASCII(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value < 128 }
    }

    private func isOkuriganaMixed(_ text: String) -> Bool {
        let hasKanji = text.unicodeScalars.contains {
            (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
        }
        let hasHira = text.unicodeScalars.contains {
            (0x3041...0x3096).contains($0.value)
        }
        return hasKanji && hasHira
    }
}
