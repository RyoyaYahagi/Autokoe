import Foundation

@main
struct AutoLearnCorrectionDiffTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else { print("FAIL \(message)"); exit(1) }
    }

    static func main() async throws {
        let suite = "VoiceInkMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        require(AutoLearnSettings.defaultMinimumCorrections == 2,
                "minimumCorrections default must be 2")
        require(AutoLearnSettings.minimumCorrections(in: defaults) == 2,
                "unregistered defaults must still fall back to defaultMinimumCorrections (2)")
        AutoLearnSettings.registerDefaults(defaults: defaults)
        require(defaults.bool(forKey: AutoLearnSettings.isEnabledKey), "AutoLearn must default to enabled")
        require(defaults.integer(forKey: AutoLearnSettings.minimumCorrectionsKey) == AutoLearnSettings.defaultMinimumCorrections,
                "minimumCorrections default mismatch")
        require(AutoLearnSettings.minimumCorrections(in: defaults) == 2,
                "registered minimumCorrections must read 2")
        defaults.set(1, forKey: AutoLearnSettings.minimumCorrectionsKey)
        require(AutoLearnSettings.minimumCorrections(in: defaults) == 1,
                "explicit minimumCorrections=1 must remain respected")
        print("PASS AutoLearnSettings defaults registered")

        let original = "オーケストレーターが準備してからワーカーはディープシークを使って実行して、レビュアーはソルを使います。"
        let pairs = [("ワーカー", "worker"), ("ディープシーク", "deepseek"), ("ソル", "sol")]
        let corrected = pairs.reduce(original) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        let candidates = CorrectionDiffEngine.candidates(from: AutoLearnRevision(original: original, corrected: corrected))
        for (source, destination) in pairs {
            require(candidates.contains { $0.originalText.contains(source) && $0.correctedText.contains(destination) },
                    "Japanese sentence loses \(source) -> \(destination)")
        }
        require(candidates.count == 3, "independent Japanese terms should reach review separately")
        print("PASS all three Japanese transliterations reach review independently")

        let english = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "Please call Prakash Joshi Pages tomorrow.",
            corrected: "Please call Prakash Joshi Pax tomorrow."
        ))
        require(english.count == 1, "English name correction should stay intact")
        require(english[0].originalText.contains("Prakash Joshi Pages"), "original full name context lost")
        require(english[0].correctedText.contains("Prakash Joshi Pax"), "corrected full name context lost")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(original: original, corrected: original)).isEmpty,
                "unchanged Japanese must not create candidates")
        print("PASS English full-name context and unchanged Japanese are preserved")

        let localID = UUID()
        let local = try await AutoLearnLocalReviewer().review([
            .init(candidateID: localID, originalText: "ギットハブ", correctedText: "GitHub"),
            .init(candidateID: UUID(), originalText: "cats", correctedText: "cat")
        ])
        require(local.count == 1 && local[0].candidateID == localID, "local review loses Japanese pair or learns inflection")
        require(local[0].learningAction == .addReplacementOnly, "new review must not add public products to vocabulary")
        require(AutoLearnReviewEligibility.accepts(source: "ギットハブ", destination: "GitHub"),
                "eligible Japanese pair must be accepted")
        require(!AutoLearnReviewEligibility.accepts(source: "cats", destination: "cat"),
                "inflection pair must be rejected")
        print("PASS local Japanese replacement, inflection rejection and eligibility check")

        // Single-character prefix/suffix truncation must be rejected as accidental erase artifacts.
        require(!AutoLearnLocalReviewPolicy.accepts(source: "最後のパーセントって入れる", destination: "最"),
                "leading single-char truncation must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "フェーリングで来た。", destination: "フ"),
                "leading single-char katakana truncation must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "テスト", destination: "ト"),
                "trailing single-char truncation must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "木", destination: "気"),
                "context-dependent single-kanji replacement 木 -> 気 must be rejected")
        print("PASS single-char truncation rejection")

        // Full-erase detection on blank snapshot must clear leftover prefix without breaking chat-send recovery.
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最",
            baselineFieldText: "最後のパーセントって入れる"
        ), "single leftover char prefix must be treated as full erase")
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "フ",
            baselineFieldText: "フェーリングで来た。"
        ), "single leftover katakana prefix must be treated as full erase")
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最後の",
            baselineFieldText: "最後のパーセントって入れる"
        ), "drastically shortened prefix must be treated as full erase")
        require(!AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "明日はGitHubで確認します。",
            baselineFieldText: "明日はギットハブで確認します。"
        ), "chat-send after correction must preserve lastReadableText")
        require(!AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最後のパーセントって入れ",
            baselineFieldText: "最後のパーセントって入れる"
        ), "minor trailing trim before send must preserve lastReadableText")
        print("PASS AutoLearnAXRuntime blank full-erase detection")

        // Cross-message unrelated replacements (real-world chat send + next message cases) must be rejected.
        let example1Original = "大丈夫、そうだった。あと、入力文字起こしした文章と、私が訂正した記録って残ってるんでしたっけ？諸々"
        let example1Candidate = "これって voiceink"
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example1Original,
            corrected: example1Candidate
        )).isEmpty, "example 1 cross-message replacement must not produce candidates")
        let example1Review = try await AutoLearnLocalReviewer().review([
            .init(candidateID: UUID(), originalText: example1Original, correctedText: example1Candidate)
        ])
        require(example1Review.isEmpty, "example 1 cross-message replacement must be rejected by local reviewer")

        let example2Original = "これって voiceinkのforkから外れて新規レポでもいいのかな"
        let example2Candidate = "じゃあそうしたい　改名するとしたら"
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example2Original,
            corrected: example2Candidate
        )).isEmpty, "example 2 cross-message replacement must not produce candidates")
        let example2Review = try await AutoLearnLocalReviewer().review([
            .init(candidateID: UUID(), originalText: example2Original, correctedText: example2Candidate)
        ])
        require(example2Review.isEmpty, "example 2 cross-message replacement must be rejected by local reviewer")

        // Unrelated sentences sharing an accidental single particle must also be rejected.
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "これは昨日話したプロジェクトの進捗報告です",
            corrected: "明日の会議は午後からに変更してください"
        )).isEmpty, "unrelated sentences sharing a single particle must not produce candidates")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example2Original,
            corrected: "じゃあそうしたい　改名するとしたら？あとautolearnが変かも"
        )).isEmpty, "full unrelated sentence replacement must not produce candidates")

        // Legitimate standalone short proper-noun replacement must still be accepted.
        let standaloneProperNoun = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "プラカシュ ジョシ ペイジズ",
            corrected: "Prakash Joshi Pax"
        ))
        require(standaloneProperNoun.count == 1, "standalone short proper-noun replacement must remain accepted")
        print("PASS cross-message unrelated replacement rejection")

        // Once a chat field goes blank (send), subsequent messages must not overwrite the session.
        var unchangedSend = AutoLearnAXRuntime.SnapshotState(baselineFieldText: example1Original)
        require(unchangedSend.recordObservedFieldText(""), "first blank observation must lock snapshot")
        require(!unchangedSend.recordObservedFieldText(example1Candidate), "post-blank text must not unlock snapshot")
        require(unchangedSend.lastReadableText == example1Original, "post-blank message must not overwrite lastReadableText")
        let unchangedResolved = unchangedSend.resolveFinalFieldText(currentFieldText: example1Candidate)
        require(unchangedResolved?.text == example1Original, "final snapshot after send must stay at baseline, not next message")

        // Chat send after a real correction must preserve the edited text and ignore later messages.
        var editedSend = AutoLearnAXRuntime.SnapshotState(baselineFieldText: "明日はギットハブで確認します。")
        require(!editedSend.recordObservedFieldText("明日はGitHubで確認します。"), "non-blank edit must not lock snapshot")
        require(editedSend.recordObservedFieldText(""), "send clearing field must lock snapshot")
        require(!editedSend.recordObservedFieldText(example2Candidate), "subsequent message after edited send must be ignored")
        let editedResolved = editedSend.resolveFinalFieldText(currentFieldText: example2Candidate)
        require(editedResolved?.text == "明日はGitHubで確認します。", "edited text before send must be preserved across later input")

        // Full erase followed by a new message must stay discarded instead of learning the new message.
        var erasedThenTyped = AutoLearnAXRuntime.SnapshotState(baselineFieldText: "最後のパーセントって入れる")
        _ = erasedThenTyped.recordObservedFieldText("最")
        require(erasedThenTyped.recordObservedFieldText(""), "blank after full erase must lock snapshot")
        _ = erasedThenTyped.recordObservedFieldText(example1Candidate)
        let erasedResolved = erasedThenTyped.resolveFinalFieldText(currentFieldText: example1Candidate)
        require(erasedResolved?.text == "", "full erase followed by next message must remain discarded")
        print("PASS AutoLearnAXRuntime post-blank snapshot locking")

        // Layer 1-1: boundary punctuation must not count as shared content, and one-sided collapse must be rejected.
        let longSentence = "18番は根拠表もちゃんと書き換わってるんだっけ。"
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: longSentence,
            corrected: "q"
        )).isEmpty, "real-world example 1 (long sentence -> q) must not produce candidates")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: longSentence,
            corrected: "q。"
        )).isEmpty, "real-world example 1 sharing trailing period must not produce candidates")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "18番は根拠表もちゃんと書き換わってるんだっけ",
            corrected: "は q"
        )).isEmpty, "one-sided disproportionate collapse sharing one particle must be rejected")
        let trailingPeriodValid = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "ギットハブ。",
            corrected: "GitHub。"
        ))
        require(trailingPeriodValid.count == 1, "legitimate short replacement with shared trailing period must remain accepted")
        print("PASS Layer 1-1 boundary and disproportionate rewrite guards")

        // Layer 1-2: single ASCII letter and extreme length collapse must be rejected while 1-char Japanese stays allowed.
        require(!AutoLearnLocalReviewPolicy.accepts(source: "18番は根拠表もちゃんと書き換わってるんだっけ", destination: "q"),
                "long sentence -> q must be rejected by policy")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "テスト", destination: "q"),
                "single ASCII letter destination must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: nil, destination: "q"),
                "standalone single ASCII letter must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "18番は根拠表もちゃんと書き換わってるんだっけ", destination: "あ"),
                "long sentence collapsing to single Japanese char must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "18番は根拠表もちゃんと書き換わってるんだっけ", destination: "確認"),
                "extreme length collapse (20+ chars -> 2 chars) must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "早", destination: "速"),
                "context-dependent single-kanji homophone 早 -> 速 must be rejected by policy")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "早い", destination: "速い"),
                "single-kanji + okurigana homophone 早い -> 速い must be rejected by policy")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "早く", destination: "速く"),
                "single-kanji + okurigana homophone 早く -> 速く must be rejected by policy")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "木", destination: "気"),
                "context-dependent single-kanji homophone 木 -> 気 must be rejected by policy")
        print("PASS Layer 1-2 length collapse and single ASCII letter guards")

        // Plan B: contextual reading similarity gate in AutoLearnLocalReviewer.
        let reviewer = AutoLearnLocalReviewer()
        let realExample1Decisions = try await reviewer.review([
            .init(candidateID: UUID(), originalText: longSentence, correctedText: "q"),
            .init(candidateID: UUID(), originalText: longSentence, correctedText: "q。"),
        ])
        require(realExample1Decisions.isEmpty, "real-world example 1 must be rejected by local reviewer")

        let realExample2Decisions = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "修正", correctedText: "提案"),
            .init(candidateID: UUID(), originalText: "この部分を修正します", correctedText: "この部分を提案します"),
        ])
        require(realExample2Decisions.isEmpty, "real-world example 2 (修正 -> 提案) must be rejected by reading gate")

        let hayaDecisions = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "処理が早すぎる", correctedText: "処理が速すぎる"),
            .init(candidateID: UUID(), originalText: "早く対応して", correctedText: "速く対応して"),
            .init(candidateID: UUID(), originalText: "早", correctedText: "速"),
            .init(candidateID: UUID(), originalText: "早い", correctedText: "速い"),
            .init(candidateID: UUID(), originalText: "木", correctedText: "気"),
        ])
        require(hayaDecisions.isEmpty, "context-dependent single-kanji homophones must be rejected by reviewer")

        let translitDecisions = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "ワーカーは", correctedText: "workerは"),
            .init(candidateID: UUID(), originalText: "ディープシークを使って", correctedText: "deepseekを使って"),
            .init(candidateID: UUID(), originalText: "レビュアーはソルを使います", correctedText: "レビュアーはsolを使います"),
        ])
        require(translitDecisions.count == 3, "Japanese-to-English phonetic transliterations must pass reading gate")

        let englishNameDecision = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "Please call Prakash Joshi Pages tomorrow.", correctedText: "Please call Prakash Joshi Pax tomorrow."),
        ])
        require(englishNameDecision.count == 1, "English phonetic proper-noun correction must pass reading gate")
        print("PASS Plan B contextual reading similarity gate")

        // Layer 1-3: tightened snapshot sampling and throttling intervals.
        require(AutoLearnLimits.snapshotSamplingIntervalNanoseconds == 500_000_000,
                "snapshot sampling interval must be tightened to 500ms")
        require(AutoLearnLimits.snapshotTimerThrottleNanoseconds == 250_000_000,
                "snapshot timer throttle window must be 250ms")
        require(AutoLearnLimits.valueChangeTrailingSampleDelayNanoseconds == 250_000_000,
                "value-change trailing sample delay must be 250ms")
        print("PASS Layer 1-3 snapshot polling intervals")

        // Japanese kana / colloquial / inflection fluctuation guards.
        let disallowedJapanesePairs: [(String, String)] = [
            ("ってないよね", "ってないんよね"),
            ("じゃないかな", "じゃないのかな"),
            ("してる", "している"),
            ("だよね", "だよねー"),
            ("は", "が"),
            ("行ってないよね", "行ってないんよね"),
            ("食べれる", "食べられる"),
            ("書いた", "書いて"),
            ("事", "こと"),
            ("下さい", "ください"),
            ("き", "木"),
            ("ン", "ソ"),
            ("早", "速"),
            ("早い", "速い"),
            ("早く", "速く"),
            ("木", "気"),
        ]
        for (src, dst) in disallowedJapanesePairs {
            require(!AutoLearnLocalReviewPolicy.accepts(source: src, destination: dst),
                    "Japanese kana/colloquial pair \(src) -> \(dst) must be rejected")
        }

        let kanaDiffCandidates = CorrectionDiffEngine.candidates(
            from: .init(original: "まだ持ってないよね。", corrected: "まだ持ってないんよね。")
        )
        require(kanaDiffCandidates.isEmpty,
                "CorrectionDiffEngine must reject まだ持ってないよね。 -> まだ持ってないんよね。")

        let rejectedJapaneseReview = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "まだ持ってないよね。", correctedText: "まだ持ってないんよね。"),
            .init(candidateID: UUID(), originalText: "ってないよね", correctedText: "ってないんよね"),
            .init(candidateID: UUID(), originalText: "これ食べれるかな", correctedText: "これ食べられるかな"),
        ])
        require(rejectedJapaneseReview.isEmpty,
                "AutoLearnLocalReviewer must reject Japanese kana/colloquial fluctuations")

        let allowedJapanesePairs: [(String, String)] = [
            ("オートコエ", "Autokoe"),
            ("オート声", "Autokoe"),
            ("ボイスインク", "VoiceInk"),
            ("クロード", "Claude"),
            ("カタカナ", "katakana"),
            ("ひらがな", "平仮名"),
            ("カーソル", "Cursor"),
            ("コード", "Code"),
            ("ギットハブ", "GitHub"),
            ("ワーカー", "worker"),
            ("ディープシーク", "deepseek"),
            ("ソル", "sol"),
            ("かんじ", "漢字"),
            ("いこう", "移行"),
            ("はやい", "速い"),
            ("以降", "移行"),
            ("サーバ", "サーバー"),
            ("クロード", "クラウド"),
        ]
        for (src, dst) in allowedJapanesePairs {
            require(AutoLearnLocalReviewPolicy.accepts(source: src, destination: dst),
                    "Legitimate Japanese pair \(src) -> \(dst) must remain accepted")
        }

        let allowedJapaneseReviewInputs: [(String, String)] = [
            ("オートコエを起動する", "Autokoeを起動する"),
            ("オート声を使う", "Autokoeを使う"),
            ("ボイスインクから移行", "VoiceInkから移行"),
            ("クロードに聞く", "Claudeに聞く"),
            ("カタカナを入力", "katakanaを入力"),
            ("ひらがなで書く", "平仮名で書く"),
            ("カーソルを開く", "Cursorを開く"),
            ("コードを書く", "Codeを書く"),
            ("ギットハブに上げる", "GitHubに上げる"),
            ("ワーカーが動く", "workerが動く"),
            ("ディープシークで試す", "deepseekで試す"),
            ("ソルを使う", "solを使う"),
            ("かんじを変換する", "漢字を変換する"),
            ("いこう作業を進める", "移行作業を進める"),
            ("サーバを再起動する", "サーバーを再起動する"),
        ]
        let allowedJapaneseReview = try await reviewer.review(
            allowedJapaneseReviewInputs.map {
                .init(candidateID: UUID(), originalText: $0.0, correctedText: $0.1)
            }
        )
        require(allowedJapaneseReview.count == allowedJapaneseReviewInputs.count,
                "Legitimate Japanese proper-noun/transliteration/kanji decisions must all pass reviewer (got \(allowedJapaneseReview.count)/\(allowedJapaneseReviewInputs.count))")

        let bracketedCandidates = CorrectionDiffEngine.candidates(
            from: .init(original: "「クロード」に聞く", corrected: "「Claude」に聞く")
        )
        require(bracketedCandidates.count == 1,
                "Japanese bracketed edit must extract 1 candidate (got \(bracketedCandidates.count))")
        require(bracketedCandidates[0].originalText == "クロード" && bracketedCandidates[0].correctedText == "Claude",
                "Japanese bracketed edit must strip 「」 wrappers (got \(bracketedCandidates[0].originalText) -> \(bracketedCandidates[0].correctedText))")
        let bracketedDecisions = try await reviewer.review([
            .init(candidateID: UUID(), originalText: "「クロード」に聞く", correctedText: "「Claude」に聞く"),
        ])
        require(bracketedDecisions.count == 1 && bracketedDecisions[0].incorrectTextToReplace == "クロード" && bracketedDecisions[0].correctedVocabularyTerm == "Claude",
                "Japanese bracketed edit must review as クロード -> Claude")
        print("PASS Japanese kana/colloquial filter guards")

        // Notes / Electron invisible-character normalization and UTF-16 mapped range resolution.
        require(
            AutoLearnTextNormalizer.accessibilityComparable("\u{FFFC}テスト\u{200C}\u{200D}\u{2060}文字列") == "テスト文字列",
            "AutoLearnTextNormalizer must strip FFFC/200C/200D/2060"
        )
        require(
            AutoLearnTextNormalizer.isBlank("\u{FFFC}\u{200C}\u{200D}\u{2060}\u{00A0} "),
            "AutoLearnTextNormalizer.isBlank must treat invisible object/joiner chars as blank"
        )

        let notesField = "\u{FFFC}メモ見出し\nこんにちは\u{00A0}世界\u{200B}テスト"
        let pastedNotes = "こんにちは 世界"
        let nilSelectionRange = AutoLearnAXRuntime.resolvedPastedRange(
            for: pastedNotes,
            selectionAfterPaste: nil,
            fieldText: notesField
        )
        require(nilSelectionRange != nil, "resolvedPastedRange must resolve FFFC/NBSP/ZWSP field with nil selection")
        if let range = nilSelectionRange {
            let extracted = (notesField as NSString).substring(with: range)
            require(
                AutoLearnTextNormalizer.accessibilityComparable(extracted) == pastedNotes,
                "mapped range must extract equivalent text (got \(extracted))"
            )
        }

        let zeroSelectionRange = AutoLearnAXRuntime.resolvedPastedRange(
            for: pastedNotes,
            selectionAfterPaste: NSRange(location: 0, length: 0),
            fieldText: notesField
        )
        require(zeroSelectionRange == nilSelectionRange, "resolvedPastedRange must resolve with (0, 0) selection too")
        print("PASS Notes/Electron invisible-char normalizer and UTF-16 mapped range resolution")
    }
}
